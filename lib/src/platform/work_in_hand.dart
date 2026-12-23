/*
 * WorkInHand: what the workers were given and have not finished.
 *
 * A worker at 100% is invisible from the main isolate (performance.md 1.1),
 * and "which one, doing what" was answered by hand, from addresses, after a
 * phone had burned seven hours (8.47). Whoever hands work to another isolate
 * says so here, on the main isolate, and says when it came back: two map
 * writes. [UsageRecord] reads it once a minute.
 */
class WorkInHand {
  WorkInHand._();

  static int _next = 1;
  static final Map<int, (String, Stopwatch)> _open = {};

  /// Work that ran [slow] or longer, since the last [drain]: name -> (times,
  /// ms).
  static final Map<String, (int, int)> _done = {};

  /// Shorter work is not listed by name.
  static const Duration slow = Duration(seconds: 1);

  /// [what] was handed to a worker. Give the answer to [end].
  static int begin(String what) {
    final id = _next++;
    _open[id] = (what, Stopwatch()..start());
    return id;
  }

  static void end(int id) {
    final w = _open.remove(id);
    if (w == null || w.$2.elapsed < slow) return;
    final had = _done[w.$1] ?? (0, 0);
    _done[w.$1] = (had.$1 + 1, had.$2 + w.$2.elapsedMilliseconds);
  }

  /// [f], told as [what] while it runs.
  static Future<R> run<R>(String what, Future<R> Function() f) async {
    final id = begin(what);
    try {
      return await f();
    } finally {
      end(id);
    }
  }

  /// What has been out for [slow] or longer, the longest first, in seconds.
  static List<(String, int)> get open => [
        for (final w in _open.values)
          if (w.$2.elapsed >= slow) (w.$1, w.$2.elapsed.inSeconds),
      ]..sort((a, b) => b.$2.compareTo(a.$2));

  /// The slow work that came back since the last call: name -> (times, ms).
  static Map<String, (int, int)> drain() {
    final r = Map.of(_done);
    _done.clear();
    return r;
  }
}
