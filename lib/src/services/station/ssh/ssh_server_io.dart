/*
 * SshServer -- the listening half of the SSH door (app/docs/plan-ssh.md,
 * D2): DoorListener with one SshConnection per client, and the host key
 * kept in a file of its own beside the other station keys.
 */
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import '../../terminal/door_connection.dart';
import '../../terminal/door_listener_io.dart';
import 'ssh_connection.dart';

class SshServer {
  final Uint8List hostPublic;
  final DoorListener _listener;

  SshServer._(SshDoor door, SimpleKeyPair hostKey, this.hostPublic)
      : _listener = DoorListener(DoorSeats((send, hangUp, peer, blame, held) =>
            SshConnection(
                peer: peer,
                blame: blame,
                held: held,
                hostKey: hostKey,
                hostPublic: hostPublic,
                door: door,
                send: send,
                hangUp: hangUp)));

  /// The seats of the door, for a client that comes another way than the port
  /// (services/terminal/terminal_rns.dart).
  DoorSeats get seats => _listener.seats;

  /// The host key from [keyFile] (a 32-byte Ed25519 seed, made on first use
  /// and readable by its owner only).
  static Future<SshServer> withKeyFile(SshDoor door, String keyFile) async {
    final kp = await Ed25519().newKeyPairFromSeed(await secretFile(keyFile));
    final pub = Uint8List.fromList((await kp.extractPublicKey()).bytes);
    return SshServer._(door, kp, pub);
  }

  /// A 32-byte secret in a file of its own: read, or made on first use. The
  /// file is owner-only before the secret is in it, and complete before it
  /// has its name.
  static Future<Uint8List> secretFile(String path) async {
    final f = File(path);
    if (!await f.exists()) {
      final part = File('$path.new');
      await part.create(recursive: true);
      try {
        await Process.run('chmod', ['600', part.path]);
      } on ProcessException {
        // Android keeps an app folder private by itself.
      }
      await part.writeAsBytes(SecretKeyData.random(length: 32).bytes,
          flush: true);
      await part.rename(path);
    }
    final h = await f.open();
    try {
      final b = await h.read(32);
      if (b.length != 32) throw StateError('damaged key file: $path');
      return b;
    } finally {
      await h.close();
    }
  }

  String get fingerprint => SshConnection.fingerprint(hostPublic);
  int get port => _listener.port;
  Future<void> listen(int port, {InternetAddress? address}) =>
      _listener.listen(port, address: address);
  Future<void> close() => _listener.close();
}
