/*
 * SshServer -- the listening half of the SSH door (app/docs/plan-ssh.md,
 * D2): a TCP port, one SshConnection per client, the host key kept in a
 * file of its own beside the other station keys.
 */
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'ssh_connection.dart';

class SshServer {
  /// A handshake and login must be done within this; then the connection is
  /// dropped. One deadline per connection, never a clock.
  static const Duration loginDeadline = Duration(seconds: 60);

  /// At most this many connections at once, and per address.
  static const int maxConnections = 64;
  static const int maxPerAddress = 8;

  final SshDoor door;
  final SimpleKeyPair hostKey;
  final Uint8List hostPublic;
  ServerSocket? _socket;
  final Set<Socket> _open = {};
  final Map<String, int> _perAddress = {};

  SshServer._(this.door, this.hostKey, this.hostPublic);

  /// The host key from [keyFile] (a 32-byte Ed25519 seed, made on first use
  /// and readable by its owner only).
  static Future<SshServer> withKeyFile(SshDoor door, String keyFile) async {
    final f = File(keyFile);
    Uint8List seed;
    if (await f.exists()) {
      seed = await readKeyFile(f, 32);
    } else {
      seed = Uint8List.fromList(SecretKeyData.random(length: 32).bytes);
      await f.parent.create(recursive: true);
      await f.writeAsBytes(seed, flush: true);
      try {
        await Process.run('chmod', ['600', keyFile]);
      } catch (_) {}
    }
    if (seed.length != 32) throw StateError('bad SSH host key file');
    final kp = await Ed25519().newKeyPairFromSeed(seed);
    final pub = Uint8List.fromList((await kp.extractPublicKey()).bytes);
    return SshServer._(door, kp, pub);
  }

  /// The first [n] bytes of a key file, and never more: a key file that
  /// grew is not read whole (performance.md 8.9).
  static Future<Uint8List> readKeyFile(File f, int n) async {
    final h = await f.open();
    try {
      return await h.read(n);
    } finally {
      await h.close();
    }
  }

  String get fingerprint => SshConnection.fingerprint(hostPublic);

  int get port => _socket?.port ?? 0;

  Future<void> listen(int port, {InternetAddress? address}) async {
    _socket = await ServerSocket.bind(address ?? InternetAddress.anyIPv6, port,
        v6Only: false);
    _socket!.listen(_accept);
  }

  void _accept(Socket s) {
    final who = s.remoteAddress.address;
    if (_open.length >= maxConnections || (_perAddress[who] ?? 0) >= maxPerAddress) {
      s.destroy();
      return;
    }
    _open.add(s);
    _perAddress[who] = (_perAddress[who] ?? 0) + 1;
    try {
      s.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}
    var gone = false;
    late final SshConnection c;
    Timer? deadline;
    void end() {
      if (gone) return;
      gone = true;
      deadline?.cancel();
      _open.remove(s);
      final n = (_perAddress[who] ?? 1) - 1;
      if (n <= 0) {
        _perAddress.remove(who);
      } else {
        _perAddress[who] = n;
      }
      s.destroy();
    }

    c = SshConnection(
      hostKey: hostKey,
      hostPublic: hostPublic,
      door: door,
      send: (b) {
        if (!gone) s.add(b);
      },
      hangUp: end,
    );
    deadline = Timer(loginDeadline, () {
      if (!c.loggedIn) c.lost();
    });
    s.listen((d) => c.feed(Uint8List.fromList(d)),
        onDone: () {
          c.lost();
          end();
        },
        onError: (_) {
          c.lost();
          end();
        },
        cancelOnError: true);
    c.start();
  }

  Future<void> close() async {
    await _socket?.close();
    _socket = null;
    for (final s in _open.toList()) {
      s.destroy();
    }
    _open.clear();
    _perAddress.clear();
  }
}
