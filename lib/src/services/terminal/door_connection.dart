/*
 * What a terminal door hands around: one client connection (SSH)
 * as the listener sees it, and one text session as the shell sees it.
 */
import 'dart:async';
import 'dart:typed_data';

/// One client connection, without its socket: bytes in through [feed].
abstract interface class DoorConnection {
  void start();
  void feed(Uint8List bytes);

  /// The client went away, or is sent away.
  void lost();

  /// Close it, saying why first.
  void sendAway(String why);

  /// When the person last typed or asked for something (ms since epoch);
  /// what a client sends by itself to keep a line open does not count.
  int get lastTypedMs;

  /// The person proved who they are; until then a deadline runs.
  bool get loggedIn;
}

/// [peer] is one household or machine for counting: an IPv4 address, the /64
/// of an IPv6 one, or `reticulum` for everybody who comes that way.
typedef DoorMake = DoorConnection Function(void Function(Uint8List bytes) send,
    void Function() hangUp, String peer);

/// The rules every way in shares: how many at once, a deadline for the login,
/// and an end for whoever left the keyboard. A way in (a TCP port, a
/// Reticulum link) asks for a seat and carries the bytes.
class DoorSeats {
  /// The login must be done within this. One deadline per connection. Long
  /// enough to fetch a password from another program on a phone.
  static const Duration loginDeadline = Duration(minutes: 3);

  /// At most this many connections at once, and per place.
  static const int maxConnections = 64;
  static const int maxPerPlace = 8;

  /// Nobody typed for this long: closed, and with it the key it opened.
  final Duration idle;
  final DoorMake make;
  final Set<DoorConnection> _open = {};
  final Map<String, int> _perPlace = {};

  DoorSeats(this.make, {this.idle = const Duration(minutes: 30)});

  int get taken => _open.length;

  /// A seat for a client at [place], or null when none is free. [send] writes
  /// to it; [hangUp] closes its line, after what was written last (a reason,
  /// an exit status) went out. Feed what it sends to the connection, and say
  /// [DoorConnection.lost] when it is gone.
  DoorConnection? take(String place, String peer,
      {required void Function(Uint8List bytes) send,
      required void Function() hangUp,
      int most = maxPerPlace}) {
    if (_open.length >= maxConnections || (_perPlace[place] ?? 0) >= most) {
      return null;
    }
    _perPlace[place] = (_perPlace[place] ?? 0) + 1;
    var gone = false;
    Timer? deadline;
    late final DoorConnection c;
    void end() {
      if (gone) return;
      gone = true;
      deadline?.cancel();
      _open.remove(c);
      final n = (_perPlace[place] ?? 1) - 1;
      if (n <= 0) {
        _perPlace.remove(place);
      } else {
        _perPlace[place] = n;
      }
      hangUp();
    }

    c = make((b) {
      if (!gone) send(b);
    }, end, peer);
    _open.add(c);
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
    return c;
  }

  void close() {
    for (final c in _open.toList()) {
      c.lost();
    }
  }
}

/// One terminal, whatever carried it.
abstract interface class TextSession {
  /// The kind of terminal on the other end (`xterm`); empty: a program.
  String get term;
  int get cols;
  int get rows;
  Stream<Uint8List> get input;
  Stream<void> get resized;
  void writeText(String s);
  void close([int exitStatus = 0]);
}
