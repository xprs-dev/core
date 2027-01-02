/*
 * radio_plan -- where a radio listens when its frequencies are too far apart to be
 * heard at once.
 *
 * Changing all the time loses messages everywhere, also for frequencies nobody
 * uses. So it stays where people speak and only looks at the others:
 *
 *   - frequencies near each other are one group (radioTurns), heard together;
 *   - how busy a group is, is new messages by the minute OF LISTENING. By the hour
 *     of the clock, the one listened to most would always win;
 *   - nine minutes on a busy group without interruption, then one minute on a quiet
 *     one, another one each time. Several busy ones share the nine minutes by how
 *     busy they are; below a tenth of the busiest is quiet;
 *   - a look that finds somebody goes on until they are silent for a minute, five
 *     minutes at most;
 *   - with nothing heard anywhere: a minute on each in turn;
 *   - a satellite is not judged by its messages, which all come in one pass. It is
 *     stayed with while it passes or is due (PassWatch); until its cycle is known
 *     every second look is for one.
 *
 * That is [RadioShare.auto]. The owner may say otherwise (2 January 2027):
 *
 *   - [RadioShare.order]: the first of their list where somebody was heard in the last
 *     five minutes, or where a satellite passes, wins. Those above it are looked at
 *     for a minute after every nine; with nobody anywhere, a minute on each;
 *   - [RadioShare.one]: one frequency, and nothing moves it from there.
 *
 * Pure: the time is told with every call, and it is called with the level of the
 * channel, every two seconds. It has no timer.
 */
import 'dart:math' as math;

/// How much is said on one frequency, as far as this radio listened. What is older
/// counts less.
class RadioActivity {
  double messages = 0, minutes = 0;
  int _at = 0;

  /// When it was listened to last.
  int lastMs = 0;
  static const int halfLife = 6 * 3600000;

  void _age(int now) {
    if (_at != 0 && now > _at) {
      final f = math.pow(0.5, (now - _at) / halfLife);
      messages *= f;
      minutes *= f;
    }
    _at = now;
  }

  void listened(int now, int ms) {
    _age(now);
    minutes += ms / 60000;
    lastMs = now;
  }

  void heard(int now) {
    _age(now);
    messages += 1;
  }

  /// It has ended there: [min] minutes brought nothing.
  void forget(double min) {
    messages = 1;
    minutes = min;
  }

  /// Messages an hour, or null while too little was listened to say.
  int? get hourly => minutes < 1 ? null : (messages / minutes * 60).round();

  List<num> get kept => [
        double.parse(messages.toStringAsFixed(3)),
        double.parse(minutes.toStringAsFixed(2)),
        _at,
        lastMs,
      ];
  void restore(Object? v) {
    if (v is! List || v.length != 4 || !v.every((x) => x is num && x.isFinite && x >= 0)) return;
    messages = (v[0] as num).toDouble();
    minutes = (v[1] as num).toDouble();
    _at = (v[2] as num).toInt();
    lastMs = (v[3] as num).toInt();
  }
}

/// Who decides where a radio listens: what is said, the order of its owner, or its
/// owner alone.
enum RadioShare { auto, order, one }

class _Block {
  _Block(this.group, this.ms, {this.look = false});
  final int group, ms;

  /// A look at a quiet one, which goes on while somebody speaks.
  final bool look;

  /// Since when the radio is there, 0 while it is on its way.
  int since = 0, heardMs = 0, heard = 0;
}

class RadioPlan {
  RadioPlan(this.groups, this.of,
      {bool Function(int hz)? sky, bool Function(int hz)? known,
      this.share = RadioShare.auto, this.order = const [], this.only = 0})
      : _lastHeard = List.filled(groups.length, 0),
        _sky = sky ?? ((_) => false),
        _known = known ?? ((_) => false),
        _spent = List.filled(groups.length, 0),
        _credit = List.filled(groups.length, 0);

  static const int minute = 60000, stay = 9 * minute, look = minute, lookMost = 5 * minute;

  /// One message in two hours: less is nobody.
  static const double nobody = 1 / 120;

  /// Heard this lately: somebody is there.
  static const int alive = 5 * minute;

  RadioShare share;

  /// The frequencies as their owner put them, and the one of [RadioShare.one].
  List<int> order;
  int only;

  /// Why it listens where it does: `pass`, `answer`, `new`, `search`, `look`, `busy`, `order`
  /// or `only`.
  String why = 'search';
  final List<int> _lastHeard;

  /// Its owner decided anew.
  void rule(RadioShare share, List<int> order, int only) {
    this
      ..share = share
      ..order = order
      ..only = only;
    _block = null;
  }

  final List<List<int>> groups;
  final RadioActivity Function(int hz) of;
  final bool Function(int hz) _sky, _known;
  final List<double> _spent, _credit;
  _Block? _block;
  bool _lookDue = false, _skyLast = false;
  int _tickMs = 0, _waitHz = 0, _waitMs = 0;

  /// The group the radio listens to now, as it said itself.
  int at = 0;

  /// How often it was decided anew.
  int decided = 0;

  bool get turns => groups.length > 1;
  int _group(int hz) => groups.indexWhere((g) => g.contains(hz));

  /// New messages by the minute of listening. A little listening proves little.
  double _rate(int g) {
    final ground = groups[g].where((h) => !_sky(h));
    if (ground.isEmpty) return 0;
    return ground.fold<double>(0, (n, h) => n + of(h).messages) /
        (ground.map((h) => of(h).minutes).reduce(math.max) + 3);
  }

  double get _best => [for (final (g, _) in groups.indexed) _rate(g)].reduce(math.max);

  /// Nobody was heard anywhere.
  bool get searching => _best < nobody;
  bool _busy(int g) => !searching && _rate(g) >= _best / 10;
  bool busy(int hz) => _busy(_group(hz));

  /// The part of the time it listened to [hz] lately, in percent; null while it has
  /// not run for a round.
  int? part(int hz) {
    final all = _spent.fold<double>(0, (n, x) => n + x);
    return all < stay + look ? null : (_spent[_group(hz)] / all * 100).round();
  }

  /// A new message was heard on [hz].
  void heard(int now, int hz) {
    of(hz).heard(now);
    final g = _group(hz);
    if (g >= 0) _lastHeard[g] = now;
    final b = _block;
    if (b == null || !groups[b.group].contains(hz)) return;
    b
      ..heard += 1
      ..heardMs = now;
  }

  /// Somebody is there, and it is no message: it is not counted for how much is said.
  void present(int now, int hz) {
    final g = _group(hz);
    if (g >= 0) _lastHeard[g] = now;
    if (_block case final b? when b.group == g) {
      b
        ..heard += 1
        ..heardMs = now;
    }
  }

  /// Something went out on [hz]: the answer comes there. Or its owner [chose] it just
  /// now, and wants to see that something comes.
  void wait(int now, int hz, {bool chose = false}) {
    _waitHz = hz;
    _waitMs = now + minute;
    _waitWhy = chose ? 'new' : 'answer';
  }

  String _waitWhy = 'answer';

  /// It is [now], and the radio listens on [hz]. A satellite passes on [pass], or is
  /// due there, and is to be heard first. [flying]: all those where one is. Returns
  /// where to go, or null to stay.
  int? tick(int now, int hz, {int? pass, List<int> flying = const []}) {
    final g = _group(hz);
    if (g < 0) return null;
    final ms = now - _tickMs;
    // Longer than that it did not listen, or the clock was set.
    if (_tickMs != 0 && ms > 0 && ms < 10000) {
      for (final h in groups[g]) {
        of(h).listened(now, ms);
      }
      final f = math.pow(0.5, ms / (2 * 60 * minute));
      for (final (k, x) in _spent.indexed) {
        _spent[k] = x * f;
      }
      _spent[g] += ms;
    }
    _tickMs = now;
    at = g;
    if (!turns) return null;
    if (share == RadioShare.one) {
      why = 'only';
      final to = _group(only);
      return to < 0 || to == g ? null : groups[to].first;
    }
    final first = share == RadioShare.auto && pass != null ? _group(pass) : -1;
    final must = first >= 0
        ? first
        : now < _waitMs && _waitMs - now <= minute
            ? _group(_waitHz)
            : -1;
    if (must >= 0) {
      _block = null;
      why = first >= 0 ? 'pass' : _waitWhy;
      return must == g ? null : groups[must].first;
    }
    var b = _block;
    if (b != null && b.group == g && (b.since == 0 || b.since > now)) b.since = now;
    if (share == RadioShare.order) return _ordered(now, g, flying);
    if (b == null || _over(b, now)) {
      b = _block = _next();
      decided += 1;
      if (b.group == g) b.since = now;
    }
    why = searching ? 'search' : b.look ? 'look' : 'busy';
    return b.group == g ? null : groups[b.group].first;
  }

  /// The groups as their owner put them.
  List<int> _ranked() {
    int rank(int g) => [
          for (final h in groups[g])
            if (order.contains(h)) order.indexOf(h),
        ].fold(order.length, math.min);
    return [for (final (g, _) in groups.indexed) g]..sort((a, b) => rank(a) - rank(b));
  }

  int? _ordered(int now, int g, List<int> flying) {
    final all = _ranked();
    bool flies(int k) => flying.any(groups[k].contains);
    bool here(int k) => flies(k) || _lastHeard[k] != 0 && (now - _lastHeard[k]).abs() < alive;
    final best = all.where(here).firstOrNull;
    int last(int k) => of(groups[k].first).lastMs;
    // The longest unheard; of those never heard, the first of the list.
    int longest(Iterable<int> l) => l.reduce((a, b) => last(b) < last(a) ? b : a);
    var b = _block;
    final above = best == null ? all : all.sublist(0, all.indexOf(best));
    final looking = b != null && b.look && above.contains(b.group) && (b.since == 0 || now - b.since < look);
    if (!looking) {
      if (best == null) {
        b = _Block(longest(all), look, look: true);
      } else if (b == null || b.look || b.group != best) {
        b = _Block(best, stay);
      } else if (b.since != 0 && now - b.since >= stay) {
        b = above.isEmpty ? _Block(best, stay) : _Block(longest(above), look, look: true);
      }
      if (!identical(b, _block)) decided += 1;
      _block = b;
      if (b.group == g && b.since == 0) b.since = now;
    }
    why = b.look ? (best == null ? 'search' : 'look') : flies(b.group) ? 'pass' : 'order';
    return b.group == g ? null : groups[b.group].first;
  }

  bool _over(_Block b, int now) {
    if (b.since == 0 || now - b.since < b.ms) return false;
    if (b.look) {
      return b.heardMs == 0 || now - b.heardMs >= minute || now - b.since >= lookMost;
    }
    // Three or more were to be expected, and none came: it is over there.
    if (b.heard == 0 && _rate(b.group) * b.ms / minute >= 3) {
      for (final h in groups[b.group]) {
        of(h).forget(b.ms / minute);
      }
    }
    return true;
  }

  _Block _next() {
    final all = [for (final (g, _) in groups.indexed) g];
    int last(int g) => of(groups[g].first).lastMs;
    int longest(Iterable<int> l) => l.reduce((a, b) => last(b) < last(a) ? b : a);
    if (searching) return _Block(longest(all), look, look: true);
    final quiet = all.where((g) => !_busy(g));
    if (_lookDue && quiet.isNotEmpty) {
      _lookDue = false;
      final unknown = quiet.where((g) => groups[g].any((h) => _sky(h) && !_known(h)));
      final others = quiet.where((g) => !unknown.contains(g));
      _skyLast = unknown.isNotEmpty && (others.isEmpty || !_skyLast);
      return _Block(longest(_skyLast ? unknown : others), look, look: true);
    }
    _lookDue = true;
    // Each gains what it is worth, and whoever has the most pays for all: with
    // twice the messages, twice the blocks.
    final busy = all.where(_busy).toList();
    var sum = 0.0;
    for (final g in busy) {
      final r = _rate(g);
      _credit[g] += r;
      sum += r;
    }
    final g = busy.reduce((a, b) => _credit[b] > _credit[a] ? b : a);
    _credit[g] -= sum;
    return _Block(g, stay);
  }
}
