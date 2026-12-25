/*
 * XprsLogin -- the password a person sets in the app, to log in at stations
 * such as xprs.chat (app/docs/plan-ssh.md, "The password set in the app").
 *
 * [set] locks the key of the active profile under the password, makes the
 * login file (login_file.dart) for the stations the person allows, and
 * publishes it like any file of theirs: the bytes in the media store of this
 * device, a signed `t:file tag:login` for the archives. A station that is
 * allowed finds it at login (TerminalLogins).
 *
 * The password is not kept. What is kept is the file and its description, in
 * the profile, to publish them again with the daily decoration: an archive
 * may have dropped its copy.
 */
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart';

import '../../platform/core_host.dart';
import '../../platform/off_thread.dart';
import '../../profile/profile_service.dart';
import '../../profile/profile_storage.dart';
import '../../util/observable.dart';
import '../reticulum/rns_service.dart';
import '../xprs/xprs_fetch.dart';
import '../xprs/xprs_file_acl.dart';
import '../xprs/xprs_folder.dart';
import '../xprs/xprs_primary.dart';
import '../xprs/xprs_publisher.dart';
import '../xprs/xprs_sig.dart' show xprsProfileScalar;
import '../xprs/xprs_vocab.dart' show xprsNowTs, xprsParseTs;
import 'login_file.dart';
import 'terminal_keys.dart';
import 'terminal_passwords.dart';

class XprsLogin {
  XprsLogin({
    ProfileStorage? Function()? storage,
    BigInt? Function()? scalar,
    String Function()? callsign,
    Future<String?> Function(String station)? keyOf,
    Future<bool> Function(Uint8List bytes, String wire, List<String> stations)?
        publish,
    Stream<void> Function()? online,
    this.logN = Nip49.defaultLogN,
    int Function()? nowMs,
  })  : _storage = storage ??
            (() => ProfileService.instance.activeProfileStorage()),
        _scalar = scalar ?? xprsProfileScalar,
        _callsign = callsign ??
            (() =>
                ProfileService.instance.activeProfile?.wireCallsign.trim() ??
                ''),
        _keyOf = keyOf ?? _stationKey,
        _publish = publish ?? _air,
        _online = online ?? (() => RnsService.instance.uplinkUps),
        _nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  static final XprsLogin instance = XprsLogin();

  final ProfileStorage? Function() _storage;
  final BigInt? Function() _scalar;
  final String Function() _callsign;
  final Future<String?> Function(String station) _keyOf;

  /// Puts it out; true when the internet took it.
  final Future<bool> Function(
      Uint8List bytes, String wire, List<String> stations) _publish;

  /// An internet uplink came up.
  final Stream<void> Function() _online;
  StreamSubscription<void>? _waiting;
  final int logN;
  final int Function() _nowMs;

  static const String path = 'terminal/login.json';

  /// Moves when the password or the stations changed.
  final Observable<int> revision = Observable(0);

  /// What is published now; null: nothing read yet.
  ({String call, LoginFile? file, String text, String wire, int at})? _now;

  Future<void> _load() async {
    final call = _callsign();
    if (_now != null && _now!.call == call) return;
    final none = (call: call, file: null, text: '', wire: '', at: 0);
    try {
      final t = await _storage()?.readString(path);
      if (t == null) {
        _now = none;
        return;
      }
      final j = jsonDecode(t) as Map;
      final text = j['file'] as String;
      _now = (
        call: call,
        file: LoginFile.parse(Uint8List.fromList(utf8.encode(text))),
        text: text,
        wire: j['wire'] as String,
        at: (j['at'] as num).toInt()
      );
    } catch (_) {
      _now = none;
    }
  }

  /// `set`, when (`at`, ms) and at which `stations` it logs in.
  Future<Map<String, dynamic>> state() async {
    await _load();
    final f = _now!.file;
    return {
      'set': f != null && f.boxes.isNotEmpty,
      'at': _now!.at,
      'stations': f?.boxes.keys.toList() ?? const <String>[],
    };
  }

  /// Why [password] cannot be chosen; null when it can.
  PasswordFault? fault(String password) =>
      TerminalPasswords.fault(password, _callsign(),
          min: TerminalPasswords.passwordMinFile);

  /// Lock the key of the person under [password], for the stations allowed
  /// until now or xprs.chat. Null when done, else why not.
  Future<String?> set(String password) async {
    final why = fault(password);
    if (why != null) return why.name;
    final d = _scalar();
    if (d == null) return 'locked';
    await _load();
    final was = _now!.file?.boxes ?? const {};
    final to = was.isEmpty
        ? {kXprsPrimaryCallsign: HEX.encode(xprsPrimaryPub())}
        : {for (final b in was.entries) b.key: b.value.key};
    final sealed = await TerminalPasswords.lock(d, password, logN: logN);
    return _write(d, sealed, to);
  }

  /// Let the password log in at [stations] and nowhere else. The password is
  /// not needed: the person opens their own boxes.
  Future<String?> allow(List<String> stations) async {
    final d = _scalar();
    if (d == null) return 'locked';
    await _load();
    final f = _now!.file;
    if (f == null || f.boxes.isEmpty) return 'none_set';
    final to = <String, String>{};
    for (final s in stations) {
      final c = TerminalKeys.norm(s);
      if (!RegExp(r'^X3[A-Z0-9]{2,5}$').hasMatch(c)) return 'station';
      final k = f.boxes[c]?.key ??
          (xprsIsPrimary(c) ? HEX.encode(xprsPrimaryPub()) : await _keyOf(c));
      if (k == null) return 'unknown';
      to[c] = k;
    }
    if (to.isEmpty) return 'station';
    if (to.length > LoginFile.maxStations) return 'many';
    final sealed = await offThread<List<Object>, String?>(
        _reopen, [_now!.text, d, logN < LoginFile.minLogN ? logN : LoginFile.minLogN],
        debugLabel: 'login-file');
    if (sealed == null) return 'none_set';
    return _write(d, sealed, to);
  }

  /// No password any more: a file that lets nobody in takes the place of the
  /// one before, at every station that sees it.
  Future<String?> remove() async {
    final d = _scalar();
    if (d == null) return 'locked';
    await _load();
    if (_now!.file == null) return null;
    return _write(d, '', const {});
  }

  static String? _reopen(List<Object> a) =>
      LoginFile.parse(Uint8List.fromList(utf8.encode(a[0] as String)))
          ?.openAsPerson(a[1] as BigInt, least: a[2] as int);

  static Uint8List _compose(List<Object> a) => LoginFile.compose(
      a[0] as BigInt, a[1] as String, (a[2] as Map).cast<String, String>());

  Future<String?> _write(
      BigInt d, String sealed, Map<String, String> to) async {
    final call = _callsign();
    final st = _storage();
    if (call.isEmpty || st == null) return 'locked';
    final bytes = await offThread<List<Object>, Uint8List>(
        _compose, [d, sealed, to],
        debugLabel: 'login-file');
    // Signed to the second, and the newest counts: never the same second.
    final last = xprsParseTs(_wireTs(_now!.wire)) ?? 0;
    final at = _nowMs() > last + 1000 ? _nowMs() : last + 1000;
    final p = xprsDescribeMember(
        self: call,
        entry: XprsFolderEntry(
            shaHex: sha256.convert(bytes).toString(),
            size: bytes.length,
            name: LoginFile.name),
        ts: xprsNowTs(at),
        key: d,
        tag: LoginFile.tag);
    if (p == null) return 'locked';
    final text = utf8.decode(bytes), wire = p.encode();
    await st.writeString(
        path, jsonEncode({'file': text, 'wire': wire, 'at': at}));
    final before = _now!.file?.boxes.keys ?? const <String>[];
    _now = (
      call: call,
      file: LoginFile.parse(bytes),
      text: text,
      wire: wire,
      at: at
    );
    revision.value++;
    // Those that are no longer allowed hear of it as well.
    unawaited(_out(bytes, wire, {...to.keys, ...before}.toList()));
    return null;
  }

  /// Out now, and once more when the internet is back if it was away: a
  /// password that was removed must not stay good for a day.
  Future<void> _out(Uint8List bytes, String wire, List<String> stations) async {
    final before = _waiting;
    _waiting = null;
    if (before != null) await before.cancel();
    if (await _publish(bytes, wire, stations)) return;
    _waiting ??= _online().listen((_) {
      if (_now?.wire == wire) unawaited(_out(bytes, wire, stations));
    });
  }

  static String? _wireTs(String wire) =>
      RegExp(r' ts:(\S+)').firstMatch(wire)?[1];

  /// Once a day, with the decoration.
  Future<void> again() async {
    await _load();
    final n = _now!;
    if (n.wire.isEmpty) return;
    await _out(Uint8List.fromList(utf8.encode(n.text)), n.wire,
        n.file?.boxes.keys.toList() ?? const []);
  }

  static Future<String?> _stationKey(String c) async {
    final known = RnsService.instance.pubkeyForCallsign(c);
    if (known != null) return known;
    await XprsFetch.instance
        .requestKeys(c, reason: 'login')
        .timeout(const Duration(seconds: 20), onTimeout: () => false);
    return RnsService.instance.pubkeyForCallsign(c);
  }

  static Future<bool> _air(
      Uint8List bytes, String wire, List<String> stations) async {
    final sha = sha256.convert(bytes).toString();
    CoreHost.mediaArchive()?.putBytes(bytes, 'json', name: LoginFile.name);
    XprsFileAcl.instance.bind(sha, scope: XprsFileScope.public);
    final pub = XprsPublisher.instance;
    // The key of the person goes first, as for a collection: a station that
    // does not reach hub1 checks the description against it.
    final key = pub.ownIdentityWire();
    if (key != null) pub.depositArchivers([key], what: 'login');
    final air = await pub.publishWire(wire, slot: 'login');
    if (air['reticulum'] != 'sent') return false;
    // Told directly as well: the station fetches the file while this device
    // is here.
    for (final s in stations) {
      if (key != null) await pub.handToOrHold(s, key);
      await pub.handToOrHold(s, wire);
    }
    return true;
  }
}
