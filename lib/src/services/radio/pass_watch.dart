/*
 * pass_watch -- what one frequency tells about a satellite, by listening alone.
 *
 * A station on the ground is always heard on the same frequency. One that flies
 * past is heard too high while it comes, right when it is nearest, and too low
 * while it leaves. So packets whose frequency falls are a pass: when it was heard
 * first and last is how long one lasts here, and the time from one pass to the
 * next is its cycle. From that the next one is expected, a little early and a
 * little late, and every pass that is heard makes it more exact.
 *
 * No orbit, no place and no internet. Pure.
 */
import 'dart:math' as math;

class HeardPass {
  const HeardPass(this.start, this.end, this.high, this.low, this.best, this.packets);

  /// First and last heard, in milliseconds since 1970.
  final int start, end;

  /// How far off it was heard first and last, in hertz, and how strong at best.
  final int high, low, best, packets;

  /// When it was nearest, as well as can be said.
  int get middle => (start + end) ~/ 2;

  List<int> get kept => [start, end, high, low, best, packets];
  static HeardPass? read(Object? v) => v is List && v.length == 6 && v.every((x) => x is num)
      ? HeardPass((v[0] as num).toInt(), (v[1] as num).toInt(), (v[2] as num).toInt(), (v[3] as num).toInt(),
          (v[4] as num).toInt(), (v[5] as num).toInt())
      : null;
}

class PassWatch {
  PassWatch(this.hz);
  final int hz;
  final List<HeardPass> passes = [];
  final List<({int ms, double off, double level})> _now = [];
  static const int most = 30, minute = 60000;

  /// Nothing for this long: it has set.
  static const int silent = 5 * minute;

  /// A packet was heard [off] hertz beside [hz].
  void note(int ms, double off, double level) {
    if (_now.isNotEmpty && ms - _now.last.ms > silent) close(ms);
    _now.add((ms: ms, off: off, level: level));
    if (_now.length > 400) _now.removeAt(0);
  }

  /// Does the frequency of what is heard now fall, as of something that flies past?
  bool get passing => _falls(_now);

  /// How far off the last packet was, and whether that is falling.
  double? get shift => _now.lastOrNull?.off;

  /// The line through the packets goes down, by more than a receiver that warms
  /// up drifts, and they lie on it.
  bool _falls(List<({int ms, double off, double level})> l) {
    if (l.length < 3 || l.last.ms - l.first.ms < 40000) return false;
    final n = l.length, t0 = l.first.ms;
    var st = 0.0, so = 0.0, stt = 0.0, sto = 0.0, soo = 0.0;
    for (final p in l) {
      final t = (p.ms - t0) / 1000;
      st += t;
      so += p.off;
      stt += t * t;
      sto += t * p.off;
      soo += p.off * p.off;
    }
    final a = n * stt - st * st, b = n * sto - st * so, c = n * soo - so * so;
    if (a <= 0 || c <= 0) return false;
    final fall = -b / a * (l.last.ms - t0) / 1000;
    return b / math.sqrt(a * c) < -0.8 && fall > math.max(600, hz * 0.000004);
  }

  /// It is [ms]: a pass that has ended is kept. True when there is a new one.
  bool close(int ms) {
    if (_now.isEmpty || ms - _now.last.ms <= silent) return false;
    final l = [..._now], was = _falls(l);
    _now.clear();
    if (!was) return false;
    passes.add(HeardPass(l.first.ms, l.last.ms, l.first.off.round(), l.last.off.round(),
        l.map((p) => p.level).reduce(math.max).round(), l.length));
    if (passes.length > most) passes.removeAt(0);
    return true;
  }

  /// How long one lasts here on average, in milliseconds.
  int get lasts => passes.isEmpty ? 0 : passes.fold<int>(0, (n, p) => n + p.end - p.start) ~/ passes.length;

  /// From one pass to the next, in milliseconds, or 0 while only one is known. A
  /// longer time between two is several rounds nobody heard, where a round is
  /// known.
  int get cycle {
    final gaps = [for (var k = 1; k < passes.length; k++) passes[k].middle - passes[k - 1].middle]
      ..removeWhere((g) => g < 60 * minute);
    if (gaps.isEmpty) return 0;
    final one = gaps.reduce(math.min);
    if (one > 13 * 60 * minute) return 0;
    var sum = 0, rounds = 0;
    for (final g in gaps) {
      final n = (g / one).round();
      // After too many rounds nobody can say how many there were.
      if (n > 3) continue;
      sum += g;
      rounds += n;
    }
    return sum ~/ rounds;
  }

  /// The next time it is expected after [ms], from and to; null when it is not
  /// known. Rounds that brought nothing are counted on: it passes elsewhere, or
  /// nobody spoke. The longer ago it was heard, the wider.
  (int, int)? next(int ms) {
    final c = cycle;
    if (c == 0) return null;
    final last = passes.last, half = lasts ~/ 2;
    for (var n = 1; n <= 40; n++) {
      final wide = math.min((3 + n) * minute, 12 * minute), at = last.middle + n * c;
      if (at + half + wide > ms) return (at - half - wide, at + half + wide);
    }
    return null;
  }
}
