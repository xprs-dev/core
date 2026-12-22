/*
 * TerminalDoors -- opens the terminal doors on the ports the owner chose
 * (app/docs/plan-ssh.md): every host runs it, a phone and a desktop with
 * the Bridges switches, a server from its config. Off until turned on.
 *
 * Also wires TerminalKeys to this machine: its store (`terminal/keys.zx`)
 * and its pepper (`terminal/pepper`, 32 random bytes, owner-only), both
 * beside the device key, outside every profile.
 */
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import '../../platform/core_host.dart';
import '../../storage/store_db.dart';
import '../log_service.dart';
import '../station/ssh/ssh_server_io.dart';
import 'terminal_door.dart';
import 'terminal_keys.dart';

class TerminalDoors {
  TerminalDoors._();
  static final TerminalDoors instance = TerminalDoors._();

  ZxSqlDb? _db;
  Uint8List? _pepper;
  SshServer? _ssh;
  int _sshPort = 0;
  String _dir = '';

  /// The fingerprint of the SSH host key, for the Bridges page and the
  /// station page; empty until the door was first opened.
  String get sshFingerprint => _ssh?.fingerprint ?? '';
  int get sshPort => _ssh == null ? 0 : _sshPort;

  /// Wire the key store to this machine, once. Safe to call again.
  Future<void> ready() async {
    if (_db != null) return;
    final base = await CoreHost.appSupportDir() ??
        Platform.environment['HOME'] ??
        '.';
    _dir = '$base/terminal';
    await Directory(_dir).create(recursive: true);
    final pf = File('$_dir/pepper');
    if (!await pf.exists()) {
      await pf.writeAsBytes(SecretKeyData.random(length: 32).bytes, flush: true);
      await _ownerOnly(pf.path);
    }
    _pepper = await SshServer.readKeyFile(pf, 32);
    final db = openStoreDb('$_dir/keys.zx');
    _db = db;
    final kv = db.kv('entries');
    Uint8List k(String c) => Uint8List.fromList(utf8.encode(c));
    TerminalKeys.instance
      ..pepper = (() => _pepper)
      ..read = (c) {
        final v = kv.get(k(c));
        if (v == null) return null;
        return (jsonDecode(utf8.decode(v)) as Map).cast<String, dynamic>();
      }
      // Written at once, not behind: a guess count must survive a crash.
      ..write = (c, e) => e == null
          ? kv.delete(k(c))
          : kv.put(k(c), Uint8List.fromList(utf8.encode(jsonEncode(e))));
  }

  static Future<void> _ownerOnly(String path) async {
    try {
      await Process.run('chmod', ['600', path]);
    } catch (_) {}
  }

  /// Open, move or close the doors to match the settings.
  Future<void> apply({
    required bool sshOn,
    required int sshPort,
    required String Function() host,
    required Set<String> Function() allow,
  }) async {
    await ready();
    if (!sshOn || sshPort != _sshPort) {
      await _ssh?.close();
      _ssh = null;
    }
    if (sshOn && _ssh == null) {
      final door = TerminalDoor(host: host, allow: allow);
      final s = await SshServer.withKeyFile(door.ssh(), '$_dir/ssh_host_ed25519');
      try {
        await s.listen(sshPort);
        _ssh = s;
        _sshPort = sshPort;
        LogService.instance
            .add('terminal: SSH on port $sshPort, ${s.fingerprint}');
      } catch (e) {
        LogService.instance.add('terminal: SSH port $sshPort refused: $e');
      }
    }
  }

  /// The owner list as the settings keep it (comma separated).
  static Set<String> allowList(String csv) => {
        for (final c in csv.split(RegExp(r'[\s,]+')))
          if (c.trim().isNotEmpty) TerminalKeys.norm(c)
      };

  Future<void> close() async {
    await _ssh?.close();
    _ssh = null;
    _db?.dispose();
    _db = null;
  }
}
