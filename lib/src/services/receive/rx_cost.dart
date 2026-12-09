import '../../platform/core_host.dart';
import '../log_service.dart';

/// What the receive door costs the isolate that draws, by stage.
///
/// A Hotwav spent 60 to 115 ms of its main isolate on each LAN packet where
/// TANK2 spent 7 on the same traffic (2026-12-09), and the stall watch could
/// only name the socket callback around all of it. Each stage of
/// [PacketGateway.receive] is timed here: the minute's `perf: rx` line says
/// where the time went (`<stage>Ms`, `<stage>N`, `<stage>Max`), and a single
/// stage over [slowMs] is said once with the packet's type, sender and
/// bearer, at most every [slowEvery].
///
/// A stopwatch read per stage is all it costs; nothing is kept per packet.
class RxCost {
  RxCost._() {
    CoreHost.perfSources['rx'] = drain;
  }
  static final RxCost instance = RxCost._();

  static const int slowMs = 100;
  static const Duration slowEvery = Duration(minutes: 1);

  final Stopwatch _clock = Stopwatch()..start();
  final Map<String, int> _us = {};
  final Map<String, int> _n = {};
  final Map<String, int> _max = {};
  int _lastSlowUs = -(1 << 40);

  /// Now, for [lap]'s [since].
  int get now => _clock.elapsedMicroseconds;

  /// Count [stage] as having run from [since] until now; returns now, the
  /// next stage's start. [what] names the packet in a slow line (built only
  /// when one is said).
  int lap(String stage, int since, [String Function()? what]) {
    final t = _clock.elapsedMicroseconds;
    final d = t - since;
    _us[stage] = (_us[stage] ?? 0) + d;
    _n[stage] = (_n[stage] ?? 0) + 1;
    if (d > (_max[stage] ?? 0)) _max[stage] = d;
    if (d >= slowMs * 1000 && t - _lastSlowUs >= slowEvery.inMicroseconds) {
      _lastSlowUs = t;
      LogService.instance.add(
          'perf: rx slow $stage ${d ~/ 1000}ms${what == null ? '' : ' ${what()}'}');
    }
    return t;
  }

  /// The minute's counters, in milliseconds, and a fresh start.
  Map<String, int> drain() {
    final out = <String, int>{};
    for (final s in _us.keys) {
      out['${s}Ms'] = _us[s]! ~/ 1000;
      out['${s}N'] = _n[s] ?? 0;
      out['${s}Max'] = (_max[s] ?? 0) ~/ 1000;
    }
    _us.clear();
    _n.clear();
    _max.clear();
    return out;
  }
}
