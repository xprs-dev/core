/*
 * TerminalDoors -- opens the terminal doors on the ports the owner chose
 * (app/docs/plan-ssh.md): every host runs it, a phone and a desktop with
 * the Bridges switches, a server from its config. Off until turned on, and
 * then nothing is opened, made or read.
 *
 * Also wires TerminalKeys to this machine: its store (`terminal/keys.zx`)
 * and its pepper (`terminal/pepper`, 32 random bytes, owner-only), both
 * outside every profile.
 */
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../../platform/core_host.dart';
import '../../profile/storage_paths.dart';
import '../../storage/store_db.dart';
import '../../util/observable.dart';
import '../log_service.dart';
import '../station/ssh/ssh_server_io.dart';
import '../station/telnet/telnet_connection.dart';
import 'door_listener_io.dart';
import 'terminal_door.dart';
import 'terminal_keys.dart';

/// What the owner chose; a port of 0 is a closed door.
typedef TerminalPorts = ({int ssh, int telnet});

class TerminalDoors {
  TerminalDoors._();
  static final TerminalDoors instance = TerminalDoors._();

  /// For tests: a set of its own, under [dir].
  TerminalDoors.forTest(String dir, this.keys) : _dir = dir;

  TerminalKeys keys = TerminalKeys.instance;
  String? _dir;
  ZxSqlDb? _db;
  SshServer? _ssh;
  DoorListener? _telnet;
  TerminalPorts _want = (ssh: 0, telnet: 0);

  /// Moves when a door opened, closed or was refused.
  final Observable<int> revision = Observable(0);

  /// The port each door is open on, 0 when closed.
  int get sshPort => _ssh?.port ?? 0;
  int get telnetPort => _telnet?.port ?? 0;

  /// Why a door that should be open is not; empty otherwise.
  String sshError = '', telnetError = '';

  /// The fingerprint of the SSH host key, while the door is open.
  String get sshFingerprint => _ssh?.fingerprint ?? '';

  Future<void>? _readying;

  /// Wire the key store to this machine, once. Safe to call again.
  Future<void> ready() => _readying ??= _ready().onError((Object e, st) {
        _readying = null; // the next call tries again
        Error.throwWithStackTrace(e, st);
      });

  Future<void> _ready() async {
    final dir = _dir ??= '${xprsBaseDir()}/terminal';
    await Directory(dir).create(recursive: true);
    final pepper = await SshServer.secretFile('$dir/pepper');
    final db = _db = openStoreDb('$dir/keys.zx');
    final kv = db.kv('entries');
    Uint8List k(String c) => Uint8List.fromList(utf8.encode(c));
    keys
      ..pepper = (() => pepper)
      ..count = (() => kv.length)
      ..read = (c) {
        final v = kv.get(k(c));
        if (v == null) return null;
        return (jsonDecode(utf8.decode(v)) as Map).cast<String, dynamic>();
      }
      // Written at once, not behind: a guess count must survive a crash.
      ..write = (c, e) {
        if (e == null) {
          kv.delete(k(c));
        } else {
          kv.put(k(c), Uint8List.fromList(utf8.encode(jsonEncode(e))));
        }
      };
  }

  Future<void> _turn = Future.value();

  /// Open, move or close the doors to match [ports]. One change at a time:
  /// the host at start and the owner on a switch may ask together.
  Future<void> apply(TerminalPorts ports, TerminalDoor Function() door) =>
      _turn = _turn.then((_) => _apply(ports, door)).catchError((Object e) {
        LogService.instance.add('terminal: $e');
      });

  Future<void> _apply(TerminalPorts ports, TerminalDoor Function() door) async {
    if (ports.ssh != _want.ssh || ports.ssh == 0) {
      await _ssh?.close();
      _ssh = null;
      sshError = '';
    }
    if (ports.telnet != _want.telnet || ports.telnet == 0) {
      await _telnet?.close();
      _telnet = null;
      telnetError = '';
    }
    _want = ports;
    if (ports.ssh != 0 || ports.telnet != 0) {
      await ready();
      if (ports.ssh != 0 && _ssh == null) {
        try {
          final s = await SshServer.withKeyFile(
              door().ssh(), '$_dir/ssh_host_ed25519');
          await s.listen(ports.ssh);
          _ssh = s;
          sshError = '';
          LogService.instance
              .add('terminal: SSH on port ${s.port}, ${s.fingerprint}');
        } on SocketException catch (e) {
          sshError = _why(e);
          LogService.instance.add('terminal: SSH on port ${ports.ssh}: $e');
        }
      }
      if (ports.telnet != 0 && _telnet == null) {
        final d = door();
        final t = DoorListener((send, hangUp) =>
            TelnetConnection(send: send, hangUp: hangUp, session: d.telnet));
        try {
          await t.listen(ports.telnet);
          _telnet = t;
          telnetError = '';
          LogService.instance.add('terminal: Telnet on port ${t.port}');
        } on SocketException catch (e) {
          telnetError = _why(e);
          LogService.instance
              .add('terminal: Telnet on port ${ports.telnet}: $e');
        }
      }
    }
    // A phone keeps answering with its screen off while a door is open.
    if (_ssh != null || _telnet != null) {
      await CoreHost.keepAlive.hold('terminal');
    } else {
      await CoreHost.keepAlive.release('terminal');
    }
    revision.value++;
  }

  static String _why(SocketException e) =>
      e.osError?.message ?? (e.message.isEmpty ? '$e' : e.message);

  Future<void> close() async {
    await _turn;
    await _ssh?.close();
    await _telnet?.close();
    _ssh = null;
    _telnet = null;
    _want = (ssh: 0, telnet: 0);
    _db?.dispose();
    _db = null;
    _readying = null;
  }
}
