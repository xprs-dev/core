/*
 * The SSH binary packet (RFC 4253 section 6) under AES-GCM (RFC 5647 as
 * OpenSSH numbers it), and the keys of one direction: what the server half
 * (ssh_connection.dart) and the client half (ssh_client.dart) both do with
 * every packet. Pure; nothing here knows which side it is on.
 */
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';
import 'package:pointycastle/export.dart' as pc;

/// The key and the running nonce of one direction.
class SshKeys {
  final Uint8List key;
  final Uint8List fixed; // first 4 bytes of the IV
  int counter; // last 8 bytes of the IV, as a number
  SshKeys(this.key, Uint8List iv)
      : fixed = Uint8List.fromList(iv.sublist(0, 4)),
        counter = _u64(iv, 4);

  static int _u64(Uint8List b, int o) {
    var v = 0;
    for (var i = 0; i < 8; i++) {
      v = (v << 8) | b[o + i];
    }
    return v;
  }

  Uint8List nonce() {
    final n = Uint8List(12)..setRange(0, 4, fixed);
    var c = counter;
    for (var i = 11; i >= 4; i--) {
      n[i] = c & 0xff;
      c >>= 8;
    }
    return n;
  }

  void step() => counter++;
}

/// A packet that cannot be one: the connection ends.
class SshPacketException implements Exception {
  final String what;
  const SshPacketException(this.what);
  @override
  String toString() => 'SshPacketException: $what';
}

/// One packet taken off the front of a buffer.
class SshTaken {
  final Uint8List payload;

  /// How many bytes of the buffer it was.
  final int used;
  const SshTaken(this.payload, this.used);
}

class SshPackets {
  /// The longest packet either half accepts.
  static const int maxPacket = 35000;

  static Uint8List random(int n) =>
      Uint8List.fromList(SecretKeyData.random(length: n).bytes);

  /// The first packet in [buf], or null while it is not whole. [keys] null:
  /// before the first NEWKEYS, in the clear. Throws [SshPacketException].
  static SshTaken? take(Uint8List buf, SshKeys? keys) {
    if (buf.length < 4) return null;
    final len = (buf[0] << 24) | (buf[1] << 16) | (buf[2] << 8) | buf[3];
    if (len > maxPacket || len < 5) {
      throw const SshPacketException('bad packet length');
    }
    final total = 4 + len + (keys == null ? 0 : 16);
    if (buf.length < total) return null;
    Uint8List body;
    if (keys == null) {
      body = Uint8List.fromList(buf.sublist(4, 4 + len));
    } else {
      final aad = Uint8List.fromList(buf.sublist(0, 4));
      final g = pc.GCMBlockCipher(pc.AESEngine())
        ..init(
            false,
            pc.AEADParameters(
                pc.KeyParameter(keys.key), 128, keys.nonce(), aad));
      try {
        body = g.process(Uint8List.fromList(buf.sublist(4, total)));
      } catch (_) {
        throw const SshPacketException('bad packet');
      }
      keys.step();
    }
    final pad = body[0];
    if (pad + 1 > body.length) throw const SshPacketException('bad padding');
    return SshTaken(Uint8List.sublistView(body, 1, body.length - pad), total);
  }

  /// [payload] as the bytes of one packet. [keys] null: in the clear.
  static Uint8List seal(Uint8List payload, SshKeys? keys) {
    final block = keys == null ? 8 : 16;
    final lead = keys == null ? 4 : 0; // the length counts in the clear only
    var pad = block - ((lead + 1 + payload.length) % block);
    if (pad < 4) pad += block;
    final body = Uint8List(1 + payload.length + pad);
    body[0] = pad;
    body.setRange(1, 1 + payload.length, payload);
    body.setRange(1 + payload.length, body.length, random(pad));
    final len = body.length;
    final head = Uint8List(4)
      ..[0] = (len >> 24) & 0xff
      ..[1] = (len >> 16) & 0xff
      ..[2] = (len >> 8) & 0xff
      ..[3] = len & 0xff;
    if (keys == null) {
      return Uint8List(4 + len)
        ..setRange(0, 4, head)
        ..setRange(4, 4 + len, body);
    }
    final g = pc.GCMBlockCipher(pc.AESEngine())
      ..init(
          true,
          pc.AEADParameters(
              pc.KeyParameter(keys.key), 128, keys.nonce(), head));
    final enc = g.process(body);
    keys.step();
    return Uint8List(4 + enc.length)
      ..setRange(0, 4, head)
      ..setRange(4, 4 + enc.length, enc);
  }

  /// Key material from one exchange (RFC 4253 7.2): [letter] `A`..`F`,
  /// [kMp] the shared secret as an mpint, [hash] the exchange hash.
  static Uint8List derive(String letter, int n, Uint8List kMp,
      Uint8List hash, Uint8List sessionId) {
    var out = crypto.sha256
        .convert([...kMp, ...hash, letter.codeUnitAt(0), ...sessionId]).bytes;
    while (out.length < n) {
      out = [
        ...out,
        ...crypto.sha256.convert([...kMp, ...hash, ...out]).bytes
      ];
    }
    return Uint8List.fromList(out.sublist(0, n));
  }
}
