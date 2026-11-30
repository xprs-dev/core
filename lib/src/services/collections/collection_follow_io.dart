/*
 * XprsCollectionFollows: the collections, folders and files this person
 * follows, and what is new in them (docs/plan-collections.md §3.1, §4;
 * plan-collections-impl.md §3.6).
 *
 * Following is passive on the holder's side: the holder answers when asked
 * and does nothing else. The follower asks `cmd:history file:<id>
 * only:<folder> since:<newest seen>` when it has a reason:
 *   - the person opened it ([askNow]);
 *   - the holder may be in reach again (an uplink came up, a relay peer was
 *     heard), at most every [reachRetry] per follow;
 *   - its own slow cadence ([cadence], hours), on the host's keep-alive
 *     tick, at most once a minute.
 * Nothing else asks (architecture.md §3, "Change arrives as an event").
 *
 * What comes back are signed `t:file` lines addressed to us with `r:` our
 * ask; each is news under its follow. What happens to news is the
 * follower's switch ([CollectionFetchMode]): only tell, fetch on Wi-Fi, or
 * fetch on any network.
 *
 * Kept in `collections/follows.json` under the active profile.
 */
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../platform/core_host.dart';
import '../../profile/storage_paths.dart';
import '../files/capacity_governor.dart';
import '../log_service.dart';
import '../media/media_fetch.dart';
import 'package:reticulum/reticulum.dart' show MediaRef;
import '../reticulum/rns_service.dart';
import '../xprs/xprs_id.dart';
import '../xprs/xprs_ingest.dart';
import '../xprs/xprs_packet.dart';
import '../xprs/xprs_publisher.dart';

/// What a follower does with news.
enum CollectionFetchMode {
  /// Show it; the person fetches when they choose.
  notify,

  /// Fetch it on Wi-Fi or a cable, show it otherwise.
  wifi,

  /// Fetch it on any network.
  any,
}

/// One file that is new or changed under a follow.
class CollectionNews {
  const CollectionNews(
      {required this.ref, required this.size, required this.path, required this.ts});
  final String ref; // file:<b64u>.<ext>, without the key
  final int size;
  final String path;
  final String ts;

  Map<String, Object> toJson() => {'ref': ref, 'size': size, 'path': path, 'ts': ts};
  static CollectionNews? fromJson(Object? j) {
    if (j is! Map) return null;
    final ref = j['ref'], path = j['path'];
    if (ref is! String || path is! String) return null;
    return CollectionNews(
        ref: ref, size: (j['size'] as num?)?.toInt() ?? 0, path: path, ts: '${j['ts'] ?? ''}');
  }
}

/// A folder (or the whole collection, prefix '') followed at a holder.
class CollectionFollow {
  CollectionFollow(
      {required this.id,
      required this.holder,
      this.prefix = '',
      this.mode = CollectionFetchMode.notify,
      this.seen,
      this.askedMs = 0,
      List<CollectionNews>? news})
      : news = news ?? [];

  /// The collection's id (`<b64u>.zx`).
  final String id;

  /// The station asked (its callsign).
  String holder;
  final String prefix;
  CollectionFetchMode mode;

  /// The newest change seen (`since:` of the next ask), or null: everything.
  String? seen;
  int askedMs;
  final List<CollectionNews> news;

  String get key => '$id|$prefix';

  Map<String, Object?> toJson() => {
        'id': id,
        'holder': holder,
        'prefix': prefix,
        'mode': mode.name,
        'seen': seen,
        'askedMs': askedMs,
        'news': [for (final n in news) n.toJson()],
      };

  static CollectionFollow? fromJson(Object? j) {
    if (j is! Map || j['id'] is! String || j['holder'] is! String) return null;
    return CollectionFollow(
      id: j['id'] as String,
      holder: j['holder'] as String,
      prefix: '${j['prefix'] ?? ''}',
      mode: CollectionFetchMode.values.firstWhere((m) => m.name == j['mode'],
          orElse: () => CollectionFetchMode.notify),
      seen: j['seen'] as String?,
      askedMs: (j['askedMs'] as num?)?.toInt() ?? 0,
      news: [
        for (final n in (j['news'] as List? ?? const []))
          if (CollectionNews.fromJson(n) case final x?) x,
      ],
    );
  }
}

class _Ask {
  _Ask(this.key, this.atTs);
  final String key;
  final String atTs;
  String? newest;
}

class XprsCollectionFollows {
  XprsCollectionFollows._();
  static final XprsCollectionFollows instance = XprsCollectionFollows._();

  /// How often a follow asks on its own.
  Duration cadence = const Duration(hours: 6);

  /// At most this often per follow when the holder may be in reach again.
  Duration reachRetry = const Duration(minutes: 10);

  /// News kept per follow (the oldest dropped).
  static const int newsMax = 500;

  /// Our callsign (the asker), set by the host.
  String Function() self = () => '';

  /// Test seams: how an ask is sent, how a file is fetched, whether the
  /// network is Wi-Fi or a cable.
  Future<void> Function(String wire)? sendOverride;
  Future<bool> Function(CollectionNews n, CollectionFollow f)? fetchOverride;
  Future<bool> Function()? onWifiOverride;

  final Map<String, CollectionFollow> _follows = {};
  final Map<String, _Ask> _pending = {};
  final StreamController<CollectionFollow> _changes = StreamController.broadcast();
  final List<StreamSubscription<Object?>> _subs = [];
  String? _path;
  int _tickAt = 0;
  bool _started = false;

  /// A follow changed (news, a mode): screens redraw from this.
  Stream<CollectionFollow> get changes => _changes.stream;

  List<CollectionFollow> get follows => _follows.values.toList();

  /// Loads the follows and listens for answers and reasons to ask.
  Future<void> start({String? path}) async {
    if (_started) return;
    _started = true;
    _path = path ?? '${activeProfileRoot().basePath}/collections/follows.json';
    await _load();
    if (_hooked) return _listen();
    _hooked = true;
    final prevHeard = XprsIngest.onHeardAny;
    XprsIngest.onHeardAny = (p) {
      prevHeard?.call(p);
      _onHeard(p);
    };
    final prevResult = XprsIngest.onResult;
    XprsIngest.onResult = (p) {
      prevResult?.call(p);
      _onResult(p);
    };
    _listen();
  }

  /// The ingest hooks are chained once per process; this is the rest.
  static bool _hooked = false;

  void _listen() {
    final rns = RnsService.instance;
    _subs
      ..add(rns.uplinkUps.listen((_) => _askReachable()))
      ..add(rns.relayPeerFound.listen((_) => _askReachable()));
    CoreHost.keepAlive.addTickListener(_tick);
  }

  /// Follows [prefix] of collection [id] at [holder] ('' for all of it).
  Future<CollectionFollow> follow(String id, String holder,
      {String prefix = '', CollectionFetchMode mode = CollectionFetchMode.notify}) async {
    final f = _follows.putIfAbsent('$id|$prefix',
        () => CollectionFollow(id: id, holder: holder, prefix: prefix, mode: mode));
    f
      ..holder = holder
      ..mode = mode;
    await _save();
    _changes.add(f);
    unawaited(askNow(f.key));
    return f;
  }

  Future<void> unfollow(String key) async {
    _follows.remove(key);
    await _save();
  }

  /// Changes what a follow does with news.
  Future<void> setMode(String key, CollectionFetchMode mode) async {
    final f = _follows[key];
    if (f == null) return;
    f.mode = mode;
    await _save();
    _changes.add(f);
  }

  /// The person saw the news of [key].
  Future<void> clearNews(String key) async {
    final f = _follows[key];
    if (f == null || f.news.isEmpty) return;
    f.news.clear();
    await _save();
    _changes.add(f);
  }

  /// Asks the holder of [key] what changed since the newest change seen.
  Future<bool> askNow(String key) async {
    final f = _follows[key];
    final me = self();
    if (f == null || me.isEmpty) return false;
    final now = DateTime.now();
    final ts = _ts(now);
    final wire = 't:command f:$me d:${f.holder} ts:$ts cmd:history file:${f.id}'
        '${f.prefix.isEmpty ? '' : ' only:${f.prefix}'}'
        '${f.seen == null ? '' : ' since:${f.seen}'}';
    final p = XprsPacket.parse(wire);
    if (p == null || !p.fits) {
      LogService.instance.add('collections: the ask for ${f.prefix} does not fit a packet');
      return false;
    }
    _pending[xprsIdentifier(p)] = _Ask(key, ts);
    if (_pending.length > 64) _pending.remove(_pending.keys.first);
    f.askedMs = now.millisecondsSinceEpoch;
    final send = sendOverride ?? XprsPublisher.instance.publishWire;
    await send(wire);
    return true;
  }

  void _askReachable() {
    final cut = DateTime.now().millisecondsSinceEpoch - reachRetry.inMilliseconds;
    for (final f in _follows.values) {
      if (f.askedMs < cut) unawaited(askNow(f.key));
    }
  }

  void _tick() {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _tickAt < 60000) return;
    _tickAt = now;
    final cut = now - cadence.inMilliseconds;
    for (final f in _follows.values) {
      if (f.askedMs < cut) unawaited(askNow(f.key));
    }
  }

  void _onHeard(XprsPacket p) {
    if (p.type != 'file') return;
    final ask = _pending[p['r'] ?? ''];
    if (ask == null) return;
    final f = _follows[ask.key];
    final ref = p['file'], path = p['m'];
    if (f == null || ref == null || path == null) return;
    final ts = p['ts'] ?? '';
    if (ask.newest == null || ts.compareTo(ask.newest!) > 0) ask.newest = ts;
    f.news.removeWhere((n) => n.path == path);
    final n = CollectionNews(
        ref: ref, size: int.tryParse(p['size'] ?? '') ?? 0, path: path, ts: ts);
    f.news.add(n);
    if (f.news.length > newsMax) f.news.removeAt(0);
    _changes.add(f);
    if (f.mode != CollectionFetchMode.notify) unawaited(_fetch(n, f));
  }

  void _onResult(XprsPacket p) {
    final r = p['r'] ?? '';
    final ask = _pending[r];
    if (ask == null) return;
    final code = int.tryParse(p['code'] ?? '') ?? 0;
    if (code == 202) return; // a page follows
    _pending.remove(r);
    final f = _follows[ask.key];
    if (f == null) return;
    if (code == 200 || code == 206) {
      if (ask.newest != null) f.seen = ask.newest;
    } else if (code == 404 && f.seen == null) {
      // Nothing under it yet: the next ask starts from when this one was.
      f.seen = ask.atTs;
    }
    unawaited(_save());
    if (code == 206) unawaited(askNow(f.key));
  }

  Future<void> _fetch(CollectionNews n, CollectionFollow f) async {
    if (f.mode == CollectionFetchMode.wifi) {
      final wifi = await (onWifiOverride?.call() ??
          CapacityGovernor.instance.detectNetwork().then(
              (k) => k == NetKind.wifi || k == NetKind.ethernet));
      if (!wifi) return;
    }
    final fetch = fetchOverride ??
        (CollectionNews n, CollectionFollow f) async {
          final ref = MediaRef.parse(n.ref.startsWith('file:') ? n.ref : 'file:${n.ref}');
          if (ref == null) return false;
          return MediaFetch.instance
              .want(ref, from: f.holder, size: n.size, userTapped: true);
        };
    final ok = await fetch(n, f);
    if (!ok) LogService.instance.add('collections: ${n.path} not fetched yet');
  }

  Future<void> _load() async {
    final p = _path;
    if (p == null) return;
    try {
      final f = File(p);
      if (!await f.exists()) return;
      final j = jsonDecode(await f.readAsString());
      for (final x in (j is List ? j : const [])) {
        final c = CollectionFollow.fromJson(x);
        if (c != null) _follows[c.key] = c;
      }
    } catch (e) {
      LogService.instance.add('collections: follows not read: $e');
    }
  }

  Future<void> _saving = Future<void>.value();

  /// Writes the follows, one write after another.
  Future<void> _save() => _saving = _saving.then((_) => _write(), onError: (_) => _write());

  Future<void> _write() async {
    final p = _path;
    if (p == null) return;
    final f = File(p);
    await f.parent.create(recursive: true);
    final tmp = File('$p.tmp');
    await tmp.writeAsString(jsonEncode([for (final x in _follows.values) x.toJson()]));
    await tmp.rename(p);
  }

  /// Stops listening (tests, a host closing).
  Future<void> stopForTest() async {
    await _saving;
    for (final s in _subs) {
      await s.cancel();
    }
    _subs.clear();
    CoreHost.keepAlive.removeTickListener(_tick);
    _follows.clear();
    _pending.clear();
    _started = false;
  }

  static String _ts(DateTime t) {
    final u = t.toUtc();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${u.year}-${two(u.month)}-${two(u.day)}_${two(u.hour)}:${two(u.minute)}:${two(u.second)}';
  }
}
