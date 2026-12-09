/*
 * What this device's collections cost and gave: bytes sent to the people
 * reading them (the open lanes' ranges and the private door's answers),
 * bytes received for the ones followed and kept, the reads answered and
 * the asks refused, all time and per day for the last [days] days.
 *
 * Counted where the bytes pass (XprsServedCollection.readRangeAsync,
 * CollectionDoor.handle and range, the follows' range reads and fetches),
 * nowhere else; kept in the collections' own state store under `stats`,
 * written at most once every [saveAfter] after something changed (a
 * one-shot timer armed by the change, never a poll), and at stop.
 */
import 'dart:async';

import 'collection_state_io.dart';

class CollectionStats {
  CollectionStats._();
  static final CollectionStats instance = CollectionStats._();

  /// The days kept for the chart.
  static const int days = 14;

  /// How long after a change the counters are written.
  static Duration saveAfter = const Duration(seconds: 30);

  int sent = 0, received = 0, reads = 0, refused = 0;

  /// When counting started on this device (ms), 0 before the first count.
  int sinceMs = 0;

  /// Day number (days since 1970, UTC) -> [sent, received].
  final Map<int, List<int>> _byDay = {};

  String? _dir;
  Timer? _save;
  final StreamController<void> _changes = StreamController.broadcast();

  /// Fires (at most once per [saveAfter]) after the counters moved.
  Stream<void> get changes => _changes.stream;

  static int _today() => DateTime.now().toUtc().millisecondsSinceEpoch ~/ 86400000;

  /// Reads what was counted before from the collections' state in [dir].
  Future<void> attach(String dir) async {
    _dir = dir;
    final st = CollectionState.at(dir);
    await st.open();
    final v = st.get('stats');
    if (v is! Map) return;
    int n(String k) => (v[k] as num?)?.toInt() ?? 0;
    sent = n('sent');
    received = n('received');
    reads = n('reads');
    refused = n('refused');
    sinceMs = n('since');
    _byDay.clear();
    final d = v['days'];
    if (d is Map) {
      for (final e in d.entries) {
        final day = int.tryParse('${e.key}');
        final pair = e.value;
        if (day != null && pair is List && pair.length == 2) {
          _byDay[day] = [(pair[0] as num).toInt(), (pair[1] as num).toInt()];
        }
      }
    }
  }

  /// [n] bytes of a collection sent to somebody (one read answered).
  void sentBytes(int n) {
    if (n <= 0) return;
    sent += n;
    reads++;
    _day()[0] += n;
    _moved();
  }

  /// [n] bytes of a collection received from its holder.
  void receivedBytes(int n) {
    if (n <= 0) return;
    received += n;
    _day()[1] += n;
    _moved();
  }

  /// An ask at the door refused (not a member, not here).
  void refusedAsk() {
    refused++;
    _moved();
  }

  List<int> _day() {
    final t = _today();
    if (sinceMs == 0) sinceMs = DateTime.now().millisecondsSinceEpoch;
    final d = _byDay[t] ??= [0, 0];
    _byDay.removeWhere((k, _) => k <= t - days);
    return d;
  }

  void _moved() {
    if (_save != null) return;
    _save = Timer(saveAfter, () {
      _save = null;
      _write();
      if (!_changes.isClosed) _changes.add(null);
    });
  }

  void _write() {
    final dir = _dir;
    if (dir == null) return;
    try {
      CollectionState.at(dir).put('stats', toJson(full: false));
    } catch (_) {}
  }

  /// Writes what is pending now (the shelf stops).
  void flush() {
    _save?.cancel();
    _save = null;
    _write();
  }

  /// The counters; [full]: the days as a list oldest first, every one of
  /// the last [days] there (0 where nothing moved), as a chart draws them.
  Map<String, Object?> toJson({bool full = true}) {
    final t = _today();
    return {
      'sent': sent,
      'received': received,
      'reads': reads,
      'refused': refused,
      'since': sinceMs,
      'days': full
          ? [
              for (var d = t - days + 1; d <= t; d++)
                {'day': d, 'sent': _byDay[d]?[0] ?? 0, 'received': _byDay[d]?[1] ?? 0},
            ]
          : {for (final e in _byDay.entries) '${e.key}': e.value},
    };
  }

  /// A test's fresh start.
  void resetForTest() {
    _save?.cancel();
    _save = null;
    _dir = null;
    sent = received = reads = refused = sinceMs = 0;
    _byDay.clear();
  }
}
