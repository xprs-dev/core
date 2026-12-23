/*
 * DoorListener -- the TCP half every terminal door shares: a port, one
 * [DoorConnection] per client, how many at once, and a deadline for the
 * login.
 */
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'door_connection.dart';

/// [peer] is one household or machine for counting: an IPv4 address, or the /64
/// of an IPv6 one, which is what one subscriber has.
typedef DoorMake = DoorConnection Function(void Function(Uint8List bytes) send,
    void Function() hangUp, String peer);

class DoorListener {
  /// The login must be done within this. One deadline per connection.
  static const Duration loginDeadline = Duration(minutes: 1);

  /// Nobody typed for this long: closed, and with it the key it opened.
  final Duration idle;

  /// At most this many connections at once, and per address.
  static const int maxConnections = 64;
  static const int maxPerAddress = 8;

  final DoorMake make;
  ServerSocket? _socket;
  final Map<Socket, DoorConnection> _open = {};
  final Map<String, int> _perAddress = {};

  DoorListener(this.make, {this.idle = const Duration(minutes: 30)});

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
    final who = s.remoteAddress.address;
    if (_open.length >= maxConnections ||
        (_perAddress[who] ?? 0) >= maxPerAddress) {
      s.destroy();
      return;
    }
    _perAddress[who] = (_perAddress[who] ?? 0) + 1;
    try {
      s.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}
    var gone = false;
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
      // What was written last (a reason, an exit status) still goes out;
      // a client that never reads it is dropped.
      s
          .flush()
          .timeout(const Duration(seconds: 5))
          .catchError((Object _) {})
          .whenComplete(s.destroy);
    }

    final c = make((b) {
      if (!gone) s.add(b);
    }, end, peerOf(s.remoteAddress));
    _open[s] = c;
    // One-shot: the login first, then what is left of the idle time.
    void idleDue() {
      final quiet = DateTime.now().millisecondsSinceEpoch - c.lastTypedMs;
      final left = idle.inMilliseconds - quiet;
      if (left <= 0) {
        c.sendAway('Connection closed after ${idle.inMinutes} minutes without typing.');
      } else {
        deadline = Timer(Duration(milliseconds: left), idleDue);
      }
    }

    deadline = Timer(loginDeadline, () {
      if (!c.loggedIn) return c.sendAway('Login took too long.');
      idleDue();
    });
    // A write to a client that vanished fails here, not in the zone.
    s.done.then((_) {}, onError: (Object _) => c.lost());
    s.listen(c.feed,
        onDone: c.lost, onError: (Object _) => c.lost(), cancelOnError: true);
    c.start();
  }

  Future<void> close() async {
    await _socket?.close();
    _socket = null;
    for (final c in _open.values.toList()) {
      c.lost();
    }
  }
}
