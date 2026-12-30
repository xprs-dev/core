/*
 * HubRedial -- dials a hub again soon after its connection dropped.
 *
 * A hub that restarts closes every connection and takes some seconds to
 * listen again. The one attempt made in that instant always failed, and the
 * next was the slow regular check, up to five minutes later: measured
 * 2026-12-23, a desktop was away for more than four minutes after each restart
 * of its hub, and nobody could reach it.
 *
 * So a dropped hub is tried after [first], then after twice as long each
 * time, [tries] times; the regular check goes on from there. Each wait has a
 * random part, because the hub lost all its clients in the same second and
 * they must not all come back in the same one. One-shot timers, and only
 * while a dropped hub is missing. A program without a regular check of its own
 * says how often it goes on after that ([then]).
 */
import 'dart:async';
import 'dart:math';

class HubRedial {
  HubRedial({
    required this.attempt,
    required this.connected,
    this.wanted,
    this.first = const Duration(seconds: 3),
    this.tries = 6,
    this.then,
    Random? random,
  }) : _random = random ?? Random();

  /// Connect whatever hub is configured and missing.
  final Future<void> Function() attempt;

  /// The hubs held now, `host:port`.
  final Set<String> Function() connected;

  /// Whether this device holds hubs at all at the moment (a phone on battery
  /// lets go of them); null: always.
  final bool Function()? wanted;

  final Duration first;
  final int tries;

  /// After [tries]: again each time this long has passed, while [wanted]. Null:
  /// it ends there.
  final Duration? then;
  final Random _random;

  final Set<String> _lost = {};
  Timer? _timer;
  int _n = 0;
  bool _trying = false;

  /// Is one of its own attempts on its way?
  bool get trying => _trying;

  /// The connection to [hub] dropped.
  void lost(String hub) {
    if (!(wanted?.call() ?? true)) return;
    _lost.add(hub);
    _n = 0;
    if (!_trying) _arm();
  }

  void _arm() {
    _timer?.cancel();
    _timer = null;
    _lost.removeAll(connected());
    final slow = _n >= tries ? then : null;
    if (_lost.isEmpty || (_n >= tries && slow == null) || !(wanted?.call() ?? true)) {
      _lost.clear();
      return;
    }
    final ms = slow?.inMilliseconds ?? first.inMilliseconds << _n;
    if (slow == null) _n++;
    _timer = Timer(
        Duration(milliseconds: ms + _random.nextInt(ms + 1)), _try);
  }

  Future<void> _try() async {
    _trying = true;
    try {
      await attempt();
    } catch (_) {
      // The next one says more.
    } finally {
      _trying = false;
    }
    _arm();
  }

  void close() {
    _timer?.cancel();
    _timer = null;
    _lost.clear();
  }
}
