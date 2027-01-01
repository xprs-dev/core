/*
 * stall_watch — what held the isolate, by name.
 *
 * Everything an isolate runs after main() returns is run by its zone: a
 * timer, a microtask, the rest of an async function after an await, a
 * stream event, a platform message, a frame. A zone can therefore time each
 * of them, and when one holds the isolate for [thresholdMs] or more, say
 * which function it was:
 *
 *   perf: main isolate held 1900ms by Closure: () => void from Function
 *         'XprsFoo._tick': .
 *
 * Why it exists (2026-11-23, performance.md 8.29): a phone froze for two
 * seconds every twenty, and three fixes in a row went to the wrong place
 * because the evidence was log silences and guesses. A release build has
 * no VM service and no symbols for a profiler, and the phone has no root;
 * this needs neither. The names survive because release builds are not
 * obfuscated.
 *
 * An anonymous closure prints no name in a release (AOT) build, only its
 * type, and most timers are anonymous closures. So a periodic timer records
 * where it was created (a stack trace, at creation) and a slow one is named
 * by that place: `timer from MeshService._startSweep (mesh_service.dart:1104)`.
 * A one-shot timer does so only while recording (below): some are made per
 * packet, and a stack trace each was 17% of the main isolate on TANK2
 * (2026-12-13, performance.md 8.38).
 *
 * Anything else (a `then`, a stream listener, an await) has no creation of
 * its own to record, and recording where every callback is registered would
 * cost a stack trace per await. So it is done for a while only: a slow
 * callback that could not be named turns on [deepFor] of recording, at most
 * once per [deepEvery], and the next slow one is named by the place that
 * registered it: `callback from XprsFoo._onReply (xprs_foo.dart:88)`.
 *
 * Where the time goes, not only the long holds (2026-12-08): the Hotwav's
 * main thread was busy more than half of the time with no single hold over
 * 250 ms to explain it, and Android runs Dart on its main thread, so that
 * busyness is what ends in "not responding". Every outermost callback's
 * time is therefore summed, and once a minute one line says how busy the
 * isolate was and which places took most of it (those of [busyMinMs] or
 * more, named like the slow ones):
 *
 *   perf: main isolate busy 34% (20.4s/min, 8812 callbacks) — callback
 *         from XprsLan.start (xprs_lan.dart:180) 9.1s/3110, ...
 *
 * Cost: two clock reads per callback, and a line only for a slow one, at
 * most [maxPerMinute] a minute. A callback inside another (a synchronous
 * stream event) is timed too and marked "inside": the innermost slow one is
 * the culprit, the outer ones only contain it. Never a person's words: the
 * line names code, not data.
 */
library;

import 'dart:async';

class StallWatch {
  StallWatch({
    required this.report,
    this.label = 'main isolate',
    this.thresholdMs = 250,
    this.maxPerMinute = 20,
    Duration recordAtStart = Duration.zero,
    this.recordEvery = 16,
  }) : _deepUntilMs = recordAtStart.inMilliseconds;

  /// Where a line goes (LogService.instance.add).
  final void Function(String line) report;
  final String label;
  final int thresholdMs;
  final int maxPerMinute;

  final Stopwatch _clock = Stopwatch()..start();
  int _depth = 0;

  /// A callback inside the current outermost one has already been named:
  /// the outer one, which only contains it, is not reported again.
  bool _namedInside = false;

  /// What the callback running now is, said by itself: a call that comes from
  /// the platform (a heard packet, the heartbeat) has no place in the code to be
  /// named by, and three seconds of every minute were `() => void`. The first
  /// word said counts; it ends with the callback.
  static String? _label;
  static void nowIn(String what) => _label ??= what;
  int _minute = -1;
  int _lines = 0;

  /// How long registration sites are recorded after an unnamed slow
  /// callback, and how seldom that may start.
  final Duration deepFor = const Duration(minutes: 5);
  final Duration deepEvery = const Duration(minutes: 30);
  /// Where callbacks come from can also be recorded for the first minutes
  /// of the process ([recordAtStart]): a stream listener is registered once,
  /// at start, and a slow one would otherwise never be named (seen on the
  /// C61 with beta.9: `held 820ms by Closure: (dynamic) => Null`). Off by
  /// default since 2026-12-13: a stack trace per await during start was 17%
  /// of the main isolate's first minute on TANK2, while the app was at its
  /// busiest and least responsive (performance.md 8.38). A debugging build
  /// passes a duration.
  int _deepUntilMs;
  int _deepLastMs = -1 << 40;
  final Expando<StackTrace> _sites = Expando<StackTrace>('stall-watch-site');

  bool get _deep => _clock.elapsedMilliseconds < _deepUntilMs;

  /// While recording, one registration in [recordEvery] is recorded: a
  /// stack trace each was 17 to 19% of the main isolate on TANK2 (one per
  /// await, one per packet's timer), and a callback slow enough to matter
  /// comes back often enough to be among the recorded ones.
  final int recordEvery;
  int _recordTurn = 0;
  bool get _record => _deep && (++_recordTurn % recordEvery) == 0;

  /// Callbacks timed, and how many crossed the threshold (status).
  int timed = 0;
  int slow = 0;

  /// The minute's outermost time, all of it and by place (see above).
  static const int busyMinMs = 2;
  int _busyUs = 0;
  int _busyCalls = 0;
  int _busyMinute = -1;
  final Map<String, List<int>> _busyBy = {};
  final Expando<String> _siteNames = Expando<String>('stall-watch-name');

  ZoneSpecification get spec => ZoneSpecification(
        createTimer: (Zone self, ZoneDelegate parent, Zone zone, Duration d,
            void Function() f) {
          // Only while recording: a one-shot timer is made per packet in
          // places (RnsService._onInbound), and a stack trace each was most
          // of the watch's cost (performance.md 8.38). A slow timer that
          // goes unnamed turns recording on, and the next one is named.
          final site = _record ? StackTrace.current : null;
          return parent.createTimer(zone, d, () {
            // The callback Dart passes here already runs itself through the
            // zone (run, below): hand it the place, and let it report.
            _site = site;
            try {
              f();
            } finally {
              _site = null;
            }
          });
        },
        createPeriodicTimer: (Zone self, ZoneDelegate parent, Zone zone,
            Duration d, void Function(Timer) f) {
          final site = StackTrace.current;
          return parent.createPeriodicTimer(zone, d, (Timer t) {
            _site = site;
            try {
              f(t);
            } finally {
              _site = null;
            }
          });
        },
        registerCallback: <R>(Zone self, ZoneDelegate parent, Zone zone,
            R Function() f) {
          final r = parent.registerCallback<R>(zone, f);
          if (_record) _sites[r] = StackTrace.current;
          return r;
        },
        registerUnaryCallback: <R, T>(Zone self, ZoneDelegate parent,
            Zone zone, R Function(T) f) {
          final r = parent.registerUnaryCallback<R, T>(zone, f);
          if (_record) _sites[r] = StackTrace.current;
          return r;
        },
        registerBinaryCallback: <R, T1, T2>(Zone self, ZoneDelegate parent,
            Zone zone, R Function(T1, T2) f) {
          final r = parent.registerBinaryCallback<R, T1, T2>(zone, f);
          if (_record) _sites[r] = StackTrace.current;
          return r;
        },
        run: <R>(Zone self, ZoneDelegate parent, Zone zone, R Function() f) {
          final site = _takeSite() ?? _sites[f];
          final t0 = _enter();
          try {
            return parent.run<R>(zone, f);
          } finally {
            _leave(t0, f, site: site);
          }
        },
        runUnary: <R, T>(Zone self, ZoneDelegate parent, Zone zone,
            R Function(T) f, T arg) {
          final site = _takeSite() ?? _sites[f];
          final t0 = _enter();
          try {
            return parent.runUnary<R, T>(zone, f, arg);
          } finally {
            _leave(t0, f, site: site);
          }
        },
        runBinary: <R, T1, T2>(Zone self, ZoneDelegate parent, Zone zone,
            R Function(T1, T2) f, T1 a1, T2 a2) {
          final site = _takeSite() ?? _sites[f];
          final t0 = _enter();
          try {
            return parent.runBinary<R, T1, T2>(zone, f, a1, a2);
          } finally {
            _leave(t0, f, site: site);
          }
        },
      );

  /// Where the timer that is firing was made, for the run it starts.
  StackTrace? _site;

  StackTrace? _takeSite() {
    final s = _site;
    _site = null;
    return s;
  }

  int _enter() {
    _depth++;
    return _clock.elapsedMicroseconds;
  }

  void _leave(int t0, Function f, {StackTrace? site}) {
    _depth--;
    timed++;
    final us = _clock.elapsedMicroseconds - t0;
    final said = _label;
    if (_depth == 0) {
      _label = null;
      _busy(us, f, site, said);
    }
    if (us < thresholdMs * 1000) {
      if (_depth == 0) _namedInside = false;
      return;
    }
    if (_depth == 0 && _namedInside) {
      _namedInside = false;
      return;
    }
    if (_depth > 0) _namedInside = true;
    slow++;
    final minute = _clock.elapsedMilliseconds ~/ 60000;
    if (minute != _minute) {
      _minute = minute;
      _lines = 0;
    }
    // Unnamed: record where callbacks come from for a while, so the next
    // one is named.
    var deepNote = '';
    final nowMs = _clock.elapsedMilliseconds;
    if (site == null && !_deep && nowMs - _deepLastMs >= deepEvery.inMilliseconds) {
      _deepLastMs = nowMs;
      _deepUntilMs = nowMs + deepFor.inMilliseconds;
      deepNote = '; recording where callbacks come from for '
          '${deepFor.inMinutes} min to name the next one';
    }
    if (++_lines > maxPerMinute) {
      // Said once: who reads the log for stops must not take silence for none.
      if (_lines == maxPerMinute + 1) {
        try {
          report('perf: $label held more than $maxPerMinute times in this minute, '
              'the rest is not listed');
        } catch (_) {}
      }
      return;
    }
    var name = said != null
        ? said
        : site == null
        ? '$f$deepNote'
        : _isTimerSite(site)
            ? 'timer from ${_siteOf(site)}'
            : 'callback from ${_siteOf(site)}';
    if (name.length > 200) name = '${name.substring(0, 200)}...';
    const where = '';
    try {
      report('perf: $label held ${us ~/ 1000}ms by $name$where');
    } catch (_) {
      // A report that throws must not take the callback's result with it.
    }
  }

  /// Add one outermost callback to the minute; at a new minute, say the
  /// last one's share and its biggest places.
  void _busy(int us, Function f, StackTrace? site, [String? said]) {
    final minute = _clock.elapsedMilliseconds ~/ 60000;
    if (minute != _busyMinute) {
      if (_busyMinute >= 0 && _busyCalls > 0) _sayBusy();
      _busyMinute = minute;
      _busyUs = 0;
      _busyCalls = 0;
      _busyBy.clear();
    }
    _busyUs += us;
    _busyCalls++;
    if (us < busyMinMs * 1000) return;
    String name;
    if (said != null) {
      name = said;
    } else if (site != null) {
      name = _siteNames[site] ??= (_isTimerSite(site)
          ? 'timer from ${_siteOf(site)}'
          : 'callback from ${_siteOf(site)}');
    } else {
      name = '${f.runtimeType}';
    }
    final e = _busyBy.putIfAbsent(name, () => [0, 0]);
    e[0] += us;
    e[1]++;
  }

  /// Say the minute so far now and start a new one (tests; a status page).
  void flushBusy() {
    if (_busyCalls > 0) _sayBusy();
    _busyUs = 0;
    _busyCalls = 0;
    _busyBy.clear();
  }

  void _sayBusy() {
    final top = _busyBy.entries.toList()
      ..sort((a, b) => b.value[0].compareTo(a.value[0]));
    final parts = [
      for (final e in top.take(6))
        '${e.key} ${(e.value[0] / 1e6).toStringAsFixed(1)}s/${e.value[1]}',
    ];
    try {
      report('perf: $label busy ${_busyUs ~/ 600000}% '
          '(${(_busyUs / 1e6).toStringAsFixed(1)}s/min, $_busyCalls callbacks)'
          '${parts.isEmpty ? '' : ' — ${parts.join(', ')}'}');
    } catch (_) {}
  }

  /// A site taken at a timer's creation, not at a callback's registration.
  static bool _isTimerSite(StackTrace st) => '$st'.contains('dart:async/timer.dart');

  static final RegExp _frame = RegExp(r'^#\d+\s+(.+?) \((.+?)\)$');

  /// The first two frames of [st] that are not the SDK's or this file's:
  /// `Owner.method (file.dart:line) < Caller.method (file.dart:line)`.
  static String _siteOf(StackTrace st) {
    final out = <String>[];
    for (final line in '$st'.split('\n')) {
      final m = _frame.firstMatch(line.trim());
      if (m == null) continue;
      final where = m.group(2)!;
      if (where.startsWith('dart:') || where.contains('stall_watch.dart')) continue;
      final file = where.split('/').last;
      out.add('${m.group(1)} ($file)');
      if (out.length == 2) break;
    }
    return out.isEmpty ? 'an unknown place' : out.join(' < ');
  }
}
