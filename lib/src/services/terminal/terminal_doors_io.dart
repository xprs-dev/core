/*
 * TerminalDoors -- opens the SSH door on the port the owner chose
 * (app/docs/plan-ssh.md): every host runs it, a phone and a desktop with the
 * Bridges switch, a server from its config. Off until turned on, and then
 * nothing is opened, made or read.
 *
 * Also wires TerminalPasswords to this machine: its store
 * (`terminal/passwords.zx`) and its pepper (`terminal/passwords.pepper`, 32
 * random bytes, owner-only, in no store).
 */
import 'dart:convert';
import 'dart:typed_data';
import 'dart:async';
import 'dart:io';

import '../../platform/core_host.dart';
import '../../profile/device_identity.dart';
import '../../profile/storage_paths.dart';
import '../../util/observable.dart';
import '../../storage/store_db.dart';
import '../log_service.dart';
import '../reticulum/rns_service.dart';
import '../station/ssh/ssh_server_io.dart';
import '../xprs/xprs_sig.dart' show xprsProfileScalar;
import 'terminal_door.dart';
import 'terminal_logins_io.dart';
import 'terminal_passwords.dart';
import 'terminal_rns.dart';
import '../people/xprs_notices.dart';
import 'terminal_stats.dart';

class TerminalDoors {
  TerminalDoors._();
  static final TerminalDoors instance = TerminalDoors._();

  /// For tests: a set of its own, under [dir].
  TerminalDoors.forTest(String dir) : _dir = dir;

  String? _dir;
  SshServer? _ssh;

  /// The key this machine answers with as a station: the device's, or on a
  /// server its profile's.
  static BigInt? stationScalar() {
    final dev = DeviceIdentity.instance;
    return dev.ready ? dev.scalar : xprsProfileScalar();
  }
  int _want = 0;

  /// Moves when the door opened, closed or was refused.
  final Observable<int> revision = Observable(0);

  /// The port the door is open on, 0 when closed.
  int get sshPort => _ssh?.port ?? 0;

  /// Why a door that should be open is not; empty otherwise.
  String sshError = '';

  /// The fingerprint of the SSH host key, while the door is open.
  String get sshFingerprint => _ssh?.fingerprint ?? '';

  Future<void> _turn = Future.value();

  /// Open, move or close the door to match [port] (0: closed). One change at a
  /// time: the host at start and the owner on a switch may ask together.
  Future<void> apply(int port, TerminalDoor Function() door) =>
      _turn = _turn.then((_) => _apply(port, door)).catchError((Object e) {
        LogService.instance.add('terminal: $e');
      });

  Future<void> _apply(int port, TerminalDoor Function() door) async {
    final dir = _dir ??= '${xprsBaseDir()}/terminal';
    await _dropLockedKeys(dir);
    if (port != _want || port == 0) {
      await _ssh?.close();
      _ssh = null;
      _logins?.stop();
      _logins = null;
      sshError = '';
    }
    _want = port;
    if (port != 0 && _ssh == null) {
      try {
        final d = door();
        await _keepPasswords(dir, d.passwords);
        TerminalStats.instance.init('$dir/stats.zx');
        XprsNotices.instance
          ..wanted = TerminalStats.instance.knows
          ..init('$dir/notices.zx');
        _logins ??= TerminalLogins(
            passwords: d.passwords, scalar: stationScalar, dir: '$dir/in')
          ..start();
        final s =
            await SshServer.withKeyFile(d.ssh(), '$dir/ssh_host_ed25519');
        await s.listen(port);
        _ssh = s;
        sshError = '';
        _overReticulum();
        LogService.instance
            .add('terminal: SSH on port ${s.port}, ${s.fingerprint}');
      } on SocketException catch (e) {
        sshError =
            e.osError?.message ?? (e.message.isEmpty ? '$e' : e.message);
        LogService.instance.add('terminal: SSH on port $port: $e');
      }
    }
    // A phone keeps answering with its screen off while the door is open.
    if (_ssh != null) {
      await CoreHost.keepAlive.hold('terminal');
    } else {
      await CoreHost.keepAlive.release('terminal');
    }
    revision.value++;
  }

  /// The same door for whoever reaches this device over Reticulum. Answered
  /// for as long as the program runs: `closed` while the door is.
  void _overReticulum() {
    if (_rns != null || !identical(this, instance)) return;
    final r = _rns = TerminalRns(
        seats: () => _ssh?.seats,
        channelOf: RnsService.instance.requestChannel,
        closeLink: RnsService.instance.closeRequestLink);
    RnsService.instance.serveRequests(TerminalRns.path, r.answer);
  }

  TerminalRns? _rns;

  ZxSqlDb? _db;
  TerminalLogins? _logins;

  /// Passwords set in the app are found while the door is open.
  bool searching(String user) => _logins?.searching(user) ?? false;
  Future<int> findPassword(String user, {bool wait = false}) =>
      _logins?.ready(user, wait: wait) ?? Future.value(0);

  /// Where [p] keeps the locked keys on this machine; wired once.
  Future<void> _keepPasswords(String dir, TerminalPasswords p) async {
    if (_db != null) return;
    await Directory(dir).create(recursive: true);
    final pepper = await SshServer.secretFile('$dir/passwords.pepper');
    final kv = (_db = openStoreDb('$dir/passwords.zx')).kv('entries');
    try {
      await Process.run('chmod', ['600', '$dir/passwords.zx']);
    } on ProcessException {
      // Android keeps an app folder private by itself.
    }
    Uint8List k(String c) => Uint8List.fromList(utf8.encode(c));
    p
      ..pepper = (() => pepper)
      ..count = (() => kv.length)
      ..read = (c) {
        final v = kv.get(k(c));
        if (v == null) return null;
        try {
          return (jsonDecode(utf8.decode(v)) as Map).cast<String, dynamic>();
        } catch (_) {
          return null;
        }
      }
      // Written at once, not behind: a count of guesses outlives a crash.
      ..write = (c, e) {
        if (e == null) {
          kv.delete(k(c));
        } else {
          kv.put(k(c), Uint8List.fromList(utf8.encode(jsonEncode(e))));
        }
      };
  }

  /// For two days (2026-12-22 and 23) people could leave their key here,
  /// locked under a password. No key is kept any more, so those go.
  static Future<void> _dropLockedKeys(String dir) async {
    for (final n in ['keys.zx', 'keys.zx.zx-lock', 'pepper']) {
      final f = File('$dir/$n');
      if (!await f.exists()) continue;
      await f.delete();
      LogService.instance.add('terminal: $n deleted, no key is kept here');
    }
  }

  Future<void> close() async {
    await _turn;
    _logins?.stop();
    _logins = null;
    await _ssh?.close();
    _ssh = null;
    _want = 0;
    _db?.dispose();
    _db = null;
    TerminalStats.instance.close();
    XprsNotices.instance.close();
  }
}
