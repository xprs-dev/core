/*
 * TerminalKeys -- the keys an archive keeps, locked, for the people who log
 * in to it from a terminal (app/docs/plan-ssh.md).
 *
 * A person enrols from their phone: the phone seals their nsec under a
 * password (Argon2id, then AES-256-GCM: [sealWithPassword]) and hands the
 * archive the result. The archive adds its own lock, a pepper that lives
 * outside every store, and keeps the doubly locked blob per callsign. It is
 * never served, aired or handed to another archive.
 *
 * At login the password opens it into memory, for as long as a session of that
 * person is open; [scalarFor] is then the fourth signer of the publisher,
 * beside the person of the device, the device X3 and the bots. The last
 * session to close wipes it.
 *
 * Guessing is held back by [GuessGate], counted per callsign whatever door the
 * guess came through, and kept in the store so a restart forgets nothing.
 *
 * Nothing here knows SSH or Telnet: a door names itself (`ssh`, `telnet`)
 * and the only difference is that Telnet takes a password only from people who
 * allowed it.
 *
 * A password is [passwordMin] to [passwordMax] printable ASCII characters,
 * taken exactly as typed ([passwordShaped]).
 */
import 'dart:convert';
import 'dart:typed_data';

import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart';

import '../../platform/off_thread.dart';
import '../../profile/key_derivation.dart';
import '../../profile/profile_crypto.dart';

/// The rule for guesses, pure: what a callsign may try and when.
///
/// The first [fastTries] failures may follow each other every [fastSpacingMs];
/// after that one try per [slowEvery]; [lockAfter] failures in a row refuse
/// every password for [lockFor], and then the count starts again. A right password
/// clears it all.
class GuessGate {
  static const int fastTries = 5;
  // The spacing between guesses, not a clock: nothing ticks on it.
  static const int fastSpacingMs = 2000;
  static const Duration slowEvery = Duration(minutes: 1);
  static const int lockAfter = 20;
  static const Duration lockFor = Duration(hours: 6);

  final int fails;
  final int lastMs;
  final int lockedUntilMs;

  const GuessGate({this.fails = 0, this.lastMs = 0, this.lockedUntilMs = 0});

  static GuessGate fromJson(Map<String, dynamic>? j) => GuessGate(
        fails: (j?['fails'] as num?)?.toInt() ?? 0,
        lastMs: (j?['last'] as num?)?.toInt() ?? 0,
        lockedUntilMs: (j?['until'] as num?)?.toInt() ?? 0,
      );

  Map<String, dynamic> toJson() =>
      {'fails': fails, 'last': lastMs, 'until': lockedUntilMs};

  /// How long before the next try is taken; zero when it is taken now.
  Duration waitAt(int nowMs) {
    if (lockedUntilMs > nowMs) {
      return Duration(milliseconds: lockedUntilMs - nowMs);
    }
    if (fails == 0) return Duration.zero;
    final every =
        fails < fastTries ? fastSpacingMs : slowEvery.inMilliseconds;
    final next = lastMs + every;
    return next > nowMs ? Duration(milliseconds: next - nowMs) : Duration.zero;
  }

  /// The state after a wrong password at [nowMs].
  GuessGate failedAt(int nowMs) {
    // A lock that has run out starts the count again.
    final base = (lockedUntilMs != 0 && lockedUntilMs <= nowMs) ? 0 : fails;
    final n = base + 1;
    if (n >= lockAfter) {
      return GuessGate(
          fails: 0,
          lastMs: nowMs,
          lockedUntilMs: nowMs + lockFor.inMilliseconds);
    }
    return GuessGate(fails: n, lastMs: nowMs);
  }

  bool get clear => fails == 0 && lockedUntilMs == 0;
}

/// What a try at unlocking came to.
enum TerminalUnlock {
  /// The key is open for this session.
  opened,

  /// Wrong password; counted.
  wrong,

  /// Not now: [TerminalUnlockResult.wait] says how long.
  wait,

  /// Nobody of that callsign enrolled here.
  unknown,

  /// The person did not allow a password over this door (Telnet).
  doorClosed,

  /// Not shaped like a password: never counted, it cannot be right.
  malformed,
}

class TerminalUnlockResult {
  final TerminalUnlock outcome;
  final Duration wait;
  const TerminalUnlockResult(this.outcome, [this.wait = Duration.zero]);
  bool get ok => outcome == TerminalUnlock.opened;
}

/// One enrolled person, as the store keeps them (the key still locked).
class TerminalEntry {
  final String callsign;
  final String npub;

  /// The outer box: the pepper lock over the phone-made password box.
  final GcmBox outer;
  final List<String> sshKeys;
  final bool telnet;
  final GuessGate gate;

  /// The person said this archive is where they log in (TerminalGrant).
  final Map<String, dynamic>? grant;

  const TerminalEntry({
    required this.callsign,
    required this.npub,
    required this.outer,
    this.sshKeys = const [],
    this.telnet = false,
    this.gate = const GuessGate(),
    this.grant,
  });

  TerminalEntry withGate(GuessGate g) => TerminalEntry(
      callsign: callsign,
      npub: npub,
      outer: outer,
      sshKeys: sshKeys,
      telnet: telnet,
      gate: g,
      grant: grant);

  Map<String, dynamic> toJson() => {
        'npub': npub,
        'outer': outer.toJson(),
        'ssh': sshKeys,
        'telnet': telnet,
        'gate': gate.toJson(),
        if (grant != null) 'grant': grant,
      };

  static TerminalEntry? fromJson(String callsign, Map<String, dynamic>? j) {
    if (j == null) return null;
    try {
      return TerminalEntry(
        callsign: callsign,
        npub: (j['npub'] ?? '').toString(),
        outer: GcmBox.fromJson((j['outer'] as Map).cast<String, dynamic>()),
        sshKeys: [for (final k in (j['ssh'] as List? ?? const [])) '$k'],
        telnet: j['telnet'] == true,
        gate: GuessGate.fromJson((j['gate'] as Map?)?.cast<String, dynamic>()),
        grant: (j['grant'] as Map?)?.cast<String, dynamic>(),
      );
    } catch (_) {
      return null;
    }
  }
}

class TerminalKeys {
  TerminalKeys._();
  static final TerminalKeys instance = TerminalKeys._();

  /// For tests: a fresh instance with its own store and clock.
  TerminalKeys.forTest();

  static const int passwordMin = 8, passwordMax = 64;
  static const String _pepperInfo = 'xprs-terminal-v1:';

  /// The store, one JSON entry per callsign. Wired by the host to a zx
  /// store (`terminal.zx`); a map in tests.
  Map<String, dynamic>? Function(String callsign) read = (_) => null;
  void Function(String callsign, Map<String, dynamic>? entry) write =
      (_, __) {};

  /// The pepper, 32 bytes from a root-only file outside every store; null
  /// while the host has none, and then nothing can be enrolled or opened.
  Uint8List? Function() pepper = () => null;

  int Function() nowMs = () => DateTime.now().millisecondsSinceEpoch;

  /// Argon2id on an isolate of its own, on both ends: it takes seconds on a
  /// phone, whose main isolate draws the screen (performance.md 8.1).
  static Future<Uint8List> slowKey(String password, Uint8List salt) =>
      offThread<List<Object>, Uint8List>(
          (a) => ProfileCrypto.deriveKekPw(a[0] as String, a[1] as Uint8List),
          [password, salt],
          debugLabel: 'terminal-password');

  /// The host may replace it in tests with something faster.
  Future<Uint8List> Function(String password, Uint8List salt) derive = slowKey;

  final Map<String, BigInt> _open = {};
  final Map<String, int> _sessions = {};
  final Set<String> _trying = {};

  static String norm(String c) =>
      NostrCrypto.bareCallsign(c).trim().toUpperCase();

  /// Printable ASCII only: it can be typed on any keyboard, and every client
  /// sends it as the same bytes. Spaces count, also at the ends.
  static bool passwordShaped(String p) =>
      p.length >= passwordMin &&
      p.length <= passwordMax &&
      p.codeUnits.every((c) => c >= 0x20 && c <= 0x7e);

  /// The phone half of enrolment: [nsec] sealed under [password]. The archive
  /// never sees either; it receives this map.
  static Future<Map<String, dynamic>> sealWithPassword(
      String nsec, String password,
      {Future<Uint8List> Function(String, Uint8List)? derive}) async {
    if (!passwordShaped(password)) throw ArgumentError('not a password');
    final salt = ProfileCrypto.randomBytes(ProfileCrypto.saltLength);
    final k = await (derive ?? slowKey)(password, salt);
    final box = _seal(Uint8List.fromList(utf8.encode(nsec)), k);
    return {'salt': base64Encode(salt), 'box': box.toJson()};
  }

  static GcmBox _seal(Uint8List clear, Uint8List key) {
    final iv = ProfileCrypto.randomBytes(12);
    final e = KeyDerivation.encryptSync(clear, key, iv);
    return GcmBox(iv: iv, ct: e.ciphertext, mac: e.authTag);
  }

  static Uint8List _open1(GcmBox b, Uint8List key) =>
      KeyDerivation.decryptSync(b.ct, b.mac, key, b.iv);

  Uint8List? _pepperKey(String call) {
    final p = pepper();
    if (p == null || p.length < 32) return null;
    return KeyDerivation.hkdfSha256(
        p, Uint8List(0), Uint8List.fromList(utf8.encode('$_pepperInfo$call')), 32);
  }

  TerminalEntry? entry(String callsign) {
    final c = norm(callsign);
    return TerminalEntry.fromJson(c, read(c));
  }

  bool enrolled(String callsign) => entry(callsign) != null;

  // A person whose key is elsewhere, under a name no callsign has.
  static String _noteOf(String callsign) => '>${norm(callsign)}';

  /// Where [callsign] logs in when not here: archive -> the grant the person
  /// signed for it. No key, locked or not.
  Map<String, dynamic> elsewhere(String callsign) =>
      (read(_noteOf(callsign))?['at'] as Map?)?.cast<String, dynamic>() ??
      const {};

  /// Keep that note, or drop it when [at] is empty. False: no room.
  bool noteElsewhere(String callsign, Map<String, dynamic> at) {
    final k = _noteOf(callsign);
    if (at.isNotEmpty && read(k) == null && count() >= maxEntries) return false;
    write(k, at.isEmpty ? null : {'at': at});
    return true;
  }

  /// How many people one archive keeps, and how many SSH keys for each.
  static const int maxEntries = 2000;
  static const int maxSshKeys = 8;

  /// How many are enrolled; wired with the store.
  int Function() count = () => 0;

  /// Why an enrolment as it came over the network is not one, or null.
  static String? faultOf(Object? sealed, Object? sshKeys) {
    if (sealed is! Map) return 'no sealed key';
    try {
      if (base64Decode(sealed['salt'] as String).length !=
          ProfileCrypto.saltLength) {
        return 'bad salt';
      }
      final b = GcmBox.fromJson((sealed['box'] as Map).cast<String, dynamic>());
      if (b.iv.length != 12 || b.mac.length != 16 || b.ct.length > 200) {
        return 'bad sealed key';
      }
    } catch (_) {
      return 'bad sealed key';
    }
    if (sshKeys == null) return null;
    if (sshKeys is! List) return 'bad SSH keys';
    if (sshKeys.length > maxSshKeys) return 'at most $maxSshKeys SSH keys';
    for (final k in sshKeys) {
      if (k is! String || !sshKeyLine(k)) return 'not an SSH key we take';
    }
    return null;
  }

  /// A public key line the SSH door can check: ssh-ed25519 or ssh-rsa.
  static bool sshKeyLine(String line) {
    final parts = line.trim().split(RegExp(r'\s+'));
    if (parts.length < 2 || line.length > 2000 || line.contains('\n')) {
      return false;
    }
    if (!const ['ssh-ed25519', 'ssh-rsa'].contains(parts[0])) return false;
    try {
      final b = base64Decode(parts[1]);
      final n = parts[0].length;
      return b.length > n + 8 &&
          b[3] == n &&
          utf8.decode(b.sublist(4, 4 + n)) == parts[0];
    } catch (_) {
      return false;
    }
  }

  /// The archive half of enrolment: [sealed] as [sealWithPassword] made it, for
  /// the person whose key is [npub]. Replaces an earlier entry and keeps the
  /// guess count, so a new password is no way round a lock, and the SSH keys
  /// and the Telnet switch when the call does not say them. False when the
  /// host has no pepper.
  bool enrol(String callsign, String npub, Map<String, dynamic> sealed,
      {List<String>? sshKeys, bool? telnet, Map<String, dynamic>? grant}) {
    final c = norm(callsign);
    final k = _pepperKey(c);
    if (k == null || c.isEmpty || npub.isEmpty) return false;
    final outer = _seal(Uint8List.fromList(utf8.encode(jsonEncode(sealed))), k);
    final before = entry(c);
    if (before == null && count() >= maxEntries) return false;
    write(
        c,
        TerminalEntry(
                callsign: c,
                npub: npub,
                outer: outer,
                sshKeys: sshKeys ?? before?.sshKeys ?? const [],
                telnet: telnet ?? before?.telnet ?? false,
                grant: grant,
                gate: before?.gate ?? const GuessGate())
            .toJson());
    return true;
  }

  /// End terminal access for [callsign]: the entry goes, and an open key
  /// with it.
  void forget(String callsign) {
    final c = norm(callsign);
    write(c, null);
    _open.remove(c);
    _sessions.remove(c);
  }

  /// Is [publicKeyLine] (an `ssh-ed25519 AAAA...` line, the comment
  /// ignored) one the person enrolled?
  bool sshKeyKnown(String callsign, String publicKeyLine) {
    final want = _keyBody(publicKeyLine);
    if (want == null) return false;
    return entry(callsign)?.sshKeys.any((k) => _keyBody(k) == want) ?? false;
  }

  static String? _keyBody(String line) {
    final parts = line.trim().split(RegExp(r'\s+'));
    return parts.length >= 2 ? '${parts[0]} ${parts[1]}' : null;
  }

  /// Try [password] for [callsign] through [door]. Opens the key for one more
  /// session when right.
  Future<TerminalUnlockResult> unlock(String callsign, String password,
      {required String door}) async {
    final c = norm(callsign);
    final e = entry(c);
    if (e == null) return const TerminalUnlockResult(TerminalUnlock.unknown);
    if (door == 'telnet' && !e.telnet) {
      return const TerminalUnlockResult(TerminalUnlock.doorClosed);
    }
    if (!passwordShaped(password)) {
      return const TerminalUnlockResult(TerminalUnlock.malformed);
    }
    final now = nowMs();
    final wait = e.gate.waitAt(now);
    // One try at a time per callsign: a second door guessing in parallel
    // waits like any other early try.
    if (wait > Duration.zero || _trying.contains(c)) {
      return TerminalUnlockResult(TerminalUnlock.wait,
          wait > Duration.zero
              ? wait
              : const Duration(milliseconds: GuessGate.fastSpacingMs));
    }
    _trying.add(c);
    try {
      final nsec = await _openWith(e, password);
      if (nsec == null) {
        write(c, e.withGate(e.gate.failedAt(now)).toJson());
        return const TerminalUnlockResult(TerminalUnlock.wrong);
      }
      if (!e.gate.clear) write(c, e.withGate(const GuessGate()).toJson());
      final d = _scalarOf(nsec);
      if (d == null) return const TerminalUnlockResult(TerminalUnlock.wrong);
      _open[c] = d;
      _sessions[c] = (_sessions[c] ?? 0) + 1;
      return const TerminalUnlockResult(TerminalUnlock.opened);
    } finally {
      _trying.remove(c);
    }
  }

  Future<String?> _openWith(TerminalEntry e, String password) async {
    final k = _pepperKey(e.callsign);
    if (k == null) return null;
    try {
      final inner = (jsonDecode(utf8.decode(_open1(e.outer, k))) as Map)
          .cast<String, dynamic>();
      final salt = base64Decode(inner['salt'] as String);
      final box =
          GcmBox.fromJson((inner['box'] as Map).cast<String, dynamic>());
      final pk = await derive(password, Uint8List.fromList(salt));
      final nsec = utf8.decode(_open1(box, pk));
      // The key must be the one the person enrolled with.
      if (NostrKeyGenerator.derivePublicKey(nsec) != e.npub) return null;
      return nsec;
    } catch (_) {
      return null;
    }
  }

  static BigInt? _scalarOf(String nsec) {
    try {
      var d = BigInt.zero;
      for (final b in HEX.decode(NostrCrypto.decodeNsec(nsec))) {
        d = (d << 8) | BigInt.from(b);
      }
      return d;
    } catch (_) {
      return null;
    }
  }

  /// A session of [callsign] ended; the last one wipes the key.
  void close(String callsign) {
    final c = norm(callsign);
    final n = (_sessions[c] ?? 0) - 1;
    if (n > 0) {
      _sessions[c] = n;
      return;
    }
    _sessions.remove(c);
    _open.remove(c);
  }

  bool isOpen(String callsign) => _open.containsKey(norm(callsign));

  /// The key a wire from [from] is signed with, while a session of that
  /// person is open here; null otherwise.
  BigInt? scalarFor(String from) => _open[norm(from)];

  /// The phone may lift a lock sooner (a signed command; the caller checked
  /// the signature).
  void lift(String callsign) {
    final c = norm(callsign);
    final e = entry(c);
    if (e != null && !e.gate.clear) write(c, e.withGate(const GuessGate()).toJson());
  }
}
