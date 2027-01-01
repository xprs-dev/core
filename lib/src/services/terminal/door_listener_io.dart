/*
 * DoorListener -- the TCP half of a terminal door: a port, and one
 * [DoorConnection] per client, seated by [DoorSeats].
 */
import 'dart:async';
import 'dart:io';

import 'door_connection.dart';

class DoorListener {
  final DoorSeats seats;
  ServerSocket? _socket;

  DoorListener(this.seats);

  int get port => _socket?.port ?? 0;

  static String peerOf(InternetAddress a) {
    final b = a.rawAddress;
    if (b.length != 16) return a.address;
    // An IPv4 client on a socket for both: ::ffff:a.b.c.d.
    final v4 = b.take(10).every((x) => x == 0) && b[10] == 255 && b[11] == 255;
    return v4 ? b.sublist(12).join('.') : b.take(8).join(':');
  }

  Future<void> listen(int port, {InternetAddress? address}) async {
    if (address != null) {
      _socket = await ServerSocket.bind(address, port);
    } else {
      try {
        // One socket for both families; a machine with IPv6 off has none.
        _socket = await ServerSocket.bind(InternetAddress.anyIPv6, port);
      } on SocketException {
        _socket = await ServerSocket.bind(InternetAddress.anyIPv4, port);
      }
    }
    _socket!.listen(_accept);
  }

  void _accept(Socket s) {
    // Counted by household: one IPv4 address, the /64 of an IPv6 one. This
    // machine itself is many people in one place (tests, its own programs).
    final peer = peerOf(s.remoteAddress);
    final c = seats.take(peer, peer,
        shared: s.remoteAddress.isLoopback || peer.startsWith('127.'),
        send: s.add,
        // What was written last still goes out; a client that never reads it
        // is dropped.
        hangUp: () => s
            .flush()
            .timeout(const Duration(seconds: 5))
            .catchError((Object _) {})
            .whenComplete(s.destroy));
    if (c == null) {
      // Nothing is said and nothing computed for who is not let in.
      s.destroy();
      return;
    }
    try {
      s.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}
    // A write to a client that vanished fails here, not in the zone.
    s.done.then((_) {}, onError: (Object _) => c.lost());
    s.listen(c.feed,
        onDone: c.lost, onError: (Object _) => c.lost(), cancelOnError: true);
    c.start();
  }

  Future<void> close() async {
    await _socket?.close();
    _socket = null;
    seats.close();
  }
}
