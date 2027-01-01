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
import 'dart:io';
import 'dart:typed_data';

import 'package:zx/zx.dart' show zxCheckSealsAt, zxCheckSealsRemote;

import '../../platform/core_host.dart';
import '../../platform/off_thread.dart';
import '../../profile/storage_paths.dart';
import '../files/capacity_governor.dart';
import '../log_service.dart';
import '../media/media_fetch.dart';
import 'package:reticulum/reticulum.dart' show MediaRef, NostrCrypto;
import '../people/xprs_people.dart';
import '../reticulum/rns_service.dart';
import '../xprs/xprs_primary.dart' show xprsPrimaryCallsign;
import '../xprs/xprs_files.dart' show xprsFileSha;
import '../station/station_visits.dart';
import '../web_chat_api.dart';
import '../xprs/xprs_fetch.dart';
import '../xprs/xprs_folder.dart' show xprsFileRefOf;
import '../xprs/xprs_id.dart';
import '../xprs/xprs_ingest.dart';
import '../xprs/xprs_packet.dart';
import '../xprs/xprs_publisher.dart';
import '../xprs/xprs_vocab.dart' show xprsTryCallsigns;
import '../preferences_service.dart';
import 'collection_stats_io.dart';
import 'collection_door_io.dart';
import 'collection_pool_io.dart';
import 'collection_ref.dart';
import 'torrent_changes_io.dart';
import 'torrent_log_io.dart';
import 'torrent_tracker.dart';
import 'collection_served_io.dart' show XprsServedCollection, collectionCallsignOf;
import 'collection_state_io.dart';
import '../xprs/xprs_sig.dart';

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
      this.root,
      this.check,
      this.keepPath,
      this.keepFiles = false,
      this.version = 0,
      this.name = '',
      this.admin,
      this.archive,
      this.identity,
      this.askedMs = 0,
      List<String>? alt,
      this.indexOnly = false,
      this.private = false,
      this.unsure = false,
      this.pinned = false,
      this.lookedMs = 0,
      this.alone = false,
      this.keptFor = '',
      this.rival,
      List<CollectionNews>? news})
      : news = news ?? [],
        alt = alt ?? [];

  /// The other holders an archiver named after [holder], best first
  /// (its `m:try`, ranked by what keeps each going, 13.0.4): read from in
  /// order when [holder] is not reached, and asked instead when it does
  /// not answer.
  final List<String> alt;

  /// What the collection is called, as people read it ("Field days"): from
  /// the line it was shared with, then from its holder's answers (the
  /// `tag:collection` line, `m:` its name). '' until either says.
  String name;

  /// The collection's `X6` (plan-collections §2b.1).
  final String id;

  /// The `X6`'s key (x-only, hex), from its verified `t:identity`: every
  /// seal of the archive must name it as admin. Null until heard.
  String? admin;

  /// The archive's own ref (`<b64u>.zx`), read by range; from the holder's
  /// answer.
  String? archive;

  /// The `X6`'s signed `t:identity`, as verified (a kept copy serves it).
  String? identity;

  /// The station asked (its callsign).
  String holder;
  final String prefix;
  CollectionFetchMode mode;

  /// The newest change seen (`since:` of the next ask), or null: everything.
  String? seen;

  /// The root (hex) of the newest seal checked: the next check reads only
  /// the versions after it.
  String? root;

  /// Where this device keeps the torrent's catalog: the list of its files
  /// (names, sizes, hashes), its tail fetched with each new version. Every
  /// open torrent followed has one, so it is browsed and searched here
  /// (plan-collections §2d.4).
  String? keepPath;

  /// The version of the catalog its news was read up to.
  int version;

  /// "Keep": every file of it is downloaded too, and shared from here.
  bool keepFiles;

  /// Followed privately (XPRS.md 16.2): this device hosts nothing of it, says
  /// so to nobody and gives no file of it to anybody.
  bool alone;

  /// The callsign this device keeps the torrent for, whose owner allowed it
  /// (XprsKeepFor); '' for a follow of the person here.
  String keptFor;

  /// The last check of the admin's signatures: 'ok', 'broken' (a version
  /// not signed by the admin or a maintainer, or changed), or null (not
  /// checked yet, or the holder did not answer the reads).
  String? check;
  int askedMs;
  final List<CollectionNews> news;

  /// An archiver's copy of the catalog, kept only to index who holds its
  /// files (XPRS.md 12.9.2, plan-collections §2d): never served, never
  /// listed to the person, never asked on a cadence. [id] is the archive's
  /// ref, and the admin is taken from version 1, which the ref proves.
  final bool indexOnly;

  /// A private collection (plan-collections §2e), shared with this person:
  /// asked and read only through its holder's door ([CollectionDoor]),
  /// never on the open lanes, and a kept copy is served to nobody else.
  bool private;

  /// Followed from a bare reference (`@X6ABCD`), which does not say whether
  /// the torrent is private: its holder's door is asked first, and its
  /// answer settles it (let in: private; refused: asked on the open lanes).
  bool unsure;

  /// The holder's door did not let this person in, and nobody gave it openly
  /// either: a private one, whose owner now sees who asked. Knocked at again
  /// with every ask, and when a message comes: that is how an owner says yes.
  bool refused = false;
  bool get knocking => refused && root == null && version == 0;

  /// The address carried the whole key ([admin] is that one): nothing any station
  /// says changes whose torrent this is.
  bool pinned;

  /// When somebody last looked into it without wanting it (0: it is wanted):
  /// its list is here to be read, nothing is asked for it by itself, nothing
  /// of it is taken for others, and it is forgotten after [lookedFor].
  int lookedMs;
  bool get looked => lookedMs > 0;
  static const Duration lookedFor = Duration(days: 7);

  /// Another key (hex) that signs as this X6. Followed by its short name
  /// alone, whose torrent was meant cannot be known then: said to the person.
  String? rival;

  /// Followed by a short name that two keys claim.
  bool get disputed => rival != null && !pinned;

  String get key => '$id|$prefix';

  Map<String, Object?> toJson() => {
        'id': id,
        'holder': holder,
        'prefix': prefix,
        'mode': mode.name,
        'seen': seen,
        'root': root,
        'check': check,
        if (keepPath != null) 'keep': keepPath,
        if (keepFiles) 'files': true,
        if (version > 0) 'version': version,
        if (name.isNotEmpty) 'name': name,
        if (admin != null) 'admin': admin,
        if (archive != null) 'archive': archive,
        if (identity != null) 'identity': identity,
        'askedMs': askedMs,
        if (alt.isNotEmpty) 'alt': alt,
        if (indexOnly) 'index': true,
        if (private) 'private': true,
        if (unsure) 'unsure': true,
        if (knocking) 'refused': true,
        if (pinned) 'pinned': true,
        if (looked) 'looked': lookedMs,
        if (alone) 'alone': true,
        if (keptFor.isNotEmpty) 'keptFor': keptFor,
        if (rival != null) 'rival': rival,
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
      root: j['root'] as String?,
      check: j['check'] as String?,
      keepPath: j['keep'] as String?,
      keepFiles: j['files'] == true,
      alone: j['alone'] == true,
      keptFor: '${j['keptFor'] ?? ''}',
      version: (j['version'] as num?)?.toInt() ?? 0,
      name: '${j['name'] ?? ''}',
      admin: j['admin'] as String?,
      archive: j['archive'] as String?,
      identity: j['identity'] as String?,
      askedMs: (j['askedMs'] as num?)?.toInt() ?? 0,
      alt: [for (final a in (j['alt'] as List? ?? const [])) '$a'],
      indexOnly: j['index'] == true,
      private: j['private'] == true,
      unsure: j['unsure'] == true,
      pinned: j['pinned'] == true,
      lookedMs: (j['looked'] as num?)?.toInt() ?? 0,
      rival: j['rival'] as String?,
      news: [
        for (final n in (j['news'] as List? ?? const []))
          if (CollectionNews.fromJson(n) case final x?) x,
      ],
    )..refused = j['refused'] == true;
  }
}

class _Ask {
  _Ask(this.key, this.atTs, {this.where = false});
  final String key;
  final String atTs;

  /// Asked an archiver where the collection is, not its holder.
  final bool where;
  String? newest;
  final List<CollectionNews> got = [];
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

  /// Reads [length] bytes of [ref] at [holder] from [offset]: the bytes and
  /// the file's whole size, or null. Default: a station visit (HTTP over
  /// whatever lane reaches it), as a borrowed map is read.
  Future<(Uint8List, int)?> Function(String holder, String ref, int offset, int length)?
      rangeOverride;

  final Map<String, CollectionFollow> _follows = {};
  final Map<String, _Ask> _pending = {};
  final StreamController<CollectionFollow> _changes = StreamController.broadcast();
  final List<StreamSubscription<Object?>> _subs = [];
  String? _path;
  int _tickAt = 0;
  bool _started = false;

  /// A follow changed (news, a mode): screens redraw from this.
  Stream<CollectionFollow> get changes => _changes.stream;

  /// What the person follows and keeps (an archiver's index copies are
  /// not among them: [indexed]).
  List<CollectionFollow> get follows =>
      [for (final f in _follows.values) if (!f.indexOnly) f];

  /// The catalogs this station keeps only to index their holders.
  List<CollectionFollow> get indexed =>
      [for (final f in _follows.values) if (f.indexOnly) f];

  /// Loads the follows and listens for answers and reasons to ask.
  Future<void> start({String? path}) async {
    if (_started) return;
    _started = true;
    _path = path ?? '${activeProfileRoot().basePath}/collections/follows.json';
    await _load();
    XprsServedCollection.identityOf =
        (x6) => _follows.values.where((f) => f.id == x6 && f.identity != null).firstOrNull?.identity;
    // Listeners of the ingest's own, not a wrap of its hooks: the mesh
    // assigns those again when it starts, after this on the app.
    XprsIngest.heardListeners.add(_onHeard);
    XprsIngest.resultListeners.add(_onResult);
    TorrentLog.instance.secret = (x6) => _follows.values.any((f) => f.id == x6 && f.private);
    await TorrentLog.instance.start('${File(_path!).parent.path}/torrent_log.zx');
    TorrentLog.instance.reads = (x6) => _follows.values.any((f) => f.id == x6 && !f.indexOnly && !f.private);
    // The key a torrent was followed by, before the one this device knows its
    // short name by.
    final known = TorrentLog.instance.keyOf;
    TorrentLog.instance.keyOf = (c) {
      final admin = c.startsWith('X6')
          ? _follows.values.where((f) => f.id == c && f.admin != null).firstOrNull?.admin
          : null;
      return admin != null ? _bytes(admin) : known(c);
    };
    _letGoOfKeys = () => TorrentLog.instance.keyOf = known;
    TorrentChanges.instance
      ..range = ((x6, holder, ref, offset, length) => (rangeOverride ??
          (TorrentLog.instance.secret(x6) ? _doorRange : _visitRange))(holder, ref, offset, length))
      ..sources = ((x6) => {
            for (final f in _follows.values)
              if (f.id == x6) ...[f.holder, ...f.alt],
            if (!TorrentLog.instance.secret(x6)) ...archivers().take(3),
          })
      ..listOf = ((x6) {
        final at = _follows.values
            .where((f) => f.id == x6 && !f.indexOnly && f.prefix.isEmpty && f.keepPath != null)
            .firstOrNull?.keepPath;
        return at == null ? null : (path: at, key: '');
      });
    await TorrentChanges.instance.start(File(_path!).parent.path);
    _listen();
  }

  void Function()? _letGoOfKeys;

  void _listen() {
    final rns = RnsService.instance;
    _subs
      ..add(rns.uplinkUps.listen((_) => _askReachable()))
      ..add(rns.relayPeerFound.listen((_) => _askReachable()))
      ..add(rns.nodeBack.listen(_holderBack))
      ..add(rns.peerLearned.listen((c) => _whenReached(c.toUpperCase())));
    CoreHost.keepAlive.addTickListener(_tick);
  }

  /// When each follow was last looked at because its holder came back.
  final Map<String, int> _backMs = {};

  /// The device with Reticulum identity [idHex] is heard again: a follow
  /// whose holder states it as theirs (6.3.3) looks now, at most once a
  /// minute. A keep that missed its holder waited six hours for its cadence
  /// (an archiver's index none at all), while the holder, a desktop that
  /// had just reconnected, was a link away (bench 2026-12-09).
  void _holderBack(String idHex) {
    if (_follows.isEmpty) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final ids = <String, bool>{};
    for (final f in _follows.values) {
      final h = f.holder;
      if (h.isEmpty || f.private) continue;
      final mine = ids[h] ??= XprsPeople.instance
          .reachCall(h, XprsIdType.reticulum)
          .contains(idHex);
      if (!mine) continue;
      if (_keeping.contains(f.key)) {
        _keepAgain.add(f.key);
        continue;
      }
      if (now - (_backMs[f.key] ?? 0) < 60000) continue;
      _backMs[f.key] = now;
      if (_backMs.length > 1024) _backMs.remove(_backMs.keys.first);
      LogService.instance.add('collections: ${f.id}: ${f.holder} is back, looking again');
      unawaited(f.indexOnly ? keepNow(f.key) : askNow(f.key));
    }
  }

  /// A follow made before following was hosting has no copy of the list, and
  /// without one nothing of the torrent can be given to others: it gets one
  /// (2026-12-29). Called once [catalogPath] is known.
  Future<void> giveLists() async {
    var n = 0;
    for (final f in _follows.values) {
      if (f.prefix.isNotEmpty || f.keepPath != null || !f.id.startsWith('X6')) continue;
      f.keepPath = catalogPath?.call(f.id);
      if (f.keepPath != null) n++;
    }
    if (n == 0) return;
    LogService.instance.add('collections: $n follow(s) keep the list now');
    await _save();
  }

  /// Follows [prefix] of collection [id] at [holder] ('' for all of it).
  Future<CollectionFollow> follow(String id, String holder,
      {String prefix = '',
      CollectionFetchMode mode = CollectionFetchMode.notify,
      String name = '',
      bool private = false,
      bool unsure = false,
      bool? alone,
      bool looked = false,
      String key = ''}) async {
    // The whole key was named: this one and no other goes by the X6 here.
    if (key.isNotEmpty) {
      if (torrentX6Of(key) != id) throw ArgumentError('$id is not of this key');
      final had = _follows['$id|$prefix'];
      if (had != null && had.admin != null && had.admin != key) {
        throw StateError('another torrent goes by the short name $id on this device. '
            'Stop following that one first');
      }
    }
    final known = _follows.containsKey('$id|$prefix');
    final f = _follows.putIfAbsent('$id|$prefix',
        () => CollectionFollow(id: id, holder: holder, prefix: prefix, mode: mode));
    if (!looked || !known || f.looked) {
      f.lookedMs = looked ? DateTime.now().millisecondsSinceEpoch : 0;
    }
    // An X6 alone (a link names nothing else) keeps the holder found.
    if (holder.isNotEmpty || f.holder.isEmpty) f.holder = holder;
    f.mode = mode;
    if (alone != null) f.alone = alone;
    if (key.isNotEmpty) {
      f
        ..admin = key
        ..pinned = true;
      unawaited(_holdersByKey(f));
    }
    if (private) f.private = true;
    // A follow already settled stays settled; a new one from a reference
    // asks the door first.
    if (unsure && !f.private && f.seen == null) f.unsure = true;
    if (prefix.isEmpty) f.keepPath ??= catalogPath?.call(id);
    if (name.trim().isNotEmpty) f.name = name.trim();
    await _save();
    _changes.add(f);
    unawaited(askNow(f.key));
    return f;
  }

  /// Follows the torrent whose whole list lies at [from] (somebody handed it over as
  /// a file): its signatures and data are checked as those of a list from the
  /// network. A longer copy here stays. Answers its X6. [own]: made on this device.
  Future<String> adopt(String from, {required bool Function(String x6) own}) async {
    final f = File(from);
    final size = await f.length();
    await f.rename('$from.tail');
    final ok = await offThread(_checkTail, (path: from, have: 0, size: size, root: null));
    await File('$from.tail').rename(from);
    if (ok == null || ok.$2.isEmpty) throw StateError('the file list is invalid or corrupted');
    final admin = ok.$2, x6 = collectionCallsignOf(admin);
    if (own(x6)) return x6;
    final t = await follow(x6, '', key: admin);
    final to = t.keepPath;
    if (to == null) throw StateError('torrents are not available in this program');
    if (!await File(to).exists() || await File(to).length() < size) {
      await File(to).parent.create(recursive: true);
      CollectionBookPool.instance.forget(to);
      await f.copy(to);
      t
        ..root = ok.$1
        ..check = 'ok';
      await _save();
    }
    _changes.add(t);
    onCatalog?.call(t);
    return x6;
  }

  /// Nobody gave the list of [key] openly so far: it may be a private one this
  /// person was let into, so its holder's door is asked as well (as for a
  /// reference that does not say, [CollectionFollow.unsure]).
  Future<bool> knock(String key) async {
    final f = _follows[key];
    if (f == null || f.root != null) return false;
    if (!f.private) f.refused = true;
    return askNow(key);
  }

  /// Who holds the torrent of [f]'s key, asked by the key as a file is by its
  /// hash: right also where somebody else goes by the same X6.
  Future<void> _holdersByKey(CollectionFollow f) async {
    await TorrentTracker.instance.holders(xprsFileRefOf(f.admin!, 'zx'), (call, _) {
      if (f.holder.isEmpty) {
        f.holder = call;
      } else if (f.holder != call && !f.alt.contains(call)) {
        f.alt.add(call);
      } else {
        return;
      }
      unawaited(_save());
      if (f.root == null) unawaited(catalogNow(f));
    });
  }

  /// Keeps a whole copy of collection [id] from [holder] at [path] (a
  /// `.zx`): each new version's tail is fetched, checked and appended.
  /// [forCall]: for somebody else, whom the owner of this device allowed.
  Future<CollectionFollow> keep(String id, String holder, String path, {String forCall = ''}) async {
    final f = _follows.putIfAbsent('$id|', () => CollectionFollow(id: id, holder: holder));
    f
      ..holder = holder
      ..keepFiles = true
      ..keptFor = forCall
      ..keepPath = path;
    await _save();
    _changes.add(f);
    // Ask too: the answer says what is new, and makes the holder look at
    // its newest version before the tail is read.
    unawaited(askNow(f.key));
    unawaited(keepNow(f.key));
    return f;
  }

  /// Keeps the catalog of collection [ref] from [holder] at [path] only to
  /// index who holds its files (an archiver, plan-collections §2d): each
  /// new version's tail is fetched and checked as a keeper's is; nothing is
  /// served from it and nothing is asked on a cadence. A holder's new
  /// announcement is the reason to look again.
  /// True when the catalog was brought up to date (keepNow).
  ///
  /// The catalog is a content-addressed file checked against its ref and
  /// its admin's seals, so when the holder is not reached it may come from
  /// any station that keeps it: [also], asked in order (the archivers that
  /// handed the record here, then the known ones).
  Future<bool> index(String ref, String holder, String path,
      {List<String> also = const []}) async {
    final f = _follows.putIfAbsent(
        '$ref|', () => CollectionFollow(id: ref, holder: holder, indexOnly: true));
    f
      ..holder = holder
      ..archive = ref
      ..keepPath = path;
    await _save();
    return keepNow(f.key, also: also);
  }

  Future<void> unfollow(String key) async {
    final f = _follows.remove(key);
    _listOwed.remove(key);
    _doorTries.remove(key);
    _doorTimers.remove(key)?.cancel();
    await _save();
    // Lists drawn from the follows hear it (the shelf's "list" event): a
    // collection no longer followed stayed on the screen until a restart.
    if (f != null) _changes.add(f);
  }

  /// Torrent [key] was only looked at, and is wanted now.
  Future<void> want(String key) async {
    final f = _follows[key];
    if (f == null || !f.looked) return;
    f.lookedMs = 0;
    await _save();
    _changes.add(f);
  }

  /// Changes what a follow does with news.
  Future<void> setMode(String key, CollectionFetchMode mode) async {
    final f = _follows[key];
    if (f == null) return;
    f.mode = mode;
    await _save();
    _changes.add(f);
  }

  /// Follow [key] privately, or like everything else (XPRS.md 16.2).
  Future<void> setAlone(String key, bool alone) async {
    final f = _follows[key];
    if (f == null || f.alone == alone) return;
    f.alone = alone;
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

  /// The archivers this device leans on: asked about an X6 whose holder is
  /// not known yet (a test replaces it). With them hub1: a device that was
  /// just set up leans on none yet, and found no torrent for its first
  /// minutes.
  List<String> Function() archivers = () => {
        ...?PreferencesService.instanceSync?.xprsArchivers
            .take(whereAsks - 1),
        xprsPrimaryCallsign,
      }.toList();

  /// The catalog kept of a torrent followed here is up to date: what its
  /// follow downloads by itself is taken from it (the shelf).
  void Function(CollectionFollow f)? onCatalog;

  /// Where the catalog of a torrent followed here is kept (the shelf says;
  /// null on a host that only indexes).
  String? Function(String id)? catalogPath;

  /// How long the one asked for a torrent's list may be silent before the
  /// next is asked too: a person waits for it, an archive's index does not.
  static Duration nextAfter = const Duration(seconds: 2);
  static Duration nextAfterIndex = const Duration(seconds: 12);

  /// How long the others may still take to have more, once one of them has as
  /// much of the list as is here.
  static Duration lastWord = const Duration(seconds: 3);

  /// How long after a question nobody could answer it is asked again: a
  /// torrent just shared reaches the archives a little later.
  static List<Duration> whereAgain = const [
    Duration(seconds: 20),
    Duration(minutes: 1),
    Duration(minutes: 3),
    Duration(minutes: 10),
  ];
  final Map<String, int> _whereTries = {};
  final Map<String, Timer> _whereTimers = {};

  /// Asks again where [f] is, a few times, while nobody named a holder.
  void _whereLater(CollectionFollow f) {
    final n = _whereTries[f.key] ?? 0;
    if (n >= whereAgain.length || _whereTimers.containsKey(f.key)) return;
    _whereTries[f.key] = n + 1;
    _whereTimers[f.key] = Timer(whereAgain[n], () {
      _whereTimers.remove(f.key);
      final now = _follows[f.key];
      if (now != null && now.root == null && !now.private) {
        unawaited(askNow(f.key));
      }
    });
  }

  /// Asks for news of [key] and waits until its list is read, when there is more.
  Future<void> freshList(String key) async {
    if (!await askNow(key)) return;
    await _reading[key];
  }

  /// Asks the holder of [key] what changed since the newest change seen.
  /// No holder known (a link names only the X6): an archiver is asked, and
  /// its `404 m:try <holder>` (the X6's own `t:mailbox hold:`) names it.
  Future<bool> askNow(String key) async {
    final f = _follows[key];
    final me = self();
    if (f == null || me.isEmpty || f.indexOnly) return false;
    final now = DateTime.now();
    final ts = _ts(now);
    if (f.holder.isEmpty) return _askWhere(f, me, ts, now);
    if (f.keepPath != null && !f.private && !f.unsure) unawaited(catalogNow(f));
    if (f.private || f.unsure || f.knocking) {
      final wasUnsure = f.unsure || f.knocking;
      final door = await _askDoor(f, ts, now);
      // Settled private, or private all along: the door was the ask. Refused
      // (now open) or not reached while unsettled: the open lanes too.
      if (f.private || !wasUnsure) return door;
    }
    // Asked by its X6, as a group's traffic is (plan-collections §2b.5); a
    // followed folder is kept from the answer here.
    final p = XprsPacket.of({
      't': 'command', 'f': me, 'd': f.holder, 'ts': ts, 'cmd': 'history', 'only': f.id,
      'since': f.seen,
    });
    if (!p.fits) {
      LogService.instance.add('collections: the ask for ${f.prefix} does not fit a packet');
      return false;
    }
    final id = xprsIdentifier(p);
    _pending[id] = _Ask(key, ts);
    if (_pending.length > 64) _pending.remove(_pending.keys.first);
    f.askedMs = now.millisecondsSinceEpoch;
    final send = sendOverride ?? XprsPublisher.instance.publishWire;
    await send(p.encode());
    // A one-shot deadline: no answer, and another holder was named with
    // this one, so the next is asked (each once a round).
    if (f.alt.isNotEmpty) Timer(answerWithin, () => _noAnswer(id, key));
    return true;
  }

  /// The catalog of torrent [f], read by the torrent's own key from whoever
  /// holds it (its holders, an archive that keeps it to index them): the
  /// key names it on the files lane as a hash names a file, so nobody is
  /// sent a question and nobody needs to know where to answer. What comes
  /// is checked against that key.
  Future<bool> catalogNow(CollectionFollow f) async {
    if (f.keepPath == null || f.private || f.indexOnly) return false;
    if (f.root == null) _whereLater(f);
    final arch = archivers().map((a) => a.trim()).where((a) => a.isNotEmpty).toList();
    if (f.admin == null) {
      // Heard on some lane before: the key this device knows the X6 by. That
      // is who was first here, not proof (the X6 is four characters of it);
      // an address with the whole key does not come this way ([pinned]). The
      // signed packet, for whoever asks this device later, still comes.
      final known = RnsService.instance.pubkeyForCallsign(f.id);
      if (known != null && known.length == 64 && collectionCallsignOf(known) == f.id) {
        f.admin = known;
        unawaited((learnKey ?? _learnKey)(f.id, arch.isEmpty ? '' : arch.first));
      }
    }
    if (f.admin == null) {
      // Its `t:identity`, from an archive: signed, and of a key the X6 can
      // come from ([_onIdentity]). Whose torrent was MEANT only the
      // whole address says.
      // It may also come with the answer that named the holder, sooner.
      final came = _keyCame[f.id] ??= Completer<void>();
      await Future.any([
        (learnKey ?? _learnKey)(f.id, arch.isEmpty ? '' : arch.first),
        came.future,
      ]);
    }
    final admin = f.admin;
    if (admin == null) return false;
    f.archive ??= xprsFileRefOf(admin, 'zx');
    // Its holders are looked for while the archives are asked: one that is
    // hard to find does not keep the others waiting.
    await Future.wait([
      for (final h in <String>{f.holder, ...f.alt})
        if (h.isNotEmpty) (reachHolder ?? _reachHolder)(h, arch.isEmpty ? '' : arch.first)
    ]).timeout(const Duration(seconds: 3), onTimeout: () => const []);
    // Being read already, perhaps from somebody who does not answer and since
    // before there was something new: after that one, once more, or with the
    // one that began meanwhile. It counted as a no, and `xprs get` told a
    // person that nothing had changed (2026-12-29).
    await _reading[f.key];
    final ok = await (_reading[f.key] ?? keepNow(f.key, also: arch.take(whereAsks).toList()));
    if (ok) {
      _whereTimers.remove(f.key)?.cancel();
      _whereTries.remove(f.key);
    }
    return ok;
  }

  /// Fetches the key of torrent [x6] (a test replaces it).
  Future<void> Function(String x6, String from)? learnKey;

  /// Those waiting for the key of a torrent, by its X6.
  final Map<String, Completer<void>> _keyCame = {};

  static Future<void> _learnKey(String x6, String from) =>
      RnsService.instance.isUp
          ? XprsFetch.instance.requestKeys(x6, reason: 'a torrent followed', first: [
              if (from.isNotEmpty) from,
              // Who holds it has its key for sure; the other archives may be
              // asleep, forty seconds each.
              for (final f in instance.follows)
                if (f.id == x6 && f.holder.isNotEmpty) f.holder,
            ])
          : Future<void>.value();

  /// Every holder named for [f] is asked at once, the first time: each says
  /// the same (the X6's own signature decides), and one of them asleep
  /// cost a minute and a half before the next was tried.
  Future<void> _askHolders(CollectionFollow f) async {
    final me = self();
    if (me.isEmpty) return;
    final ts = _ts(DateTime.now());
    f.askedMs = DateTime.now().millisecondsSinceEpoch;
    final send = sendOverride ?? XprsPublisher.instance.publishWire;
    final by = <String>[...archivers()];
    // A private one is asked at the door alone, holder by holder: an open
    // question is answered "not here", with somebody else to try.
    if (f.private) {
      final all = {f.holder, ...f.alt};
      for (final h in all) {
        await (reachHolder ?? _reachHolder)(h, by.isEmpty ? '' : by.first);
        f.holder = h;
        if (await askNow(f.key) && f.check != 'closed') return;
      }
      f.holder = all.first;
      return;
    }
    await Future.wait([
      for (final h in <String>{f.holder, ...f.alt})
        () async {
          // Named by an archive and never met: its identity first, then the
          // way to it.
          await (reachHolder ?? _reachHolder)(h, by.isEmpty ? '' : by.first);
          final p = XprsPacket.of({
            't': 'command', 'f': me, 'd': h, 'ts': ts, 'cmd': 'history', 'only': f.id,
          });
          _pending[xprsIdentifier(p)] = _Ask(f.key, ts);
          if (_pending.length > 64) _pending.remove(_pending.keys.first);
          await send(p.encode());
        }()
    ]);
  }

  /// Makes a holder reachable for a message (a test replaces it).
  Future<void> Function(String call, String namedBy)? reachHolder;
  static Future<void> _reachHolder(String call, String namedBy) async {
    final rns = RnsService.instance;
    if (!rns.isUp) return;
    if (rns.lxmfDestForCallsign(call).isEmpty) {
      await XprsFetch.instance.requestKeys(call,
          reason: 'holder of a torrent', first: [if (namedBy.isNotEmpty) namedBy]);
    }
    await rns.awaitReachable(call, const Duration(seconds: 15));
  }

  /// How long a holder has to answer an ask before the next one named with
  /// it is asked instead.
  Duration answerWithin = const Duration(seconds: 90);

  /// Holders tried in a row without an answer, per follow; cleared by any
  /// answer.
  final Map<String, int> _turns = {};

  void _noAnswer(String id, String key) {
    if (_pending.remove(id) == null) return; // answered
    final f = _follows[key];
    if (f == null || f.alt.isEmpty) return;
    final n = _turns[key] ?? 0;
    if (n >= f.alt.length) {
      _turns.remove(key); // a whole round unanswered: the cadence asks again
      return;
    }
    _turns[key] = n + 1;
    final was = f.holder;
    f.holder = f.alt.removeAt(0);
    f.alt.add(was);
    LogService.instance.add('collections: ${f.id}: $was did not answer; asking ${f.holder}');
    unawaited(_save());
    _changes.add(f);
    unawaited(askNow(key));
  }

  /// The archivers asked where something is while there was no path to
  /// them, with the follows that asked. The question left with nowhere to
  /// go, so it is put again as soon as there is ([_whenReached]), not after
  /// [whereAgain]: the first torrent of a run waited 20 s for that.
  final Map<String, Set<String>> _unreached = {};

  /// Can [call] be reached now, and wait until it can (tests replace them).
  bool Function(String call) reachable =
      (c) => RnsService.instance.reachableByCallsign(c);
  Future<bool> Function(String call) untilReachable =
      (c) => RnsService.instance.awaitReachable(c, const Duration(minutes: 1));

  void _whenReached(String call) {
    if (!_unreached.containsKey(call)) return;
    unawaited(untilReachable(call).then((ok) {
      if (!ok) return; // no address yet: its announce comes back here
      for (final key in _unreached.remove(call) ?? const <String>{}) {
        if (_follows[key]?.holder.isEmpty ?? false) unawaited(askNow(key));
      }
    }, onError: (_) {}));
  }

  /// Where is [f]? `cmd:history only:<X6>` to up to [whereAsks] of the
  /// archivers at once (a board among them cannot answer for an X6, and
  /// any of them may not know it yet), each read like any ask; the first
  /// answer that names a holder sets it ([_onResult]), the others find it
  /// set.
  Future<bool> _askWhere(CollectionFollow f, String me, String ts, DateTime now) async {
    final at = archivers()
        .map((a) => a.trim())
        .where((a) => a.isNotEmpty && a.split('-').first.toUpperCase() != me.split('-').first.toUpperCase())
        .take(whereAsks).toList();
    _whereLater(f);
    if (at.isEmpty) {
      LogService.instance.add('collections: no archiver to ask where ${f.id} is');
      return false;
    }
    f.askedMs = now.millisecondsSinceEpoch;
    final send = sendOverride ?? XprsPublisher.instance.publishWire;
    for (final a in at) {
      final p = XprsPacket.of({'t': 'command', 'f': me, 'd': a, 'ts': ts, 'cmd': 'history', 'only': f.id});
      _pending[xprsIdentifier(p)] = _Ask(f.key, ts, where: true);
      if (_pending.length > 64) _pending.remove(_pending.keys.first);
      await send(p.encode());
      final c = a.split('-').first.toUpperCase();
      if (!reachable(c)) {
        final first = !_unreached.containsKey(c);
        (_unreached[c] ??= {}).add(f.key);
        if (first) _whenReached(c);
      }
    }
    return true;
  }

  /// How many archivers are asked at once where an X6 is.
  static int whereAsks = 3;

  /// A private collection's ask: through its holder's door, signed by this
  /// profile; the answer comes back on the same link and is read as the
  /// open lanes' answer would be.
  Future<bool> _askDoor(CollectionFollow f, String ts, DateTime now) async {
    f.askedMs = now.millisecondsSinceEpoch;
    var lines = await (doorHistoryOverride ?? CollectionDoor.history)(f.holder, f.id, f.seen);
    // The owner is away: a moderator has the list too, for who is in it.
    if (lines == null || lines.isEmpty && f.private) {
      for (final a in f.alt.toList()) {
        final l = await (doorHistoryOverride ?? CollectionDoor.history)(a, f.id, f.seen);
        if (l == null || l.isEmpty) continue;
        lines = l;
        f.alt
          ..remove(a)
          ..add(f.holder);
        f.holder = a;
        break;
      }
    }
    if (lines == null) {
      LogService.instance.add('collections: ${f.id} at ${f.holder}: door not reached');
      _doorLater(f);
      return false;
    }
    _doorReached(f);
    if (lines.isEmpty && (f.unsure || f.knocking)) {
      // An open one, or a private one this person is not on the list of: the
      // door says the same to both. Asked on the open lanes too.
      if (!f.refused || f.check != 'closed') _changes.add(f);
      f
        ..unsure = false
        ..refused = true
        ..check = 'closed';
      unawaited(_save());
      return false;
    }
    if (f.unsure || f.knocking) {
      f
        ..unsure = false
        ..refused = false
        ..private = true;
      unawaited(_save());
    }
    if (lines.isEmpty) {
      LogService.instance.add('collections: ${f.id} at ${f.holder}: not let in');
      if (f.check != 'closed') {
        f.check = 'closed';
        _changes.add(f);
        unawaited(_save());
      }
      return true;
    }
    if (f.check == 'closed') f.check = null;
    final id = 'door:${f.key}:$ts';
    _pending[id] = _Ask(f.key, ts);
    for (final p in lines) {
      if (p.type == 'identity') {
        _onIdentity(p);
      } else {
        _onHeard(XprsPacket.of({for (final e in p.fields) e.key: e.value, 'r': id}));
      }
    }
    // Its list may be asked for on the open lanes just now, where nobody has it:
    // it is read at the door as soon as that is over.
    final open = _reading[f.key];
    _onResult(XprsPacket.of({'t': 'result', 'r': id, 'code': '200'}));
    if (open != null) unawaited(open.whenComplete(() => keepNow(f.key)));
    return true;
  }

  /// Private follows whose signed list was not read to its end: read at the next
  /// answer of the door, also when that one says nothing new.
  final Set<String> _listOwed = {};
  final Map<String, Timer> _doorTimers = {};
  final Map<String, int> _doorTries = {};

  /// Nobody was at the door of [f], or its list broke off: asked again after one, two,
  /// four and eight minutes, then when somebody can be reached again.
  void _doorLater(CollectionFollow f) {
    _doorTimers.remove(f.key)?.cancel();
    final tries = _doorTries[f.key] ?? 0;
    if (tries > 3 || _follows[f.key] != f) return;
    _doorTries[f.key] = tries + 1;
    _doorTimers[f.key] = Timer(Duration(minutes: 1 << tries), () {
      if (_follows[f.key] == f) unawaited(askNow(f.key));
    });
  }

  /// Its door answered. The tries count on while its list is not here.
  void _doorReached(CollectionFollow f) {
    _doorTimers.remove(f.key)?.cancel();
    if (f.root != null && !_listOwed.contains(f.key)) _doorTries.remove(f.key);
  }

  /// Test seam: a private collection's door, as [CollectionDoor.history].
  Future<List<XprsPacket>?> Function(String holder, String x6, String? since)?
      doorHistoryOverride;

  /// Reads a range of a private collection's [ref] at [holder]'s door.
  Future<(Uint8List, int)?> _doorRange(String holder, String ref, int offset, int length) =>
      CollectionDoor.range(holder, ref, offset, length);

  /// Where [f]'s bytes are read: a private collection's door, or the open
  /// lanes (a test's own).
  Future<(Uint8List, int)?> Function(String, String, int, int) _reader(CollectionFollow f) {
    final read = rangeOverride ?? (f.private ? _doorRange : _visitRange);
    // What arrives counts as received (CollectionStats).
    return (holder, ref, offset, length) async {
      final r = await read(holder, ref, offset, length);
      if (r != null) CollectionStats.instance.receivedBytes(r.$1.length);
      return r;
    };
  }

  /// Somebody can be reached again, or the slow cadence came round: the host's
  /// own torrents ask their archives what was sent to them (XprsCollectionShelf).
  void Function()? askOwn;

  void _askReachable() {
    final now = DateTime.now().millisecondsSinceEpoch;
    askOwn?.call();
    final cut = now - reachRetry.inMilliseconds;
    for (final f in _follows.values) {
      if (f.askedMs < cut && _asks(f, now)) unawaited(askNow(f.key));
    }
  }

  /// One that is only looked at is asked for while somebody may still wait
  /// for its list, and not by itself after that.
  static bool _asks(CollectionFollow f, int now) =>
      !f.looked || now - f.lookedMs < const Duration(minutes: 10).inMilliseconds;

  void _tick() {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _tickAt < 60000) return;
    _tickAt = now;
    askOwn?.call();
    final cut = now - cadence.inMilliseconds;
    for (final f in _follows.values) {
      if (f.askedMs < cut && _asks(f, now)) unawaited(askNow(f.key));
    }
  }

  /// An owner who lets somebody in tells them so in a private message. What it
  /// says is theirs to read; that one came is reason to knock again.
  void _messageCame(XprsPacket p) {
    if ((p['d'] ?? '').isEmpty || p['d']!.startsWith('X5')) return;
    final cut = DateTime.now().millisecondsSinceEpoch - 2000;
    for (final f in _follows.values.toList()) {
      if ((f.knocking || (f.private && f.check == 'closed')) && f.askedMs < cut) {
        unawaited(askNow(f.key));
      }
    }
  }

  void _onHeard(XprsPacket p) {
    if (p.type == 'identity') return _onIdentity(p);
    if (p.type == 'message') return _messageCame(p);
    if (p.type != 'file') return;
    final ask = _pending[p['r'] ?? ''];
    if (ask == null) return;
    final f = _follows[ask.key];
    final ref = p['file'], path = p['m'];
    if (f == null || ref == null || path == null) return;
    // The archive itself (its ref, read by range, and its name), not news.
    if ((p['tag'] ?? '').split(',').contains('collection')) {
      final name = path.trim();
      var changed = false;
      if (f.archive != ref) {
        f.archive = ref;
        changed = true;
      }
      _whereTimers.remove(f.key)?.cancel();
      _whereTries.remove(f.key);
      // Whoever answers holds it: the first of several asked at once.
      final by = (p['f'] ?? '').split('-').first.toUpperCase();
      if (by.isNotEmpty && by != f.holder && f.alt.contains(by) && f.seen == null) {
        f.alt
          ..remove(by)
          ..add(f.holder);
        f.holder = by;
        changed = true;
      }
      if (f.name.isEmpty && name.isNotEmpty) {
        f.name = name;
        changed = true;
      }
      if (changed) {
        _changes.add(f);
        unawaited(_save());
      }
      return;
    }
    if (f.prefix.isNotEmpty && !path.startsWith(f.prefix)) return;
    final ts = p['ts'] ?? '';
    if (ask.newest == null || ts.compareTo(ask.newest!) > 0) ask.newest = ts;
    f.news.removeWhere((n) => n.path == path);
    final n = CollectionNews(
        ref: ref, size: int.tryParse(p['size'] ?? '') ?? 0, path: path, ts: ts);
    f.news.add(n);
    if (f.news.length > newsMax) f.news.removeAt(0);
    ask.got.add(n);
    _changes.add(f);
  }

  /// A collection's own `t:identity`: its key, checked to produce its `X6`
  /// and to sign the packet, and its name. The key never changes for an
  /// `X6` (the callsign derives from it), so a second one is ignored.
  void _onIdentity(XprsPacket p) {
    final who = (p['f'] ?? '').toUpperCase();
    if (!who.startsWith('X6')) return;
    final mine = [for (final f in _follows.values) if (f.id == who) f];
    if (mine.isEmpty) return;
    final k = p['k'] ?? '';
    String hex;
    try {
      hex = k.startsWith('npub') ? NostrCrypto.decodeNpub(k) : k;
    } catch (_) {
      return;
    }
    if (hex.length != 64 || collectionCallsignOf(hex) != who) return;
    if (xprsVerify(p, _bytes(hex)) != XprsSigState.verified) return;
    final nick = (p['nick'] ?? '').replaceAll('_', ' ').trim();
    for (final f in mine) {
      if (f.admin != null && f.admin != hex) {
        if (f.rival == null) {
          f.rival = hex;
          LogService.instance.add('collections: ${f.id}: a second key signs as this'
              '${f.pinned ? '; the address named the other one' : ''}');
          _changes.add(f);
        }
        continue;
      }
      f
        ..admin = hex
        ..identity = p.encode();
      if (nick.isNotEmpty) f.name = nick;
      _changes.add(f);
    }
    _keyCame.remove(who)?.complete();
    unawaited(_save());
  }

  void _onResult(XprsPacket p) {
    final r = p['r'] ?? '';
    final ask = _pending[r];
    if (ask == null) return;
    final code = int.tryParse(p['code'] ?? '') ?? 0;
    if (code == 202) return; // a page follows
    // "Not here" without a name closes nothing when the question was where
    // it is: the same station may still say who has it (a station before
    // 2026-12-27 answers a line twice, the empty 404 first).
    if (ask.where && code == 404 && xprsTryCallsigns(p['m']).isEmpty) return;
    _pending.remove(r);
    _turns.remove(ask.key);
    final f = _follows[ask.key];
    if (f == null) return;
    // Not there: who to ask instead (12.9, the X6's own `hold:` first). A
    // holder found, or moved, is asked at once.
    final tries = code == 404 ? xprsTryCallsigns(p['m']) : const <String>[];
    // An X6 names its device and then its archives (10.11). The holder this
    // follow has is still one of them: it did not move, and the others are
    // whom to ask beside it.
    final here = f.holder.split('-').first.toUpperCase();
    final still = here.isNotEmpty && tries.any((t) => t.split('-').first.toUpperCase() == here);
    if (still) {
      f.alt
        ..clear()
        ..addAll({
          for (final t in tries)
            if (t.split('-').first.toUpperCase() != here) t.split('-').first.toUpperCase()
        });
    }
    final next = still
        ? null
        : tries.where((t) => t.toUpperCase() != f.holder.toUpperCase()).firstOrNull;
    // Another archiver named it first: nothing more to do with this one.
    if (ask.where && f.holder.isNotEmpty) return;
    if (next != null) {
      f.holder = next.split('-').first.toUpperCase();
      f.alt
        ..clear()
        ..addAll({
          for (final t in tries)
            if (t.split('-').first.toUpperCase() != f.holder) t.split('-').first.toUpperCase()
        });
      LogService.instance.add('collections: ${f.id} is held by ${f.holder}');
      unawaited(_save());
      _changes.add(f);
      if (ask.where) unawaited(catalogNow(f));
      unawaited(ask.where ? _askHolders(f) : askNow(f.key));
      return;
    }
    if (ask.where) return;
    if (code == 200 || code == 206) {
      if (ask.newest != null) f.seen = ask.newest;
    } else if (code == 404 && f.seen == null) {
      // Nothing under it yet: the next ask starts from when this one was.
      f.seen = ask.atTs;
    }
    unawaited(_save());
    if (code == 206) unawaited(askNow(f.key));
    if (f.keepPath != null &&
        (ask.got.isNotEmpty || code == 404 || f.private && (f.root == null || _listOwed.contains(f.key)))) {
      unawaited(keepNow(f.key));
    }
    if (!f.keepFiles && ask.got.isNotEmpty) {
      unawaited(_checkThenFetch(f, ask.got));
    }
  }

  final Set<String> _keeping = {};

  /// The lists being read now, by their follow: what [keepNow] will answer.
  final Map<String, Future<bool>> _reading = {};

  /// A keeper's step: fetch what the holder has past this copy's end into
  /// `<copy>.tail` (resumed after a break), check the admin's signatures
  /// and the data of the new versions from the last trusted seal (the copy
  /// and the tail read as one file, off the UI isolate), then append it.
  /// Serving the copy follows by itself (XprsCollectionBook.versions).
  /// True when the copy is as long as the holder's.
  ///
  /// [also]: other stations to read the catalog from, in order, when the
  /// holder is not reached (an archiver's index copy; what they send is
  /// checked like the holder's).
  Future<bool> keepNow(String key, {List<String> also = const []}) {
    if (_keeping.contains(key)) return Future.value(false);
    final r = _keepOnce(key, also);
    if (_keeping.contains(key)) {
      _reading[key] = r;
      unawaited(r.whenComplete(() {
        if (identical(_reading[key], r)) _reading.remove(key);
      }));
    }
    return r;
  }

  Future<bool> _keepOnce(String key, List<String> also) async {
    final f = _follows[key];
    final path = f?.keepPath;
    final ref = f?.archive;
    if (f == null ||
        path == null ||
        ref == null ||
        (f.admin == null && !f.indexOnly) ||
        !_keeping.add(key)) {
      return false;
    }
    final read = _reader(f);
    if (f.private) _listOwed.add(key);
    try {
      final local = File(path);
      final have = await local.exists() ? await local.length() : 0;
      // The holder first; then whoever else keeps the catalog, the first
      // that has more of it than this copy.
      final from = <String>[f.holder, ...f.alt];
      for (final c in f.private ? const <String>[] : also) {
        final b = c.split('-').first.trim().toUpperCase();
        if (b.isNotEmpty && !from.contains(b)) from.add(b);
      }
      // In turn, the next one after a "no" or a short silence, until one has
      // more of it than this copy. Waiting for each to give up, a holder that
      // was hard to reach kept the list away for minutes that an archive
      // beside it had at hand (2026-12-28); all at once, every archive would
      // ask the phone whose torrent it is. Who has it as long as here is an
      // answer when nobody has more.
      String? src;
      var size = 0;
      final more = Completer<void>(), some = Completer<void>();
      Future<void> askOne(String c) async {
        final head = await read(c, ref, 0, 1);
        if (head == null) {
          final why =
              rangeOverride == null ? StationVisits.instance.faultOf(c) : '';
          LogService.instance.add('collections: $c not reached for ${f.id}'
              '${why.isEmpty ? '' : ' ($why)'}');
          return;
        }
        // A list has its signed first version: nothing is no list. Taken
        // for one, "as long as the copy here" (nothing too) ended the
        // search on a phone that had just followed a torrent (2026-12-27).
        if (head.$2 <= 0) {
          LogService.instance
              .add('collections: $c answered with an empty ${f.id}');
          return;
        }
        if (head.$2 < have) {
          LogService.instance
              .add('collections: $c has less of ${f.id} than kept here');
          return;
        }
        if (more.isCompleted) {
          // Another one is being read: this one has newer.
          if (head.$2 > size) {
            _keeping.contains(key)
                ? _keepAgain.add(key)
                : unawaited(keepNow(key));
          }
          return;
        }
        // The holder itself before others that have the same.
        if (src == null || head.$2 > size || c == f.holder) {
          src = c;
          size = head.$2;
        }
        if (size > have) {
          more.complete();
        } else if (!some.isCompleted) {
          some.complete();
        }
      }

      final asked = <Future<void>>[];
      for (final c in from) {
        final one = askOne(c).catchError((Object e) {
          LogService.instance.add('collections: $c for ${f.id}: $e');
        });
        asked.add(one);
        await Future.any([more.future, one])
            .timeout(f.indexOnly ? nextAfterIndex : nextAfter, onTimeout: () {});
        if (more.isCompleted) break;
      }
      // Somebody has as much as this copy: the others get a moment to have
      // more. One that has, and answers later, is read after this (above). An
      // archive that was gone kept the answer of the holder itself waiting for
      // 40 s (2026-12-29).
      await Future.any([
        more.future,
        Future.wait(asked),
        some.future.then((_) => Future<void>.delayed(lastWord)),
      ]);
      if (!more.isCompleted) more.complete();
      final by = src;
      if (by == null) {
        LogService.instance.add('collections: ${f.id} not read from '
            '${from.length} station${from.length == 1 ? '' : 's'}; asked again later');
        return false;
      }
      if (by != f.holder) {
        LogService.instance.add('collections: ${f.id} read from $by, '
            'which answered before ${f.holder}');
      }
      if (size == have) {
        _listOwed.remove(key);
        if (!f.indexOnly) onCatalog?.call(f);
        return true;
      }
      final tail = File('$path.tail');
      var at = have + (await tail.exists() ? await tail.length() : 0);
      if (at > size) {
        await tail.delete();
        at = have;
      }
      final sink = tail.openWrite(mode: FileMode.append);
      try {
        while (at < size) {
          final n = size - at < (1 << 20) ? size - at : 1 << 20;
          final r = await read(by, ref, at, n);
          if (r == null || r.$1.isEmpty) return false; // resumed next time
          sink.add(r.$1);
          at += r.$1.length;
        }
      } finally {
        await sink.close();
      }
      final checked = await offThread(_checkTail,
          (path: path, have: have, size: size, root: have > 0 ? f.root : null));
      if (checked == null) {
        await tail.delete();
        f.check = 'broken';
        await _save();
        _changes.add(f);
        LogService.instance.add('collections: the new versions of ${f.id} from $by '
            'do not check; not kept');
        return false;
      }
      // An index copy learns its admin from version 1, which its ref
      // proves (the first copy is checked against the id).
      if (f.indexOnly && f.admin == null && have == 0) f.admin = checked.$2;
      if (checked.$2 != f.admin) {
        await tail.delete();
        LogService.instance.add('collections: $by sent an archive ${f.id} does not sign');
        return false;
      }
      final out = local.openWrite(mode: FileMode.append);
      await out.addStream(tail.openRead());
      await out.close();
      await tail.delete();
      f
        ..root = checked.$1
        ..check = 'ok';
      _listOwed.remove(key);
      await _save();
      _changes.add(f);
      await CollectionBookPool.instance.use(path, (b) => b.reload());
      if (!f.indexOnly) onCatalog?.call(f);
      return true;
    } catch (e) {
      LogService.instance.add('collections: keeping ${f.id}: $e');
      return false;
    } finally {
      _keeping.remove(key);
      if (_listOwed.contains(key)) _doorLater(f);
      // Its holder came back while this one was reading elsewhere: once
      // more, now that the holder is a link away.
      if (_keepAgain.remove(key)) unawaited(keepNow(key));
    }
  }

  /// Keeps whose holder came back while they were running ([_holderBack]).
  final Set<String> _keepAgain = {};

  /// In a worker: the copy's [have] bytes and the tail after them, checked
  /// as one file of [size] bytes from the trusted [root] (from the start
  /// when null), data included. (newest seal root hex, collection id) or
  /// null when it does not check.
  static (String, String)? _checkTail(
      ({String path, int have, int size, String? root}) a) {
    final local = a.have > 0 ? File(a.path).openSync() : null;
    final tail = File('${a.path}.tail').openSync();
    try {
      Uint8List readAt(int off, int len) {
        final out = Uint8List(len);
        var got = 0;
        while (got < len) {
          final at = off + got;
          final RandomAccessFile f;
          final int n;
          if (at < a.have) {
            f = local!;
            f.setPositionSync(at);
            n = (a.have - at) < (len - got) ? a.have - at : len - got;
          } else {
            f = tail;
            f.setPositionSync(at - a.have);
            n = len - got;
          }
          final b = f.readSync(n);
          if (b.isEmpty) throw StateError('short read at $at');
          out.setRange(got, got + b.length, b);
          got += b.length;
        }
        return out;
      }

      final r = zxCheckSealsAt(readAt, a.size,
          trustedRoot: a.root == null ? null : _bytes(a.root!), full: true);
      final newest = r.newestValid;
      if (newest == null) return null;
      // Its admin: the key every version answers to (the X6's).
      final admin = newest.policy?.admin;
      return (_hex(newest.seal!.root), admin == null ? '' : _hex(admin));
    } on Object {
      return null;
    } finally {
      local?.closeSync();
      tail.closeSync();
    }
  }

  /// Checks the admin's signatures on the versions since the last checked
  /// one (zxCheckSealsRemote: a few small reads of the collection file, no
  /// data), then fetches the news when the follow's switch says so. A
  /// version not signed by the admin or a maintainer stops automatic
  /// fetching for this follow and says so.
  Future<void> _checkThenFetch(CollectionFollow f, List<CollectionNews> got) async {
    final ok = await _check(f);
    if (ok == false) {
      LogService.instance.add('collections: ${f.id} at ${f.holder}: a version is not '
          'signed by its admin or a maintainer; nothing fetched');
      return;
    }
    if (f.mode == CollectionFetchMode.notify) return;
    // Taken from the catalog once it is here ([onCatalog]).
    if (onCatalog != null && f.keepPath != null && !f.private) return;
    for (final n in got) {
      await _fetch(n, f);
    }
  }

  /// True: every version since the last checked is signed. False: one is
  /// not. Null: the holder did not answer the reads (checked next time).
  Future<bool?> _check(CollectionFollow f) async {
    final read = _reader(f);
    final ref = f.archive, admin = f.admin;
    if (ref == null || admin == null) return null; // the X6 not heard yet
    int? size;
    var src = f.holder;
    Future<Uint8List> fetch(int off, int len) async {
      final r = await read(src, ref, off, len);
      if (r == null) throw StateError('no response from $src');
      size ??= r.$2;
      return r.$1;
    }

    try {
      // The holder first, then the others named with it, the first that
      // answers (they hold the same bytes, checked by the same seals).
      (Uint8List, int)? head;
      for (final c in [f.holder, ...f.alt]) {
        head = await read(c, ref, 0, 1);
        if (head != null) {
          src = c;
          break;
        }
      }
      if (head == null) return null;
      size = head.$2;
      final seals = await zxCheckSealsRemote(fetch, size!,
          trustedRoot: f.root == null ? null : _bytes(f.root!));
      final newest = seals.newestValid;
      final signer = newest?.policy?.admin;
      if (newest == null || signer == null || _hex(signer) != admin) {
        f.check = 'broken';
        await _save();
        _changes.add(f);
        return false;
      }
      f
        ..root = _hex(newest.seal!.root)
        ..check = 'ok';
      await _save();
      _changes.add(f);
      return true;
    } catch (e) {
      LogService.instance.add('collections: ${f.id} at ${f.holder} not checked: $e');
      return null;
    }
  }

  static Future<(Uint8List, int)?> _visitRange(
      String holder, String ref, int offset, int length) async {
    // Reticulum's files lane first: any device that holds the collection
    // serves its catalog there by range (XprsServedCollection), no web API
    // needed; a station's web API after it.
    final hash = xprsFileSha(ref);
    if (hash != null) {
      final r = await RnsService.instance
          .readRangeFromCallsign(holder, _bytes(hash), offset, length);
      if (r != null) return (r.bytes, r.size);
    }
    final v = await StationVisits.instance.to(holder);
    final r = await v?.call('GET', '${WebChatApi.filePath}$ref', const {}, null,
        {'Range': 'bytes=$offset-${offset + length - 1}'});
    final b = r?.bytes;
    if (r == null || b == null || (r.status != 206 && r.status != 200)) return null;
    final total = int.tryParse((r.headers['Content-Range'] ?? '').split('/').last) ??
        (r.status == 200 ? b.length : -1);
    if (total < 0) return null;
    return (r.status == 200 ? Uint8List.sublistView(b, offset, (offset + length).clamp(0, b.length)) : b, total);
  }

  static String _hex(Uint8List b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
  static Uint8List _bytes(String hex) => Uint8List.fromList(
      [for (var i = 0; i + 1 < hex.length; i += 2) int.parse(hex.substring(i, i + 2), radix: 16)]);

  Future<void> _fetch(CollectionNews n, CollectionFollow f) async {
    // A private collection's files come through its door when opened from
    // a kept copy; never fetched on the open lanes, where it is not served.
    if (f.private) return;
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
    if (ok) CollectionStats.instance.receivedBytes(n.size);
    if (!ok) LogService.instance.add('collections: ${n.path} not fetched yet');
  }

  Future<void> _load() async {
    final p = _path;
    if (p == null) return;
    try {
      final st = CollectionState.at(File(p).parent.path);
      await st.open();
      final j = await st.getOrImport('follows', p);
      final old = DateTime.now().subtract(CollectionFollow.lookedFor).millisecondsSinceEpoch;
      for (final x in (j is List ? j : const [])) {
        final c = CollectionFollow.fromJson(x);
        if (c != null && !(c.looked && c.lookedMs < old)) _follows[c.key] = c;
      }
    } catch (e) {
      LogService.instance.add('collections: follows not read: $e');
    }
  }

  Future<void> _saving = Future<void>.value();

  /// Kept after a change made from outside.
  Future<void> save() => _save();

  /// Writes the follows, one write after another.
  Future<void> _save() => _saving = _saving.then((_) => _write(), onError: (_) => _write());

  Future<void> _write() async {
    final p = _path;
    if (p == null) return;
    // In the collections' store (collection_state_io.dart), beside [p].
    final st = CollectionState.at(File(p).parent.path);
    await st.open();
    st.put('follows', [for (final x in _follows.values) x.toJson()]);
  }

  /// Stops listening (tests, a host closing).
  Future<void> stopForTest() async {
    await _saving;
    for (final s in _subs) {
      await s.cancel();
    }
    _subs.clear();
    CoreHost.keepAlive.removeTickListener(_tick);
    XprsIngest.heardListeners.remove(_onHeard);
    await TorrentChanges.instance.stop();
    _letGoOfKeys?.call();
    for (final t in _doorTimers.values) {
      t.cancel();
    }
    _doorTimers.clear();
    _doorTries.clear();
    _listOwed.clear();
    TorrentLog.instance.stop();
    _unreached.clear();
    _keyCame.clear();
    XprsIngest.resultListeners.remove(_onResult);
    _follows.clear();
    _pending.clear();
    for (final t in _whereTimers.values) {
      t.cancel();
    }
    _whereTimers.clear();
    _whereTries.clear();
    _started = false;
  }

  static String _ts(DateTime t) {
    final u = t.toUtc();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${u.year}-${two(u.month)}-${two(u.day)}_${two(u.hour)}:${two(u.minute)}:${two(u.second)}';
  }
}
