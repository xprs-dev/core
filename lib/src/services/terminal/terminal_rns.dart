/*
 * The terminal door over Reticulum (app/docs/plan-ssh.md, F): the same SSH
 * connection as on the port, its bytes on the channel of a link to this
 * station's `xprs/wapp` destination. Login, host key, limits and shell are
 * the door's; this carries bytes.
 *
 * A client opens the link, asks for [path], and on `true` both sides write
 * SSH to stream [stream] of the link's channel. Any other answer is why not.
 */
import 'package:reticulum/reticulum.dart' show RnsChannel, RnsLink;

import 'door_connection.dart';

class TerminalRns {
  static const String path = '/xprs/terminal';
  static const int stream = 0;

  /// Reticulum does not say where somebody is: all who come this way count as
  /// one place, for wrong passwords and new identities too. They get at most
  /// this many seats, so the port always has some left.
  static const String place = 'reticulum';
  static const int maxSessions = 24;

  static const String closed = 'closed', full = 'full';

  /// The seats of the open door; null while it is closed.
  final DoorSeats? Function() seats;

  /// The channel of a link to this station, and the end of that link.
  final RnsChannel? Function(RnsLink link) channelOf;
  final void Function(RnsLink link) closeLink;

  TerminalRns(
      {required this.seats, required this.channelOf, required this.closeLink});

  final Expando<bool> _running = Expando();

  Future<Object?> answer(Object? data, RnsLink link) async {
    // Asked again because our answer was lost: the session is there.
    if (_running[link] ?? false) return true;
    final s = seats();
    if (s == null) return closed;
    final ch = channelOf(link);
    if (ch == null) return closed;
    final c = s.take(place, place,
        most: maxSessions,
        shared: true,
        send: (b) => ch.write(stream, b),
        hangUp: () => ch
            .settled(const Duration(seconds: 5))
            .whenComplete(() => closeLink(link)));
    if (c == null) return full;
    _running[link] = true;
    ch
      ..onData = (id, bytes, end) {
        if (id != stream) return;
        if (bytes.isNotEmpty) c.feed(bytes);
        if (end) c.lost();
      }
      ..onClosed = c.lost;
    c.start();
    return true;
  }
}
