/*
 * Who visits this station's page, and how often: the owner's figures (the
 * Homepage wapp's first tab). Counted at the station's one visitor door,
 * WebChatApi.handle, which already notes every peer; never aired, never
 * served to a visitor.
 *
 * A visit is a peer's first request after [gap] of silence from it: one
 * Reticulum link (a browser through xprs.dev opens one per page load), or
 * one address on the station's own web server. A visitor who proves their
 * key during the visit (`/api/session`, WebChatApi.onVisitor) gives it a
 * name; the rest are visits without one. The owners' own visits are not
 * counted: `self` (the owner's own screens) never, and a visit proven by an
 * owner's key is taken back.
 *
 * Kept in the station's settings store under [key], written once
 * [saveAfter] after a change (a one-shot timer armed by the change, never a
 * poll), and told on `core.visitors` (CoreState: nothing is armed while no
 * wapp listens).
 */
import 'dart:async';
import 'dart:convert';

import '../../platform/key_value_store.dart';
import '../receive/core_state.dart';

class StationVisitors {
  StationVisitors._();
  static final StationVisitors instance = StationVisitors._();

  /// Silence from a peer after which its next request is a new visit.
  static const Duration gap = Duration(minutes: 30);

  /// The days kept for the chart.
  static const int days = 14;

  /// Named visitors kept, the longest silent dropped first.
  static const int whoMax = 300;

  /// Peers remembered for [gap] (the oldest forgotten first).
  static const int peersMax = 512;

  static const String key = 'station.visitors';

  /// How long after a change the figures are written.
  static Duration saveAfter = const Duration(minutes: 1);

  /// Peers that are not visitors: the owner's own screens, the gateway's
  /// own reads of the archive.
  static const Set<String> notVisitors = {'self', 'gateway'};

  int total = 0;
  int sinceS = 0;

  /// Day number (UTC days since 1970) -> visits.
  final Map<int, int> _byDay = {};

  /// Named visitor -> [visits, first seen, last seen] (epoch s). Insertion
  /// order is recency: the first entry is the longest silent.
  final Map<String, List<int>> _who = {};

  /// Peer -> last request (ms), and the name its current visit was given.
  final Map<String, int> _peerLast = {};
  final Map<String, String> _peerCall = {};

  KeyValueStore? _store;
  Timer? _save;

  /// Whether a callsign is one of this station's owners (not counted).
  bool Function(String call) isOwner = (_) => false;

  /// Test seam.
  int Function() nowMs = () => DateTime.now().millisecondsSinceEpoch;

  static int _day(int ms) => ms ~/ 86400000;

  /// Reads what was counted before from [store].
  void attach(KeyValueStore? store) {
    if (store == null || identical(store, _store)) return;
    _store = store;
    final raw = store.getString(key);
    if (raw == null || raw.isEmpty) return;
    try {
      final v = jsonDecode(raw);
      if (v is! Map) return;
      total = (v['total'] as num?)?.toInt() ?? 0;
      sinceS = (v['since'] as num?)?.toInt() ?? 0;
      _byDay.clear();
      final d = v['days'];
      if (d is Map) {
        for (final e in d.entries) {
          final day = int.tryParse('${e.key}');
          if (day != null && e.value is num) _byDay[day] = (e.value as num).toInt();
        }
      }
      _who.clear();
      final w = v['who'];
      if (w is List) {
        for (final r in w) {
          if (r is List && r.length == 4 && r[0] is String) {
            _who[r[0] as String] = [
              (r[1] as num).toInt(),
              (r[2] as num).toInt(),
              (r[3] as num).toInt(),
            ];
          }
        }
      }
    } catch (_) {}
  }

  /// A request from [peer] reached the visitor door. One map lookup unless
  /// it opens a visit.
  void request(String peer) {
    if (peer.isEmpty || notVisitors.contains(peer)) return;
    final now = nowMs();
    final last = _peerLast.remove(peer);
    _peerLast[peer] = now;
    if (last != null && now - last < gap.inMilliseconds) return;
    _peerCall.remove(peer);
    while (_peerLast.length > peersMax) {
      final k = _peerLast.keys.first;
      _peerLast.remove(k);
      _peerCall.remove(k);
    }
    _count(now, 1);
  }

  /// [peer] proved it is [call]: its visit gets that name, once.
  void proven(String peer, String call) {
    final c = call.trim().toUpperCase().split('-').first;
    if (peer.isEmpty || c.isEmpty || notVisitors.contains(peer)) return;
    if (_peerCall[peer] == c) return;
    final now = nowMs();
    // Proven with no request seen first (a test, a door that skips
    // [request]): the proof opens the visit.
    if (!_peerLast.containsKey(peer)) request(peer);
    _peerLast[peer] = now;
    _peerCall[peer] = c;
    if (isOwner(c)) {
      _count(now, -1);
      return;
    }
    final s = now ~/ 1000;
    final w = _who.remove(c) ?? [0, s, s];
    _who[c] = [w[0] + 1, w[1], s];
    while (_who.length > whoMax) {
      _who.remove(_who.keys.first);
    }
    _moved();
  }

  void _count(int now, int n) {
    if (sinceS == 0) sinceS = now ~/ 1000;
    total = (total + n).clamp(0, 1 << 52);
    final d = _day(now);
    _byDay[d] = ((_byDay[d] ?? 0) + n).clamp(0, 1 << 52);
    _byDay.removeWhere((k, _) => k <= d - days);
    _moved();
  }

  void _moved() {
    CoreState.instance.changed(CoreState.visitors);
    _save ??= Timer(saveAfter, flush);
  }

  /// Writes the figures now (also at stop).
  void flush() {
    _save?.cancel();
    _save = null;
    _store?.setString(key, jsonEncode(_json()));
  }

  Map<String, Object?> _json() => {
        'total': total,
        'since': sinceS,
        'days': {for (final e in _byDay.entries) '${e.key}': e.value},
        'who': [
          for (final e in _who.entries) [e.key, ...e.value],
        ],
      };

  /// What the owner reads: totals, the last [days] days oldest first, and
  /// the named visitors, the most recent first, [max] at most. [nameOf]
  /// gives a person's name when one is known.
  Map<String, Object?> view({int max = 50, String? Function(String call)? nameOf}) {
    final today = _day(nowMs());
    final perDay = [for (var d = today - days + 1; d <= today; d++) _byDay[d] ?? 0];
    final recent = _who.entries.toList().reversed.take(max);
    return {
      'total': total,
      'since': sinceS,
      'today': perDay.last,
      'week': perDay.skip(days - 7).fold<int>(0, (a, b) => a + b),
      'days': perDay,
      'people': _who.length,
      'named': _who.values.fold<int>(0, (a, w) => a + w[0]),
      'who': [
        for (final e in recent)
          {
            'call': e.key,
            'visits': e.value[0],
            'first': e.value[1],
            'last': e.value[2],
            if ((nameOf?.call(e.key) ?? '').isNotEmpty) 'name': nameOf!(e.key),
          },
      ],
    };
  }

  void resetForTest() {
    total = 0;
    sinceS = 0;
    _byDay.clear();
    _who.clear();
    _peerLast.clear();
    _peerCall.clear();
    _save?.cancel();
    _save = null;
    _store = null;
    isOwner = (_) => false;
    nowMs = () => DateTime.now().millisecondsSinceEpoch;
  }
}
