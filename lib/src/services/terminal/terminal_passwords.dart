/*
 * TerminalPasswords -- a password instead of the nsec at the terminal
 * (app/docs/plan-ssh.md, "A password of your own").
 *
 * Pasting an nsec at each login is a lot of effort. Somebody who is logged in
 * may choose a password ([set]); this station then keeps their key, locked,
 * and the password opens it at the next login ([unlock]).
 *
 * How the key is locked (user, 2026-12-25):
 *
 *   1. The password is repeated a random number of times, so that the result
 *      is longer than [stretchMin] characters. How many times is written
 *      nowhere.
 *   2. That text seals the key as NIP-49 does (scrypt, XChaCha20-Poly1305).
 *   3. The sealed key is locked once more under a secret of this station that
 *      is in no store (the pepper), so the store alone opens nothing.
 *
 * At login every possible number of repeats is tried, [counts] of them.
 * Whoever holds a copy has to do the same for each password they guess, and
 * each try is slow by design.
 *
 * A password set in the app arrives as a file (login_file.dart); [take] keeps
 * what it holds for this station, and from then on both are the same.
 *
 * A password is chosen, so it can be guessed: [GuessGate] counts wrong tries
 * per callsign and per address. A callsign that never set a password is
 * answered after the same work, in the same words: nothing says who has one.
 *
 * What is kept here is never served, aired or handed to another station.
 * The nsec still logs in, always, whatever the count of guesses says.
 */
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart';

import '../../platform/off_thread.dart';
import '../../profile/key_derivation.dart';
import '../../profile/profile_crypto.dart';

/// The rule for guesses, pure: what may be tried and when.
///
/// The first [fastTries] failures may follow each other every [fastSpacingMs];
/// after that one try per [slowEvery]; [lockAfter] failures in a row refuse
/// every password for [lockFor], and then the count starts again. A right
/// password clears it all.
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
    final every = fails < fastTries ? fastSpacingMs : slowEvery.inMilliseconds;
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

/// What a password typed at login came to: the key, or how long to wait
/// ([wait] zero: it was wrong, or nobody set one).
class PasswordLogin {
  final String? nsec;
  final Duration wait;
  const PasswordLogin.opened(String this.nsec) : wait = Duration.zero;
  const PasswordLogin.refused([this.wait = Duration.zero]) : nsec = null;
}

/// Why a password cannot be chosen. [words] is for the terminal; the app says
/// it in the language of the person.
enum PasswordFault {
  short('A password has at least {min} characters, or is four words or more.'),
  long('A password has at most ${TerminalPasswords.passwordMax} characters.'),
  shape('Use only letters, numbers and signs that every keyboard has.'),
  upper('Add an uppercase letter.'),
  digit('Add a number.'),
  special('Add a special character, for example ! or #.'),
  callsign('Do not use your callsign in the password.'),
  easy('This password is too easy to guess. Choose another one.'),
  key('This is a private key, not a password.');

  final String words;
  const PasswordFault(this.words);
}

class TerminalPasswords {
  TerminalPasswords();
  static final TerminalPasswords instance = TerminalPasswords();

  static const int passwordMin = 8, passwordMax = 64;

  /// The shortest one for a key that leaves this machine in a file.
  static const int passwordMinFile = 12;

  /// The text that seals the key is the password repeated until it is longer
  /// than this, and then up to [counts] - 1 times more.
  static const int stretchMin = 50, counts = 6;

  /// How many people one station keeps a key for.
  static const int maxEntries = 5000;

  /// Wrong passwords from one address in an hour, whatever the callsign.
  static const int perPeer = 10;
  static const int _hourMs = 3600 * 1000;

  /// Logins waiting for the slow work at once; more are told to wait.
  static const int maxWaiting = 6;

  static const String _pepperInfo = 'xprs-terminal-password-v1:';

  // ---- the store, wired by the host (TerminalDoors); nothing without it ----

  Map<String, dynamic>? Function(String callsign) read = (_) => null;
  void Function(String callsign, Map<String, dynamic>? entry) write =
      (_, __) {};
  int Function() count = () => 0;

  /// 32 bytes from a file outside every store; null: no password can be set
  /// or used on this host.
  Uint8List? Function() pepper = () => null;

  int Function() nowMs = () => DateTime.now().millisecondsSinceEpoch;

  /// scrypt at 2^[logN]; a test may lower it.
  int logN = Nip49.defaultLogN;

  static String norm(String c) =>
      NostrCrypto.bareCallsign(c).trim().toUpperCase();

  // ---- the rule for a password that is chosen ----

  static final RegExp _upper = RegExp(r'[A-Z]');
  static final RegExp _digit = RegExp(r'[0-9]');
  static final RegExp _special = RegExp(r'[^A-Za-z0-9 ]');

  /// Printable ASCII only: it can be typed on any keyboard, and every client
  /// sends it as the same bytes.
  static bool shaped(String p) =>
      p.length >= passwordMin &&
      p.length <= passwordMax &&
      p.codeUnits.every((c) => c >= 0x20 && c <= 0x7e);

  /// What everybody tries first. Compared with the letters of the password
  /// alone, so `Password1!` is `password`.
  static const Set<String> _common = {
    'password', 'passwort', 'passw', 'pass', 'pword', 'qwerty', 'qwertz',
    'qwertyuiop', 'asdfgh', 'asdfghjkl', 'zxcvbn', 'zxcvbnm', 'azerty',
    'welcome', 'admin', 'administrator', 'root', 'letmein', 'iloveyou',
    'monkey', 'dragon', 'master', 'login', 'secret', 'changeme', 'default',
    'guest', 'test', 'testing', 'hello', 'sunshine', 'princess', 'football',
    'baseball', 'superman', 'batman', 'trustno', 'shadow', 'michael',
    'jennifer', 'summer', 'winter', 'spring', 'autumn', 'monday', 'friday',
    'january', 'december', 'abc', 'abcd', 'abcde', 'abcdef', 'abcdefg',
    'abcdefgh', 'xprs', 'nostr', 'bitcoin', 'ssh', 'linux', 'computer',
    'internet', 'starwars', 'pokemon', 'freedom', 'whatever', 'mustang',
    'access', 'flower', 'hunter', 'killer', 'soccer', 'ninja', 'cheese',
    'senha', 'contrasena', 'motdepasse', 'geheim', 'hallo', 'ola',
  };

  /// Why [password] cannot be chosen by [callsign], in words for the person;
  /// null when it can.
  static String? faultOf(String password, String callsign) =>
      fault(password, callsign)?.words.replaceAll('{min}', '$passwordMin');

  /// Four different words or more, 20 characters in all: long enough without
  /// a number or a sign.
  static bool isWords(String p) {
    final w = p.toLowerCase().split(RegExp(r'[ .-]+')).where((x) => x.length > 2).toSet();
    return p.length >= 20 && w.length >= 4;
  }

  static PasswordFault? fault(String password, String callsign,
      {int min = passwordMin}) {
    if (password.length < min) return PasswordFault.short;
    if (password.length > passwordMax) return PasswordFault.long;
    if (!shaped(password)) return PasswordFault.shape;
    if (password.toLowerCase().startsWith('nsec1')) return PasswordFault.key;
    if (!isWords(password)) {
      if (!_upper.hasMatch(password)) return PasswordFault.upper;
      if (!_digit.hasMatch(password)) return PasswordFault.digit;
      if (!_special.hasMatch(password)) return PasswordFault.special;
    }
    final low = password.toLowerCase();
    final c = norm(callsign).toLowerCase();
    if (c.isNotEmpty && low.contains(c)) {
      return PasswordFault.callsign;
    }
    final letters = low.replaceAll(RegExp(r'[^a-z]'), '');
    if (_common.contains(letters) || low.codeUnits.toSet().length < 5) {
      return PasswordFault.easy;
    }
    return null;
  }

  /// How many times a password of [length] may be repeated.
  static List<int> repeats(int length) {
    final first = (stretchMin + length - 1) ~/ length;
    return [for (var k = first; k < first + counts; k++) k];
  }

  /// [scalar] sealed under [password], repeated a number of times that nobody
  /// is told. Takes a second and 64 MB, on a thread of its own.
  static Future<String> lock(BigInt scalar, String password,
      {int logN = Nip49.defaultLogN}) {
    final all = repeats(password.length)
        .where((k) => k * password.length > stretchMin)
        .toList();
    final times = all[Random.secure().nextInt(all.length)];
    return offThread<List<Object>, String>(_sealJob,
        [scalar.toRadixString(16).padLeft(64, '0'), password * times, logN],
        debugLabel: 'terminal-password');
  }

  // ---- keeping ----

  Uint8List? _pepperKey(String call) {
    final p = pepper();
    if (p == null || p.length < 32) return null;
    return KeyDerivation.hkdfSha256(p, Uint8List(0),
        Uint8List.fromList(utf8.encode('$_pepperInfo$call')), 32);
  }

  bool has(String callsign) => read(norm(callsign))?['box'] != null;

  /// When what is kept for [callsign] was set, or taken away; 0: never.
  int setAt(String callsign) =>
      (read(norm(callsign))?['at'] as num?)?.toInt() ?? 0;

  /// Keep [sealed], the key of [npub] under their password, as a login file
  /// written at [atMs] holds it for this station; null: that file ends it.
  /// False when something newer is kept, or nothing can be.
  bool take(String callsign, String npub, String? sealed, int atMs) {
    final c = norm(callsign);
    if (c.isEmpty || atMs <= setAt(c)) return false;
    if (sealed == null) {
      if (!has(c)) return false;
      _drop(c, atMs);
      return true;
    }
    final k = _pepperKey(c);
    if (k == null || (!has(c) && count() >= maxEntries)) return false;
    _keep(c, npub, sealed, k, atMs);
    return true;
  }

  void _keep(String c, String npub, String sealed, Uint8List k, int atMs) {
    final iv = ProfileCrypto.randomBytes(12);
    final e = KeyDerivation.encryptSync(
        Uint8List.fromList(utf8.encode(sealed)), k, iv);
    write(c, {
      'npub': npub,
      'at': atMs,
      'box': GcmBox(iv: iv, ct: e.ciphertext, mac: e.authTag).toJson(),
      // A new password is no way round a lock.
      'gate': (read(c)?['gate'] as Map?) ?? const GuessGate().toJson(),
    });
  }

  /// The key goes; when it went stays, or an older file would bring it back.
  void _drop(String c, int atMs) => write(c, {
        'at': atMs,
        'gate': (read(c)?['gate'] as Map?) ?? const GuessGate().toJson(),
      });

  /// The key of [callsign] ([scalar], as [TerminalKeys] holds it) is kept
  /// under [password] from now on. An answer in words when it is not.
  Future<String?> set(String callsign, BigInt scalar, String password) async {
    final c = norm(callsign);
    final fault = faultOf(password, c);
    if (fault != null) return fault;
    final k = _pepperKey(c);
    if (k == null || c.isEmpty) return 'This station keeps no passwords.';
    if (!has(c) && count() >= maxEntries) {
      return 'This station keeps no more passwords.';
    }
    final hex = scalar.toRadixString(16).padLeft(64, '0');
    final sealed = await _slow(() => lock(scalar, password, logN: logN));
    if (sealed == null) return 'The station is busy. Try again in a moment.';
    _keep(c, NostrCrypto.encodeNpub(NostrCrypto.derivePublicKey(hex)), sealed,
        k, nowMs());
    return null;
  }

  static Future<String> _sealJob(List<Object> a) => Nip49.seal(
      Uint8List.fromList(HEX.decode(a[0] as String)), a[1] as String,
      logN: a[2] as int);

  /// No key of [callsign] is kept here any more.
  void remove(String callsign) {
    if (has(callsign)) _drop(norm(callsign), nowMs());
  }

  // ---- logging in ----

  final Map<String, GuessGate> _strangers = {};
  final Map<String, List<int>> _peers = {};
  final Set<String> _trying = {};
  int _waiting = 0;
  Future<void> _turn = Future.value();

  /// One slow piece of work at a time (64 MB each); null when too many wait.
  Future<T?> _slow<T>(Future<T> Function() work) {
    if (_waiting >= maxWaiting) return Future.value(null);
    _waiting++;
    final r = _turn.then((_) => work());
    _turn = r.then((_) {}, onError: (_) {}).whenComplete(() => _waiting--);
    return r;
  }

  GuessGate _gateOf(String c, Map<String, dynamic>? e) => e != null
      ? GuessGate.fromJson((e['gate'] as Map?)?.cast<String, dynamic>())
      : _strangers[c] ?? const GuessGate();

  void _keepGate(String c, Map<String, dynamic>? e, GuessGate g) {
    if (e != null) {
      // Written at once: a count of guesses outlives a restart.
      write(c, {...e, 'gate': g.toJson()});
      return;
    }
    if (g.clear) {
      _strangers.remove(c);
      return;
    }
    if (_strangers.length >= maxEntries && !_strangers.containsKey(c)) {
      _strangers.remove(_strangers.keys.first);
    }
    _strangers[c] = g;
  }

  Duration _peerWait(String peer, int now) {
    if (peer.isEmpty) return Duration.zero;
    final l = _peers[peer];
    if (l == null) return Duration.zero;
    l.removeWhere((t) => now - t > _hourMs);
    if (l.isEmpty) {
      _peers.remove(peer);
      return Duration.zero;
    }
    return l.length >= perPeer
        ? Duration(milliseconds: l.first + _hourMs - now)
        : Duration.zero;
  }

  void _peerFailed(String peer, int now) {
    if (peer.isEmpty) return;
    if (_peers.length >= 4 * maxEntries && !_peers.containsKey(peer)) {
      _peers.remove(_peers.keys.first);
    }
    (_peers[peer] ??= []).add(now);
  }

  /// [password] typed for [callsign] by somebody at [peer].
  Future<PasswordLogin> unlock(String callsign, String password,
      {String peer = ''}) async {
    final c = norm(callsign);
    // Cannot be right, so not counted: a slip of the hand locks nobody out.
    if (c.isEmpty || !shaped(password)) return const PasswordLogin.refused();
    final now = nowMs();
    final e = read(c);
    final gate = _gateOf(c, e);
    var wait = gate.waitAt(now);
    final pw = _peerWait(peer, now);
    if (pw > wait) wait = pw;
    // One try at a time per callsign: a second in parallel waits like any
    // other early try.
    if (wait > Duration.zero || _trying.contains(c)) {
      return PasswordLogin.refused(wait > Duration.zero
          ? wait
          : const Duration(milliseconds: GuessGate.fastSpacingMs));
    }
    _trying.add(c);
    try {
      final all = repeats(password.length);
      final sealed = _sealedOf(c, e);
      final hex = await _slow(() => offThread<List<Object>, String>(
          _openJob,
          [sealed ?? '', [for (final k in all) password * k], logN],
          debugLabel: 'terminal-password'));
      if (hex == null) {
        return const PasswordLogin.refused(
            Duration(milliseconds: GuessGate.fastSpacingMs));
      }
      // The key must be the one the password was set for.
      if (hex.isEmpty ||
          NostrCrypto.encodeNpub(NostrCrypto.derivePublicKey(hex)) !=
              e?['npub']) {
        _keepGate(c, e, gate.failedAt(now));
        _peerFailed(peer, now);
        return const PasswordLogin.refused();
      }
      if (!gate.clear) _keepGate(c, e, const GuessGate());
      return PasswordLogin.opened(NostrCrypto.encodeNsec(hex));
    } finally {
      _trying.remove(c);
    }
  }

  String? _sealedOf(String c, Map<String, dynamic>? e) {
    final k = _pepperKey(c);
    if (k == null || e == null) return null;
    try {
      final b = GcmBox.fromJson((e['box'] as Map).cast<String, dynamic>());
      return utf8.decode(KeyDerivation.decryptSync(b.ct, b.mac, k, b.iv));
    } catch (_) {
      return null;
    }
  }

  /// The key as hex, or empty. With nothing to open the same work is done on
  /// nothing, so the answer takes as long.
  static Future<String> _openJob(List<Object> a) async {
    final sealed = a[0] as String, tries = (a[1] as List).cast<String>();
    if (sealed.isEmpty) {
      Nip49.spend(tries.length, logN: a[2] as int);
      return '';
    }
    final r = await Nip49.open(sealed, tries);
    return r == null ? '' : HEX.encode(r.$1);
  }

  /// "6 h", "12 min", "20 s": how long to wait, in words.
  static String waitWords(Duration d) => d.inHours >= 1
      ? '${d.inHours + (d.inMinutes % 60 > 0 ? 1 : 0)} h'
      : d.inMinutes >= 1
          ? '${d.inMinutes + (d.inSeconds % 60 > 0 ? 1 : 0)} min'
          : '${d.inSeconds < 1 ? 1 : d.inSeconds} s';

  /// For tests.
  void debugForget() {
    _strangers.clear();
    _peers.clear();
  }
}
