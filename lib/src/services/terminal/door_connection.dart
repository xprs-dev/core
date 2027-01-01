/*
 * What a terminal door hands around: one client connection (SSH)
 * as the listener sees it, and one text session as the shell sees it.
 * And the rules every way in shares (app/docs/plan-ssh.md, G): how many at
 * once, a deadline for each step of coming in, who is sent away to make room,
 * and how long a place that misbehaves is not let in.
 */
import 'dart:async';
import 'dart:typed_data';

import '../log_service.dart';

/// How far a connection has come.
enum DoorStage {
  /// Nothing proved, not even that it speaks the protocol.
  handshake,

  /// The station showed its key; the person looks at it, and then says who
  /// they are.
  login,

  /// Let in with nothing to prove, and reading the welcome: no identity yet.
  newcomer,

  /// Somebody: logged in, or holding an identity that was just made.
  inside,
}

/// What a place is held back for, and for how many seconds each time.
enum DoorOffence {
  silent(10, 'connected and said nothing'),
  slow(5, 'did not log in'),
  wrong(2, 'wrong logins'),
  tries(15, 'too many wrong logins on one connection'),
  fault(15, 'broke the protocol'),
  program(10, 'sent a command without an account'),
  flood(5, 'too many connections');

  final int seconds;
  final String why;
  const DoorOffence(this.seconds, this.why);
}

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

  /// How far it has come: each step before [DoorStage.inside] has a deadline.
  DoorStage get stage;

  /// The station owes it an answer (a password is being checked): no deadline
  /// ends it meanwhile, and it is not sent away to make room.
  bool get answering;
}

/// [peer] is one household or machine for counting: an IPv4 address, the /64
/// of an IPv6 one, or `reticulum` for everybody who comes that way. [blame]
/// tells the door what the connection did wrong. [held] is how long its place
/// is still held back: then only a private key may log in on it. Zero: not.
typedef DoorMake = DoorConnection Function(
    void Function(Uint8List bytes) send,
    void Function() hangUp,
    String peer,
    void Function(DoorOffence what) blame,
    Duration held);

/// How long a place that misbehaved is held back. Each offence adds its
/// seconds; from [refuseFrom] on, that place is refused until the time has run
/// out, but for the narrow way a private key has ([DoorSeats.keyGap]). A place
/// that is refused again within [remember] pays double each time, up to [most].
/// Pure: the clock is given.
class DoorPenalties {
  static const Duration refuseFrom = Duration(seconds: 15);
  static const Duration most = Duration(minutes: 10);
  static const Duration remember = Duration(hours: 1);

  /// Places kept at most; the one that misbehaved longest ago goes first.
  static const int maxPlaces = 20000;

  final Map<String, _Debt> _debts = {};

  int get places => _debts.length;

  /// How long [peer] is still refused; zero: it may come in.
  Duration refusedFor(String peer, int nowMs) {
    final d = _debts[peer];
    if (d == null) return Duration.zero;
    final left = d.untilMs - nowMs;
    if (left > 0) {
      return d.refused ? Duration(milliseconds: left) : Duration.zero;
    }
    d.refused = false;
    if (-left > remember.inMilliseconds) _debts.remove(peer);
    return Duration.zero;
  }

  /// [peer] did [what]. The time it is refused for when this began a
  /// refusal, else null.
  Duration? note(String peer, DoorOffence what, int nowMs) {
    var d = _debts.remove(peer);
    if (d != null && nowMs - d.untilMs > remember.inMilliseconds) d = null;
    d ??= _Debt();
    if (_debts.length >= maxPlaces) _debts.remove(_debts.keys.first);
    _debts[peer] = d; // last in the order: the newest offence
    if (d.untilMs <= nowMs) d.refused = false;
    // Double for each time it was held back before; what it does while it is
    // held back now (connections that were still open) counts at the same rate.
    final before = d.refused ? d.strikes - 1 : d.strikes;
    final add = what.seconds * 1000 * (1 << (before > 6 ? 6 : before));
    final until = (d.untilMs > nowMs ? d.untilMs : nowMs) + add;
    final cap = nowMs + most.inMilliseconds;
    d.untilMs = until > cap ? cap : until;
    if (d.refused || d.untilMs - nowMs < refuseFrom.inMilliseconds) return null;
    d.refused = true;
    d.strikes++;
    return Duration(milliseconds: d.untilMs - nowMs);
  }
}

class _Debt {
  int untilMs = 0;
  int strikes = 0;
  bool refused = false;
}

class _Seat {
  final String place, peer;
  final bool shared;

  /// Let in by the narrow way, while its place is held back.
  final bool held;
  final int bornMs;
  late final DoorConnection c;
  Timer? deadline;
  _Seat(this.place, this.peer, this.shared, this.held, this.bornMs);

  /// Came the narrow way and has not shown a key yet.
  bool get trying => held && c.stage != DoorStage.inside;
}

/// So many at once, then so many a second.
class _Bucket {
  final int burst, perSecond;
  double _left;
  int _atMs = 0;
  _Bucket(this.burst, this.perSecond) : _left = burst.toDouble();

  bool take(int now) {
    final n = _left + (now - _atMs) * perSecond / 1000.0;
    _atMs = now;
    _left = n > burst ? burst.toDouble() : n;
    if (_left < 1) return false;
    _left -= 1;
    return true;
  }
}

/// The rules every way in shares: how many at once, a deadline for each step
/// of coming in, and an end for whoever left the keyboard. A way in (a TCP
/// port, a Reticulum link) asks for a seat and carries the bytes.
class DoorSeats {
  /// The key exchange must be done within this: a program that connects and
  /// says nothing holds a seat no longer.
  static const Duration handshakeDeadline = Duration(seconds: 30);

  /// The login must be done within this. Long enough to fetch a password from
  /// another program on a phone.
  static const Duration loginDeadline = Duration(minutes: 3);

  /// Somebody new, at the welcome, has this long to ask for an identity.
  static const Duration newcomerDeadline = Duration(minutes: 10);

  /// At most this many connections at once, and per place.
  static const int maxConnections = 64;
  static const int maxPerPlace = 8;

  /// Of those, at most this many that are not [DoorStage.inside] yet, in all
  /// and per place: whoever is inside always keeps seats for themselves. One
  /// more makes the oldest of them leave.
  static const int maxWaiting = 32;
  static const int maxWaitingPerPlace = 4;

  /// New connections from one place in a minute.
  static const int perPlaceAMinute = 30;

  /// New connections from everywhere: this many at once, then this many a
  /// second. Each costs a key exchange of about 4 ms on the thread everything
  /// else of the station runs on: ten a second are 4% of it, and without a
  /// limit 230 a second are all of it.
  static const int burst = 40;
  static const int perSecond = 10;

  /// The narrow way into a place that is held back: nobody is shut out of
  /// their own account because somebody beside them misbehaves, and only a
  /// private key proves that before anything slow is done. One connection of
  /// that place at a time, one in this time, and it has to be quick.
  static const Duration keyGap = Duration(seconds: 2);
  static const Duration keyHandshake = Duration(seconds: 10);
  static const Duration keyLogin = Duration(seconds: 90);

  /// The same from all places that are held back together, apart from [burst]
  /// and [perSecond]: they take nothing from the others.
  static const int keyBurst = 10, keyPerSecond = 2;

  static const String busy = 'The station is busy. Please try again in a moment.';

  /// Nobody typed for this long: closed, and with it the key it opened.
  final Duration idle;
  final Duration handshake, login, newcomer, heldLogin;
  final DoorMake make;
  final int Function() nowMs;
  final DoorPenalties penalties = DoorPenalties();
  final List<_Seat> _open = [];
  final Map<String, int> _perPlace = {};
  final Map<String, List<int>> _came = {};
  final Map<String, int> _keyTried = {};
  final _Bucket _all = _Bucket(burst, perSecond);
  final _Bucket _keys = _Bucket(keyBurst, keyPerSecond);

  /// What was refused or sent away, by reason, since the door opened.
  final Map<String, int> counts = {};
  final Map<String, int> _toSay = {};
  int _saidAtMs = 0, _bansSaid = 0, _bansFromMs = 0;

  DoorSeats(this.make,
      {this.idle = const Duration(minutes: 30),
      this.handshake = handshakeDeadline,
      this.login = loginDeadline,
      this.newcomer = newcomerDeadline,
      this.heldLogin = keyLogin,
      int Function()? nowMs})
      : nowMs = nowMs ?? _clock;

  static int _clock() => DateTime.now().millisecondsSinceEpoch;

  int get taken => _open.length;

  /// How many are not inside yet.
  int get waiting => _open.where((s) => s.c.stage != DoorStage.inside).length;

  /// A seat for a client at [place], or null when none is free. [send] writes
  /// to it; [hangUp] closes its line, after what was written last (a reason,
  /// an exit status) went out. Feed what it sends to the connection, and say
  /// [DoorConnection.lost] when it is gone. [shared] is a place many people
  /// come from as one (Reticulum, this machine itself): it is held back for
  /// nothing one of them does.
  DoorConnection? take(String place, String peer,
      {required void Function(Uint8List bytes) send,
      required void Function() hangUp,
      int most = maxPerPlace,
      bool shared = false}) {
    final now = nowMs();
    final left = shared ? Duration.zero : penalties.refusedFor(peer, now);
    final held = left > Duration.zero;
    if (held) {
      if (!_mayTryKey(peer, now)) return _refused('held back', now);
    } else {
      if (!shared && !_mayCome(peer, now)) {
        _blame(peer, DoorOffence.flood, now);
        return _refused('too many from one place', now);
      }
      if (!_all.take(now)) return _refused('too many at once', now);
    }
    if ((_perPlace[place] ?? 0) >= most) {
      return _refused('place full', now);
    }
    // The newest gets in, the oldest that is still on its way leaves: a
    // program that holds seats and says nothing keeps nobody out.
    final here = _open.where(
        (s) => s.place == place && s.c.stage != DoorStage.inside).toList();
    final mostWaiting = most < 2 * maxWaitingPerPlace ? most : most ~/ 2;
    if (here.length >= (shared ? mostWaiting : maxWaitingPerPlace) &&
        !_makeRoom(here)) {
      return _refused('place full', now);
    }
    // Nobody of another place leaves for one that is held back.
    if ((_open.length >= maxConnections || waiting >= maxWaiting) &&
        (held || !_makeRoom(_open))) {
      return _refused('door full', now);
    }
    if (_open.length >= maxConnections) return _refused('door full', now);

    _perPlace[place] = (_perPlace[place] ?? 0) + 1;
    final seat = _Seat(place, peer, shared, held, now);
    var gone = false;
    void end() {
      if (gone) return;
      gone = true;
      seat.deadline?.cancel();
      _open.remove(seat);
      final n = (_perPlace[place] ?? 1) - 1;
      if (n <= 0) {
        _perPlace.remove(place);
      } else {
        _perPlace[place] = n;
      }
      hangUp();
    }

    final c = seat.c = make((b) {
      if (!gone) send(b);
    }, end, peer, (what) {
      // The narrow way adds nothing: the time of the place runs out as it
      // would have, whoever goes on trying there.
      if (!shared && !seat.trying) _blame(peer, what, nowMs());
    }, left);
    _open.add(seat);

    // One-shot, and only while something is due: each step of coming in, then
    // what is left of the idle time.
    void idleDue() {
      final quiet = nowMs() - c.lastTypedMs;
      final left = idle.inMilliseconds - quiet;
      if (left <= 0) {
        c.sendAway('Connection closed after ${idle.inMinutes} minutes without typing.');
      } else {
        seat.deadline = Timer(Duration(milliseconds: left), idleDue);
      }
    }

    void due() {
      if (gone) return;
      if (c.answering) {
        // The wait is ours, not theirs.
        seat.deadline = Timer(const Duration(seconds: 15), due);
        return;
      }
      if (c.stage == DoorStage.inside) return idleDue();
      final (Duration limit, DoorOffence? what, String why) = switch (c.stage) {
        DoorStage.handshake => (held ? keyHandshake : handshake, DoorOffence.silent, 'No login was started.'),
        DoorStage.login => (held ? heldLogin : login, DoorOffence.slow, 'Login took too long.'),
        _ => (newcomer, null, 'Connection closed after ${newcomer.inMinutes} minutes at the welcome. Connect again when you are ready.'),
      };
      final left = limit.inMilliseconds - (nowMs() - seat.bornMs);
      if (left > 0) {
        seat.deadline = Timer(Duration(milliseconds: left), due);
        return;
      }
      if (what != null && !shared && !held) _blame(peer, what, nowMs());
      _count('took too long', nowMs());
      c.sendAway(why);
    }

    seat.deadline = Timer(held ? keyHandshake : handshake, due);
    _say(now);
    return c;
  }

  /// Sends away the oldest of [among] that is still on its way in: one that
  /// has not exchanged keys first, then one that has not logged in, then one
  /// at the welcome. False when there is none.
  bool _makeRoom(List<_Seat> among) {
    for (final stage in const [
      DoorStage.handshake,
      DoorStage.login,
      DoorStage.newcomer
    ]) {
      for (final s in among) {
        if (s.c.stage != stage || s.c.answering) continue;
        _count('made room', nowMs());
        s.c.sendAway(busy);
        return true;
      }
    }
    return false;
  }

  bool _mayCome(String peer, int now) {
    final l = _came[peer] ??= [];
    l.removeWhere((t) => now - t > 60000);
    if (l.length >= perPlaceAMinute) return false;
    l.add(now);
    if (_came.length > 4096) {
      _came.removeWhere((_, t) => t.isEmpty || now - t.last > 60000);
      // More places in a minute than anybody has: the count starts again.
      if (_came.length > 20000) _came.clear();
    }
    return true;
  }

  /// May one more connection of a place that is held back try a private key?
  bool _mayTryKey(String peer, int now) {
    if (_open.any((s) => s.peer == peer && s.trying)) return false;
    final last = _keyTried[peer];
    if (last != null && now - last < keyGap.inMilliseconds) return false;
    if (!_keys.take(now)) return false;
    _keyTried[peer] = now;
    if (_keyTried.length > 1024) {
      _keyTried.removeWhere((_, t) => now - t >= keyGap.inMilliseconds);
    }
    return true;
  }

  void _blame(String peer, DoorOffence what, int now) {
    final held = penalties.note(peer, what, now);
    if (held == null) return;
    counts['held back places'] = (counts['held back places'] ?? 0) + 1;
    // Said for each place, but a flood of them does not fill the log.
    if (now - _bansFromMs > 600000) {
      _bansFromMs = now;
      _bansSaid = 0;
    }
    if (++_bansSaid > 30) return;
    final s = held.inSeconds;
    LogService.instance.add('terminal: $peer is held back for '
        '${s >= 120 ? '${(s + 59) ~/ 60} min' : '$s s'}: ${what.why}'
        '${_bansSaid == 30 ? ' (more places are not said for ten minutes)' : ''}');
  }

  DoorConnection? _refused(String why, int now) {
    _count(why, now);
    return null;
  }

  void _count(String why, int now) {
    counts[why] = (counts[why] ?? 0) + 1;
    _toSay[why] = (_toSay[why] ?? 0) + 1;
    _say(now);
  }

  /// One line a minute at most, and only when something was refused.
  void _say(int now) {
    if (_toSay.isEmpty || now - _saidAtMs < 60000) return;
    _saidAtMs = now;
    final n = _toSay.values.fold(0, (a, b) => a + b);
    LogService.instance.add('terminal: $n connections refused or sent away ('
        '${_toSay.entries.map((e) => '${e.key} ${e.value}').join(', ')}); '
        '${_open.length} seats taken, $waiting of them not logged in');
    _toSay.clear();
  }

  void close() {
    for (final s in _open.toList()) {
      s.c.lost();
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
