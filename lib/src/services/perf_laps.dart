/*
 * Steps of one callback, timed, said only when the whole was felt.
 *
 * The stall watch names the callback that held the main isolate ("timer
 * from MeshTransferScheduler.start") but not what ran inside it, and a
 * guess from there has cost fixes before (performance.md 8.29). A callback
 * that can be slow marks its steps; when the whole took [feltMs] or more,
 * one line says which steps took [stepMs] or more:
 *
 *   perf: Mesh/sched tick 412ms: pendingCount=30ms ownPendingTo=341ms
 *
 * Time after the last mark is said as `after <mark>`, so an early return
 * is still placed. Costs two stopwatch reads per mark.
 */
import 'log_service.dart';

class PerfLaps {
  PerfLaps(this.what, {this.feltMs = 100, this.stepMs = 20}) {
    _sw.start();
  }

  final String what;
  final int feltMs, stepMs;
  final Stopwatch _sw = Stopwatch();
  final List<String> _slow = [];
  int _mark = 0;
  String _last = 'start';

  /// The time since the previous mark was spent on [step].
  void lap(String step) {
    final now = _sw.elapsedMilliseconds;
    if (now - _mark >= stepMs) _slow.add('$step=${now - _mark}ms');
    _mark = now;
    _last = step;
  }

  /// Says the line when the whole was [feltMs] or more. Returns the total.
  int done() {
    final total = _sw.elapsedMilliseconds;
    if (total - _mark >= stepMs) _slow.add('after $_last=${total - _mark}ms');
    if (total >= feltMs) {
      LogService.instance.add('perf: $what ${total}ms: ${_slow.join(' ')}');
    }
    return total;
  }
}
