// Where a radio listens when it cannot be everywhere: days of listening, told in
// steps of two seconds, as the levels of a radio come.
import 'package:test/test.dart';
import 'package:xprs_core/src/services/radio/radio_plan.dart';

const _min = 60000, _a = 144800000, _b = 432500000, _c = 439987500, _s = 437825000;

/// Listens for real: a message is heard where the radio is, and nowhere else.
class _Ears {
  _Ears(List<List<int>> groups, {this.sky = const {}, this.known = const {}}) {
    plan = RadioPlan(groups, (hz) => of.putIfAbsent(hz, RadioActivity.new),
        sky: sky.contains, known: known.contains);
    hz = groups.first.first;
  }
  final Set<int> sky, known;
  final Map<int, RadioActivity> of = {};
  late final RadioPlan plan;
  int now = 1000 * _min, hz = 0;

  /// Where it was, and how long each time, in seconds.
  final List<(int, int)> stays = [];
  final Map<int, int> heard = {};

  /// [every]: seconds from one message to the next, by frequency.
  void run(int minutes, Map<int, int> every, {int? pass, List<int> flying = const []}) {
    for (var k = 0; k < minutes * 30; k++) {
      now += 2000;
      if (stays.isEmpty || stays.last.$1 != hz) stays.add((hz, 0));
      stays.last = (hz, stays.last.$2 + 2);
      final here = plan.groups.firstWhere((g) => g.contains(hz));
      for (final e in every.entries) {
        if (here.contains(e.key) && (now ~/ 2000) % (e.value ~/ 2) == 0) {
          heard[e.key] = (heard[e.key] ?? 0) + 1;
          plan.heard(now, e.key);
        }
      }
      final to = plan.tick(now, hz, pass: pass, flying: flying);
      if (to != null) hz = to;
    }
  }

  int part(int f) {
    final all = stays.fold<int>(0, (n, s) => n + s.$2);
    return (stays.where((s) => s.$1 == f).fold<int>(0, (n, s) => n + s.$2) / all * 100).round();
  }

  void fresh() => stays.clear();
}

void main() {
  test('one group is never left', () {
    final e = _Ears([[_a, 145825000]])..run(60, {_a: 30});
    expect(e.stays, hasLength(1));
    expect(e.plan.turns, isFalse);
  });

  test('nine minutes where people speak, one minute on one of the others', () {
    final e = _Ears([[_a], [_b], [_c]])..run(60, {_a: 30});
    e
      ..fresh()
      ..run(600, {_a: 30});
    expect(e.part(_a), inInclusiveRange(89, 91));
    expect(e.part(_b), 5);
    expect(e.part(_c), 5);
    final whole = e.stays.sublist(1, e.stays.length - 1);
    for (final (f, s) in whole) {
      expect(s, f == _a ? inInclusiveRange(538, 544) : inInclusiveRange(58, 64));
    }
    // Two of every hundred seconds more or less: what is lost is the look, no more.
    expect(e.plan.part(_a), inInclusiveRange(88, 92));
    expect(e.of[_a]!.hourly, inInclusiveRange(115, 125));
    expect((e.plan.busy(_a), e.plan.busy(_b)), (true, false));
  });

  test('nobody anywhere: a minute on each, and no one is favoured', () {
    final e = _Ears([[_a], [_b], [_c]])..run(300, {});
    expect(e.plan.searching, isTrue);
    for (final f in [_a, _b, _c]) {
      expect(e.part(f), inInclusiveRange(32, 35));
    }
    expect(e.stays.sublist(1, 9).map((s) => s.$2), everyElement(inInclusiveRange(58, 64)));
  });

  test('two that are used share by how much is said; a quiet third is looked at', () {
    final e = _Ears([[_a], [_b], [_c]])..run(300, {_a: 20, _b: 40});
    e
      ..fresh()
      ..run(1200, {_a: 20, _b: 40});
    expect(e.part(_a), inInclusiveRange(54, 66));
    expect(e.part(_b), inInclusiveRange(25, 36));
    expect(e.part(_c), 10);
  });

  test('one that wakes up is found, stayed with, and becomes the busy one', () {
    final e = _Ears([[_a], [_b]])..run(600, {_a: 300});
    e
      ..fresh()
      ..run(60, {_a: 300, _b: 20});
    // Heard in a look: it goes on longer than its minute, and is a busy one then.
    expect(e.stays.where((s) => s.$1 == _b).first.$2, greaterThan(298 + 538));
    e
      ..fresh()
      ..run(120, {_a: 300, _b: 20});
    expect(e.part(_b), greaterThan(70));
  });

  test('a round that has ended is let go after one empty block', () {
    final e = _Ears([[_a], [_b]])
      ..run(300, {_a: 120})
      ..run(120, {_a: 120, _b: 10});
    expect(e.of[_b]!.messages, greaterThan(100));
    e
      ..run(60, {_a: 120})
      ..fresh()
      ..run(120, {_a: 120});
    expect(e.part(_a), greaterThan(70), reason: 'an evening round does not hold it for the night');
  });

  test('one message in twenty minutes is enough to stay', () {
    final e = _Ears([[_a], [_b]])..run(600, {_a: 1200});
    e
      ..fresh()
      ..run(600, {_a: 1200});
    expect(e.part(_a), greaterThan(80));
  });

  test('a satellite: stayed with while it passes, looked for until it is known, never counted as busy', () {
    final e = _Ears([[_a], [_b], [_c], [_s]], sky: {_s})..run(60, {_a: 30});
    e
      ..fresh()
      ..run(1200, {_a: 30});
    expect(e.part(_s), 5, reason: 'every second look');
    e.fresh();
    e.run(14, {_a: 30, _s: 10}, pass: _s);
    expect(e.stays.last.$1, _s);
    expect(e.stays.last.$2, greaterThan(13 * 60));
    e
      ..fresh()
      ..run(300, {_a: 30});
    expect(e.part(_a), greaterThan(85), reason: 'the messages of the pass do not keep it there');

    final k = _Ears([[_a], [_b], [_c], [_s]], sky: {_s}, known: {_s})..run(1200, {_a: 30});
    expect(k.part(_s), inInclusiveRange(3, 4), reason: 'known: a look like the others');
  });

  test('what was sent waits for its answer', () {
    final e = _Ears([[_a], [_b]])..run(65, {_a: 30});
    e.plan.wait(e.now, _b);
    e.fresh();
    e.run(3, {_a: 30});
    expect(e.stays.firstWhere((s) => s.$1 == _b).$2, inInclusiveRange(56, 64));
    expect(e.hz, _a);
  });

  test('it is kept over a restart, and nonsense is not taken', () {
    final e = _Ears([[_a], [_b]])..run(120, {_a: 30});
    final again = RadioActivity()..restore(e.of[_a]!.kept);
    expect(again.hourly, e.of[_a]!.hourly);
    for (final v in [null, 'x', [1, 2], [1, 2, 3, -1], [1, double.nan, 3, 4]]) {
      expect((RadioActivity()..restore(v)).hourly, isNull);
    }
  });

  test('a clock that is set does not hold it anywhere', () {
    final e = _Ears([[_a], [_b]])..run(60, {_a: 30});
    e
      ..now -= 600 * _min
      ..fresh()
      ..run(60, {_a: 30});
    expect(e.stays.length, greaterThan(8));
    e
      ..now += 90000 * _min
      ..fresh()
      ..run(60, {_a: 30});
    expect(e.stays.length, greaterThan(8));
  });

  test('the order of its owner: the first where somebody is', () {
    final e = _Ears([[_a], [_b], [_c]]);
    e.plan.rule(RadioShare.order, [_c, _a, _b], 0);
    e.run(60, {_a: 30, _b: 10});
    e
      ..fresh()
      ..run(300, {_a: 30, _b: 10});
    expect(e.part(_b), 0, reason: 'busier, and below');
    expect(e.part(_a), inInclusiveRange(88, 92));
    expect(e.part(_c), inInclusiveRange(8, 12), reason: 'above: looked at');
    expect(e.plan.why, anyOf('order', 'look'));

    e.run(20, {_a: 30, _b: 10, _c: 20});
    e
      ..fresh()
      ..run(60, {_a: 30, _b: 10, _c: 20});
    expect(e.part(_c), 100, reason: 'the first of all is never left');
    expect(e.plan.why, 'order');

    // Silent from now on: the next one that is used takes its place.
    e
      ..run(20, {_b: 10})
      ..fresh()
      ..run(100, {_b: 10});
    expect(e.part(_b), greaterThan(85));
  });

  test('in the order of its owner nobody anywhere is a minute on each', () {
    final e = _Ears([[_a], [_b], [_c]]);
    e.plan.rule(RadioShare.order, [_b, _c, _a], 0);
    e.run(300, {});
    for (final f in [_a, _b, _c]) {
      expect(e.part(f), inInclusiveRange(32, 35));
    }
    expect(e.plan.why, 'search');
  });

  test('a satellite passes: only above is it heard first', () {
    final e = _Ears([[_a], [_s]], sky: {_s}, known: {_s});
    e.plan.rule(RadioShare.order, [_a, _s], 0);
    e
      ..run(20, {_a: 30})
      ..fresh()
      ..run(12, {_a: 30}, flying: [_s]);
    expect(e.part(_s), 0);
    e.plan.rule(RadioShare.order, [_s, _a], 0);
    e
      ..fresh()
      ..run(12, {_a: 30}, flying: [_s]);
    expect(e.part(_s), greaterThan(97));
    expect(e.plan.why, 'pass');
    e
      ..run(5, {_a: 30})
      ..fresh()
      ..run(30, {_a: 30});
    expect(e.part(_a), greaterThan(85));
  });

  test('only this one: nothing moves it', () {
    final e = _Ears([[_a], [_b], [_s]], sky: {_s});
    e.plan.rule(RadioShare.one, [_a, _b, _s], _b);
    e.run(1, {});
    e.plan.wait(e.now, _a);
    e
      ..fresh()
      ..run(300, {_a: 10}, pass: _s, flying: [_s]);
    expect(e.part(_b), 100);
    expect(e.plan.why, 'only');
    e.plan.rule(RadioShare.auto, [_a, _b, _s], 0);
    e
      ..run(60, {_a: 10})
      ..fresh()
      ..run(60, {_a: 10});
    expect(e.part(_a), greaterThan(80));
  });
}
