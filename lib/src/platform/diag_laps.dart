import 'dart:io';

import '../services/log_service.dart';

/// Diagnosis only (branch stall-diag-0101): where one packet's intake spends
/// its time, and how much of it the thread computed or waited for a core.
class DiagLaps {
  static final Stopwatch _sw = Stopwatch()..start();
  static int _t0 = 0, _at = 0;
  static List<int>? _cpu0;
  static final List<String> _laps = [];

  /// [us on a core, us ready and waiting for one] of the main thread.
  static List<int>? sched() {
    try {
      final w = File('/proc/self/task/$pid/schedstat').readAsStringSync().trim().split(' ');
      return [int.parse(w[0]) ~/ 1000, int.parse(w[1]) ~/ 1000];
    } catch (_) {
      return null;
    }
  }

  static String spent(List<int>? c0) {
    final c1 = sched();
    return c0 == null || c1 == null
        ? 'cpu=?'
        : 'cpu=${(c1[0] - c0[0]) ~/ 1000} waited=${(c1[1] - c0[1]) ~/ 1000}';
  }

  static void begin() {
    _laps.clear();
    _cpu0 = sched();
    _t0 = _at = _sw.elapsedMicroseconds;
  }

  static void lap(String what) {
    final t = _sw.elapsedMicroseconds;
    if (t - _at >= 4000) _laps.add('$what=${(t - _at) ~/ 1000}');
    _at = t;
  }

  static void end(String what) {
    lap('rest');
    final all = _at - _t0;
    if (all < 30000) return;
    LogService.instance.add('diag: $what ${all ~/ 1000}ms ${spent(_cpu0)} ${_laps.join(' ')}');
  }
}
