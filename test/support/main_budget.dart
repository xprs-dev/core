// How long the isolate a test runs on was held: a timer asked for every
// millisecond, and the longest gap between two of its turns is the longest
// time nothing else could run there (on a phone: nothing could draw or take
// a touch). performance.md 8.42, "longest stretch, not share", as a test.
//
//   final budget = MainBudget.start();
//   ... the work under test ...
//   final r = await budget.stop();
//   expect(r.longestMs, lessThan(20), reason: r.toString());
import 'dart:async';

class MainBudgetResult {
  MainBudgetResult(this.longestMs, this.heldMs, this.wallMs, this.stretches);

  /// The longest gap between two turns of the probe, less its own period.
  final int longestMs;

  /// The time the probe was late in all, over [wallMs].
  final int heldMs, wallMs;

  /// Gaps of 10 ms or more, in order.
  final List<int> stretches;

  @override
  String toString() => 'longest $longestMs ms, held $heldMs of $wallMs ms, '
      'stretches of 10 ms or more: $stretches';
}

class MainBudget {
  MainBudget._();

  final Stopwatch _wall = Stopwatch();
  late Timer _probe;
  int _last = 0, _longest = 0, _held = 0;
  final List<int> _stretches = [];

  static MainBudget start() {
    final b = MainBudget._();
    b._wall.start();
    b._probe = Timer.periodic(const Duration(milliseconds: 1), (_) => b._turn());
    return b;
  }

  void _turn() {
    final now = _wall.elapsedMilliseconds;
    final late = now - _last - 1;
    _last = now;
    if (late <= 0) return;
    _held += late;
    if (late > _longest) _longest = late;
    if (late >= 10) _stretches.add(late);
  }

  /// Stops the probe after one more turn (so a hold at the very end counts).
  Future<MainBudgetResult> stop() async {
    await Future<void>.delayed(const Duration(milliseconds: 2));
    _probe.cancel();
    _turn();
    return MainBudgetResult(_longest, _held, _wall.elapsedMilliseconds,
        List.unmodifiable(_stretches));
  }
}
