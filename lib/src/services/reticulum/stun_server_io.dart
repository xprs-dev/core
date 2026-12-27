/*
 * STUN (RFC 8489), the one question a direct lane needs answered: "from
 * which address do you see me?". A hub answers it for its clients, so two of
 * them behind home routers can find each other (reticulum-dart
 * direct_lanes.dart) and no company's server is asked.
 *
 * It keeps nothing, and an answer is not larger than the question by enough
 * to be of use to anybody who lies about where they are.
 */
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import '../log_service.dart';

/// The answer to a Binding request [q] that came from [from]:[port], or null
/// when [q] is not one.
Uint8List? stunAnswer(Uint8List q, InternetAddress from, int port) {
  if (q.length < 20 || q[0] != 0x00 || q[1] != 0x01) return null;
  if (q[4] != 0x21 || q[5] != 0x12 || q[6] != 0xA4 || q[7] != 0x42) return null;
  if ((q[2] << 8 | q[3]) != q.length - 20) return null;
  var a = from.rawAddress;
  // An IPv4 client on a socket that hears both: ::ffff:a.b.c.d.
  if (a.length == 16 &&
      a[10] == 0xFF &&
      a[11] == 0xFF &&
      a.take(10).every((v) => v == 0)) {
    a = Uint8List.sublistView(a, 12);
  }
  final out = Uint8List(20 + 8 + a.length);
  out
    ..[0] = 0x01 // Binding success
    ..[1] = 0x01
    ..[3] = 8 + a.length
    ..setRange(4, 20, q, 4)
    ..[21] = 0x20 // XOR-MAPPED-ADDRESS
    ..[23] = 4 + a.length
    ..[25] = a.length == 4 ? 1 : 2
    ..[26] = (port >> 8) ^ q[4]
    ..[27] = (port & 0xFF) ^ q[5];
  for (var i = 0; i < a.length; i++) {
    out[28 + i] = a[i] ^ q[4 + i];
  }
  return out;
}

class StunServer {
  StunServer._(this._sockets);
  final List<RawDatagramSocket> _sockets;

  /// More questions than this in a second are not answered.
  static int perSecond = 200;
  int answered = 0;
  int _second = 0, _inSecond = 0;

  int get port => _sockets.isEmpty ? 0 : _sockets.first.port;

  static Future<StunServer?> start(int port,
      {List<InternetAddress>? on}) async {
    final socks = <RawDatagramSocket>[];
    for (final a in on ?? [InternetAddress.anyIPv4, InternetAddress.anyIPv6]) {
      try {
        socks.add(await RawDatagramSocket.bind(a, port));
      } catch (e) {
        // No IPv6 here, or the first socket hears both.
        LogService.instance.add('STUN: not on ${a.address}: $e');
      }
    }
    if (socks.isEmpty) return null;
    final s = StunServer._(socks);
    for (final k in socks) {
      k.listen((e) {
        if (e != RawSocketEvent.read) return;
        for (Datagram? d; (d = k.receive()) != null;) {
          s._answer(k, d!);
        }
      }, onError: (Object _) {});
    }
    return s;
  }

  void _answer(RawDatagramSocket k, Datagram d) {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if (now != _second) {
      _second = now;
      _inSecond = 0;
    }
    if (++_inSecond > perSecond) return;
    final a = stunAnswer(d.data, d.address, d.port);
    if (a == null) return;
    answered++;
    k.send(a, d.address, d.port);
  }

  void close() {
    for (final s in _sockets) {
      s.close();
    }
  }
}
