// Persistence for the Activity feed (the unified stream of incoming group/DM
// posts that the APRS wapp sends via ui.chat.append on the "activity" field).
// Mirrors GeoChatArchive: one zx store per wapp data dir, shared by the
// foreground page AND the background engine, so a post received while the app is
// closed (background service) still shows up when the user opens the Activity
// tab. Time-ordered (no geo query). App-agnostic — just stores rows.
//
// Works natively and in the dart2wasm web build (store_db).

import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart' show sha1;

import '../log_service.dart';
import '../../storage/store_db.dart';
import '../../storage/store_worker.dart';

import '../../profile/profile_storage.dart';
import '../../platform/fs.dart';

/// A post's short id: the first two bytes of sha1(`from|text`), as four hex
/// digits. The same id the wapps give a group message, so a post that comes
/// twice (live and from a backfill) is one row.
String activityMid(String from, String text) {
  final d = sha1.convert(utf8.encode('$from|$text')).bytes;
  const hx = '0123456789abcdef';
  return '${hx[d[0] >> 4]}${hx[d[0] & 15]}${hx[d[1] >> 4]}${hx[d[1] & 15]}';
}

class ActivityArchive {
  ActivityArchive._(this._dbPath);

  static final Map<String, ActivityArchive> _instances = {};
  static ActivityArchive forStorage(
    ProfileStorage dataDir, {
    String fileName = _fileName,
  }) => _instances.putIfAbsent(
    '${dataDir.basePath}/$fileName',
    () => ActivityArchive._(dataDir.getAbsolutePath(fileName)),
  );

  static const String _fileName = 'activity.zx';

  /// The store a feed moved to in 2026-10 (one wapp's, Status/Social), next
  /// to an `activity.zx` that was no longer written. Kept where it is: the
  /// file also holds its likes and bookmarks, and an encrypted store's key
  /// is tied to its path, so it cannot simply be renamed.
  static const String _movedFileName = 'social_all.zx';

  /// The feed archive of a wapp's data dir, for the page and the headless
  /// engine alike: the moved store when an earlier build left one, else
  /// `activity.zx`. Decided by what is on disk, never by which wapp it is.
  static Future<ActivityArchive> feedOf(ProfileStorage dataDir) async {
    var moved = false;
    try {
      moved = await dataDir.exists(_movedFileName);
    } catch (_) {}
    return forStorage(dataDir, fileName: moved ? _movedFileName : _fileName);
  }

  final String _dbPath;
  ZxSqlDb? _db;
  bool _failed = false;

  // ── Written on a thread of its own (docs/performance.md 8.60) ───────────
  //
  // What is put in here is written by a [StoreWorker], all that came in one
  // turn of the event loop in one commit, and only what is not held yet: the
  // isolate that draws reads the file and never waits for a write. [written]
  // says when a read answers differently. Without [offThread] (tests, the
  // web) every call writes at once, here.

  /// Set at start by the app.
  static bool offThread = false;

  /// The feed changed: a page that shows it reads it again. One event for
  /// one commit that changed something, none for one that did not.
  Stream<void> get written => _written.stream;
  final StreamController<void> _written = StreamController<void>.broadcast();

  bool _inWorker = false;
  String? _workerSecret;
  StoreWorker? _worker;
  final List<List<Object?>> _ops = [];
  bool _handing = false;
  Timer? _idle;

  /// Commits that changed something, for tests and the perf line.
  int commits = 0;

  static StoreWorkerTarget? _forWorker(String path, String? secret) {
    final a = ActivityArchive._(path)
      .._inWorker = true
      .._workerSecret = secret;
    return a._ensureDb() == null ? null : _FeedWriter(a);
  }

  void _do(List<Object?> op) {
    if (offThread && !_inWorker) {
      _ops.add(op);
      if (!_handing) {
        _handing = true;
        _running = Future.microtask(_hand);
      }
      return;
    }
    final db = _ensureDb();
    if (db == null) return;
    final changed = _apply(db, op);
    if (!db.inTransaction) _compactIfAsked(db);
    if (changed) _written.add(null);
  }

  Future<void> _hand() async {
    try {
      while (_ops.isNotEmpty) {
        final batch = List.of(_ops);
        _ops.clear();
        _idle?.cancel();
        if (!(_worker?.alive ?? false)) {
          String? secret;
          var open = true;
          try {
            secret = storeSecretFor(_dbPath);
          } on ProfileLockedException {
            open = false;
          }
          _worker = open
              ? await startStoreWorker(_dbPath, secret, _forWorker,
                  name: 'feed-store')
              : null;
        }
        final prot = protectedAuthors?.call().toList() ?? const <String>[];
        // Null: no worker, or it ended with the batch in hand. Every
        // operation may be done twice, so it is done here.
        final n = await _worker?.call('batch', [prot, batch]) ??
            _applyAll(batch, prot);
        if (n is int && n > 0) {
          commits++;
          _written.add(null);
        }
      }
    } catch (e) {
      LogService.instance.add('ActivityArchive: writing failed: $e');
    } finally {
      _handing = false;
      // Nothing to write for a minute: the thread ends, the next post starts
      // it again.
      if (_worker != null) {
        _idle = Timer(const Duration(minutes: 1), () {
          _worker?.close();
          _worker = null;
        });
      }
    }
  }

  /// Open the file, in a turn of its own: a page does this before it draws, or
  /// the first frame opens the store.
  Future<void> open() => Future(() {
        final w = Stopwatch()..start();
        _ensureDb();
        if (w.elapsedMilliseconds >= 30) {
          LogService.instance
              .add('perf: feed store opened in ${w.elapsedMilliseconds}ms');
        }
      });

  /// When all that was put in is written (tests).
  Future<void> settled() => _running ?? Future.value();
  Future<void>? _running;

  String get debugPath => _dbPath;

  /// Forget which posts were seen, as after a restart (tests).
  void debugForget() => _seenMids.clear();

  /// [ops] in one commit; how many changed something.
  int _applyAll(List<Object?> ops, List<String> protected) {
    final db = _ensureDb();
    if (db == null) return 0;
    if (_inWorker) protectedAuthors = protected.toSet;
    final n = db.transaction(() {
      var n = 0;
      for (final op in ops) {
        if (_apply(db, (op as List).cast<Object?>())) n++;
      }
      return n;
    });
    _compactIfAsked(db);
    return n;
  }

  /// A file is not rewritten in the middle of a commit: asked for in one
  /// (null: no; true: whatever its size), done after it.
  bool? _compact;
  void _compactIfAsked(ZxSqlDb db) {
    final force = _compact;
    if (force == null) return;
    _compact = null;
    try {
      db.maybeCompact(force: force);
    } catch (e) {
      LogService.instance.add('ActivityArchive: compaction failed: $e');
    }
  }

  /// One operation; whether it changed anything. A post, a like or a
  /// correction that is held already is looked up and not written: a commit
  /// that changes nothing still costs the file a megabyte a hundred.
  bool _apply(ZxSqlDb db, List<Object?> op) => switch (op[0]) {
        'add' => _addRow(db, (op[1] as Map).cast<String, Object?>()),
        'react' => _react(db, op[1] as String, op[2] as String,
            op[3] == true, op[4] == true),
        'revise' => _reviseRow(db, op[1] as String, op[2] as String,
            op[3] as String, op[4] as String, op[5] as int?),
        'author' => _enrich(db, op[1] as String, op[2] as String),
        'clear' => _clear(db),
        _ => false,
      };

  static const int _maxAgeMs = 183 * 24 * 60 * 60 * 1000; // 6 months
  static const int _maxRows = 200000; // firehose row ceiling
  static const int _maxBytes = 100 * 1024 * 1024; // firehose content ceiling
  bool _prunedThisSession = false;
  int _addsSincePrune = 0;

  /// Authors whose posts are never firehose-evicted — people the user follows
  /// or who follow the user (NOSTR web of trust). Injected by the host page;
  /// null means no exemptions (default APRS/chat behaviour is unchanged since
  /// its callsign authors never intersect this set).
  Set<String> Function()? protectedAuthors;

  // Short-window dedup (multi-hop/iGate repeats + fg/bg overlap) for mid-less
  // (APRS) posts.
  final Map<String, int> _recent = {};
  static const int _dedupWindowMs = 120000;

  // O(1) hot-path dedup for posts that carry a NOSTR event id (mid): the same
  // event from several relays is byte-identical, so we keep exactly one copy.
  final Set<String> _seenMids = {};

  ZxSqlDb? _ensureDb() {
    if (_failed) return null;
    final existing = _db;
    if (existing != null) return existing;
    try {
      final parent = fs.file(_dbPath).parent;
      if (!parent.existsSync()) parent.createSync(recursive: true);
      final db = _inWorker
          ? openStoreDbWithSecret(_dbPath, _workerSecret)
          : openStoreDb(_dbPath);
      db.execute('''
        CREATE TABLE IF NOT EXISTS activity(
          id        INTEGER PRIMARY KEY AUTOINCREMENT,
          t         INTEGER NOT NULL,
          dir       TEXT,
          from_call TEXT,
          text      TEXT,
          convo     TEXT,
          kind      TEXT,
          via       TEXT,
          meta      TEXT,
          lat       REAL,
          lon       REAL,
          time      TEXT,
          mid       TEXT,
          parent    TEXT,
          pop       INTEGER DEFAULT 0,
          source    TEXT DEFAULT '',
          batch     INTEGER DEFAULT 0,
          author_pubkey TEXT DEFAULT ''
        );
      ''');
      // mid: the post id (group-threading scheme) Like/Reply attach to.
      // parent: the post this one replies to ("" = a root). pop: 1 for a
      // "popular" post surfaced by the discovery feed (>= 2 likes), shown in
      // the All tab after the transient like count is lost on restart.
      db.execute('CREATE INDEX IF NOT EXISTS idx_activity_t ON activity(t);');
      db.execute(
        'CREATE INDEX IF NOT EXISTS idx_activity_source ON activity(source);',
      );
      db.execute(
        'CREATE INDEX IF NOT EXISTS idx_activity_mid ON activity(mid);',
      );
      db.execute(
        'CREATE INDEX IF NOT EXISTS idx_activity_parent ON activity(parent);',
      );
      db.execute(
        'CREATE INDEX IF NOT EXISTS idx_activity_author_pubkey '
        'ON activity(author_pubkey);',
      );
      // By author: the twin check in add(), byAuthor, counts per author.
      db.execute(
        'CREATE INDEX IF NOT EXISTS idx_activity_from ON activity(from_call, t);',
      );
      // A NOSTR event id (mid) is globally unique and byte-identical no matter
      // which relay served it, so a post must never be stored twice: a
      // partial UNIQUE index enforces it (INSERT OR IGNORE), and mid-less
      // APRS rows are unaffected. idx_activity_mid answers the lookups.
      db.execute(
        "CREATE UNIQUE INDEX IF NOT EXISTS idx_activity_mid_uniq "
        "ON activity(mid) WHERE mid IS NOT NULL AND mid != '';",
      );
      // Likes on a post id (mid). `mine` flags our own vote.
      db.execute('''
        CREATE TABLE IF NOT EXISTS activity_likes(
          mid   TEXT NOT NULL,
          liker TEXT NOT NULL,
          mine  INTEGER NOT NULL DEFAULT 0,
          PRIMARY KEY(mid, liker)
        );
      ''');
      // Locally-saved (bookmarked) posts, by mid, with the post JSON to render.
      db.execute('''
        CREATE TABLE IF NOT EXISTS activity_saved(
          mid  TEXT PRIMARY KEY,
          t    INTEGER NOT NULL,
          json TEXT NOT NULL
        );
      ''');
      _db = db;
      // A walk over the whole feed: the thread's, where there is one.
      if (_inWorker || !offThread) _mergeXprsCopies(db);
      return db;
    } catch (e) {
      _failed = true;
      LogService.instance.add('ActivityArchive: open failed for $_dbPath: $e');
      return null;
    }
  }

  /// The `kind` a row is kept under: XPRS.md 7.8's state of a post rides in it,
  /// so a corrected or withdrawn post comes back as one after a restart.
  static String _kindOf(Map raw) {
    if (raw['deleted'] == true) return 'msg:deleted';
    if (raw['edited'] == true) return 'msg:edited';
    return (raw['kind'] ?? 'msg').toString();
  }

  /// A post already held was corrected or withdrawn (XPRS.md 7.8): replace its
  /// words and state. The row stays, so replies keep their parent.
  ///
  /// [t]: when the correction was written; one older than the post is none.
  void revise(String mid, String text,
      {bool edited = false, bool deleted = false, String by = '', int? t}) {
    if (mid.isEmpty) return;
    _do([
      'revise', mid, deleted ? '' : text, //
      deleted ? 'msg:deleted' : (edited ? 'msg:edited' : 'msg'), by, t,
    ]);
  }

  bool _reviseRow(
      ZxSqlDb db, String mid, String text, String kind, String by, int? t) {
    try {
      final held = db.select(
          'SELECT t, text, kind, upper(from_call) f FROM activity WHERE mid = ? LIMIT 1',
          [mid]).firstOrNull;
      if (held == null || (by.isNotEmpty && held['f'] != by)) return false;
      if (held['text'] == text && held['kind'] == kind) return false;
      // A withdrawal is final (7.8.2), and a correction is the later one.
      if (held['kind'] == 'msg:deleted') return false;
      if (t != null && t <= (held['t'] as int)) return false;
      db.execute('UPDATE activity SET text = ?, kind = ? WHERE mid = ?',
          [text, kind, mid]);
      return true;
    } catch (e) {
      LogService.instance.add('ActivityArchive: revise failed: $e');
      return false;
    }
  }

  static final RegExp _xprsId = RegExp(r'^[0-9a-f]{6}$');

  /// Whether [mid] is an XPRS packet identifier (section 5: six hex), as
  /// opposed to a NOSTR event id (64 hex) or none.
  static bool isXprsMid(String mid) => _xprsId.hasMatch(mid);

  /// One XPRS post is one (author, ts) (XPRS.md 7.6 keys a set on `(f, ts)`),
  /// but it can reach the feed under several identifiers: the packet as sent,
  /// the same packet rebuilt from its parts, a copy heard again. Builds of the
  /// Status wapp before 0.5.7 drew each one, and they were kept here, so the
  /// post showed two or three times for good. Collapse each such group to one
  /// row: the withdrawn one when any copy was withdrawn (the author deleted
  /// the post), else the longest text (the parts joined with their spaces).
  /// Runs when the archive opens; a group is a handful of rows.
  void _mergeXprsCopies(ZxSqlDb db) {
    try {
      final groups = db.select(
        "SELECT from_call, t FROM activity WHERE length(mid) = 6 "
        "GROUP BY from_call, t HAVING COUNT(*) > 1 LIMIT 500",
      );
      if (groups.isEmpty) return;
      var dropped = 0;
      db.transaction(() {
        for (final g in groups) {
          final rows = db
              .select(
                "SELECT id, mid, kind, text FROM activity "
                "WHERE from_call = ? AND t = ? AND length(mid) = 6",
                [g['from_call'], g['t']],
              )
              .where((r) => isXprsMid((r['mid'] ?? '').toString()))
              .toList();
          if (rows.length < 2) continue;
          Map<String, Object?>? keep;
          for (final r in rows) {
            if ((r['kind'] ?? '') == 'msg:deleted') keep = r;
          }
          keep ??= rows.reduce((a, b) =>
              (b['text'] ?? '').toString().length >
                      (a['text'] ?? '').toString().length
                  ? b
                  : a);
          for (final r in rows) {
            if (r['id'] == keep['id']) continue;
            db.execute('DELETE FROM activity WHERE id = ?', [r['id']]);
            dropped++;
          }
        }
      });
      if (dropped > 0) {
        LogService.instance.add(
            'ActivityArchive: merged $dropped extra copies of XPRS posts');
      }
    } catch (e) {
      LogService.instance.add('ActivityArchive: merging copies failed: $e');
    }
  }

  /// Archive one activity message map (as sent in ui.chat.append on "activity").
  ///
  /// One the wapp calls `edited` or `deleted` (XPRS.md 7.8) changes the post
  /// held under that id, if its author wrote it; a corrected post that is not
  /// held is kept as it reads now, a withdrawn one is not. `held`: only a post
  /// that is here is corrected, by one written at `t`.
  void add(Map raw) {
    final text = (raw['text'] ?? '').toString();
    final id = (raw['mid'] ?? '').toString();
    if (id.isNotEmpty && (raw['deleted'] == true || raw['edited'] == true)) {
      revise(id, text,
          edited: raw['edited'] == true,
          deleted: raw['deleted'] == true,
          by: (raw['from'] ?? '').toString().toUpperCase(),
          t: raw['held'] == true ? (raw['t'] as num?)?.toInt() : null);
      if (raw['deleted'] == true || raw['held'] == true) return;
    }
    if (text.isEmpty) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final from = (raw['from'] ?? '').toString();
    final mid = (raw['mid'] ?? '').toString();
    if (mid.isNotEmpty) {
      // Dedup purely by event id: the same event served by several relays is
      // byte-identical, so keep one copy. Distinct events with the same text
      // (different mid) are NOT dropped.
      if (_seenMids.contains(mid)) return;
      _seenMids.add(mid);
      if (_seenMids.length > 20000) _seenMids.clear();
    } else {
      final key = '$from $text';
      final last = _recent[key];
      if (last != null && now - last < _dedupWindowMs) return;
      _recent[key] = now;
      if (_recent.length > 1024) {
        final entries = _recent.entries.toList()
          ..sort((a, b) => a.value.compareTo(b.value));
        for (var i = 0; i < entries.length ~/ 2; i++) {
          _recent.remove(entries[i].key);
        }
      }
    }
    _do([
      'add',
      {
        for (final k in const [
          't', 'dir', 'from', 'author', 'text', 'convo', 'kind', 'via', //
          'meta', 'lat', 'lon', 'time', 'mid', 'parent', 'pop', 'source',
          'batch', 'edited',
        ])
          if (raw[k] case final Object v) k: v is num || v is bool ? v : '$v',
        if (raw['t'] is! num) 't': now,
      }
    ]);
  }

  bool _addRow(ZxSqlDb db, Map<String, Object?> raw) {
    final text = '${raw['text']}';
    final from = '${raw['from'] ?? ''}';
    final mid = '${raw['mid'] ?? ''}';
    try {
      if (mid.isNotEmpty &&
          storeExists(db, 'SELECT 1 FROM activity WHERE mid = ?', [mid])) {
        return false;
      }
    } catch (_) {}
    // DIAGNOSTIC (duplicate posts in the feed). The mid is unique in this table,
    // so a post shown twice can only be two rows: the same text under two
    // different ids, or a post that arrived with no id at all and so missed the
    // id dedup entirely. Say which, once, instead of guessing.
    try {
      final twin = db.select(
        "SELECT mid FROM activity WHERE from_call = ? AND text = ? "
        "AND IFNULL(mid,'') != ? LIMIT 1",
        [from, text, mid],
      );
      if (twin.isNotEmpty) {
        LogService.instance.add(
          'activity: SAME TEXT, other id — new=${mid.isEmpty ? "(none)" : mid.substring(0, 12)} '
          'have=${(twin.first['mid'] ?? '').toString().isEmpty ? "(none)" : (twin.first['mid'] as String).substring(0, 12)} from=$from',
        );
      }
    } catch (_) {}

    // The same XPRS post under another identifier (see _mergeXprsCopies):
    // the one already held stands.
    final t = (raw['t'] as num?)?.toInt();
    if (t != null && isXprsMid(mid)) {
      try {
        if (db.select(
          "SELECT 1 FROM activity WHERE from_call = ? AND t = ? "
          "AND length(mid) = 6 AND mid != ? LIMIT 1",
          [from, t, mid],
        ).isNotEmpty) {
          return false;
        }
      } catch (_) {}
    }

    try {
      db.execute(
        'INSERT OR IGNORE INTO activity(t,dir,from_call,author_pubkey,text,convo,kind,via,meta,lat,lon,time,mid,parent,pop,source,batch) '
        'VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
        [
          // Backfilled notes carry their real time so they sort correctly;
          // live posts default to now.
          (raw['t'] as num?)?.toInt() ??
              DateTime.now().millisecondsSinceEpoch,
          (raw['dir'] ?? 'in').toString(),
          from,
          (raw['author'] ?? '').toString().toLowerCase(),
          text,
          (raw['convo'] ?? '').toString(),
          _kindOf(raw),
          (raw['via'] ?? '').toString(),
          (raw['meta'] ?? '').toString(),
          (raw['lat'] as num?)?.toDouble(),
          (raw['lon'] as num?)?.toDouble(),
          (raw['time'] ?? '').toString(),
          (raw['mid'] ?? '').toString(),
          (raw['parent'] ?? '').toString(),
          (raw['pop'] == 1 || raw['pop'] == '1' || raw['pop'] == true) ? 1 : 0,
          (raw['source'] ?? '').toString(),
          (raw['batch'] as num?)?.toInt() ?? 0,
        ],
      );
    } catch (e) {
      LogService.instance.add('ActivityArchive: insert failed: $e');
      return false;
    }
    _pruneOnce(db);
    return true;
  }

  /// Persist a bounded delivery as one transaction (one commit). Relay decoding and
  /// signature verification happen in the NOSTR isolate; this keeps the small
  /// main-isolate handoff to one fsync instead of one fsync per publication.
  void addAll(Iterable<Map<String, dynamic>> posts) {
    transact(() {
      for (final post in posts) {
        add(post);
      }
    });
  }

  /// Run [body] inside ONE transaction. Hundreds of individual
  /// `add`/`setReaction` writes are cheap batched but brutal one-by-one: each
  /// is a commit of its own (milliseconds and several KB of file), which
  /// blocked the UI thread for seconds when the curated poll persisted its
  /// posts + per-liker reactions + replies. Wrap the whole persist in this.
  /// Nested calls join the outer transaction.
  void transact(void Function() body) {
    // On the thread all that is said in one turn is one commit already.
    final db = offThread && !_inWorker ? null : _ensureDb();
    if (db == null) {
      body();
      return;
    }
    db.transaction(body);
  }

  /// The most recent [limit] posts, oldest→newest (ready to render top→bottom).
  List<Map<String, dynamic>> recent({int limit = 300}) {
    final db = _ensureDb();
    if (db == null) return const [];
    ZxRows rows;
    try {
      rows = db.select(
        'SELECT t,dir,from_call,author_pubkey,text,convo,kind,via,meta,lat,lon,time,mid,parent,pop,source,batch '
        'FROM activity ORDER BY t DESC LIMIT ?',
        [limit],
      );
    } catch (e) {
      LogService.instance.add('ActivityArchive: query failed: $e');
      return const [];
    }
    final out = <Map<String, dynamic>>[];
    for (final r in rows) {
      final m = <String, dynamic>{
        't': r['t'],
        'dir': r['dir'] ?? 'in',
        'from': r['from_call'] ?? '',
        'author': r['author_pubkey'] ?? '',
        'text': r['text'] ?? '',
        'kind': r['kind'] ?? 'msg',
        'mid': (r['mid'] ?? '').toString(),
        'parent': (r['parent'] ?? '').toString(),
        'time': (r['time'] ?? '').toString(),
        'pop': (r['pop'] as int?) ?? 0,
        'source': (r['source'] ?? '').toString(),
        'batch': (r['batch'] as int?) ?? 0,
      };
      for (final f in const ['convo', 'via', 'meta']) {
        final v = (r[f] ?? '').toString();
        if (v.isNotEmpty) m[f] = v;
      }
      final lat = (r['lat'] as num?)?.toDouble();
      final lon = (r['lon'] as num?)?.toDouble();
      if (lat != null) m['lat'] = lat;
      if (lon != null) m['lon'] = lon;
      out.add(m);
    }
    return out.reversed.toList(); // oldest→newest
  }

  /// One older page, oldest→newest, strictly before [beforeMs].
  List<Map<String, dynamic>> olderBefore(int beforeMs, {int limit = 100}) {
    final db = _ensureDb();
    if (db == null) return const [];
    try {
      final rows = db.select(
        'SELECT t,dir,from_call,author_pubkey,text,convo,kind,via,meta,lat,lon,time,mid,parent,pop,source,batch '
        'FROM activity WHERE t < ? ORDER BY t DESC LIMIT ?',
        [beforeMs, limit],
      );
      return _rowsToPosts(rows).reversed.toList();
    } catch (e) {
      LogService.instance.add('ActivityArchive: older page failed: $e');
      return const [];
    }
  }

  List<Map<String, dynamic>> _rowsToPosts(ZxRows rows) {
    final out = <Map<String, dynamic>>[];
    for (final r in rows) {
      final m = <String, dynamic>{
        't': r['t'],
        'dir': r['dir'] ?? 'in',
        'from': r['from_call'] ?? '',
        'author': r['author_pubkey'] ?? '',
        'text': r['text'] ?? '',
        'kind': r['kind'] ?? 'msg',
        'mid': (r['mid'] ?? '').toString(),
        'parent': (r['parent'] ?? '').toString(),
        'time': (r['time'] ?? '').toString(),
        'pop': (r['pop'] as int?) ?? 0,
        'source': (r['source'] ?? '').toString(),
        'batch': (r['batch'] as int?) ?? 0,
      };
      for (final f in const ['convo', 'via', 'meta']) {
        final v = (r[f] ?? '').toString();
        if (v.isNotEmpty) m[f] = v;
      }
      out.add(m);
    }
    return out;
  }

  /// Copy the complete local history for one exact NOSTR author into another
  /// Social archive. Both databases deduplicate by event id, so this is safe to
  /// run when a user follows an account more than once.
  void copyAuthorTo(String authorPubkey, ActivityArchive destination) {
    final db = _ensureDb();
    if (db == null || authorPubkey.length != 64) return;
    try {
      final rows = db.select(
        'SELECT t,dir,from_call,author_pubkey,text,convo,kind,via,meta,lat,lon,time,mid,parent,pop,source,batch '
        'FROM activity WHERE lower(author_pubkey) = ? ORDER BY t ASC',
        [authorPubkey.toLowerCase()],
      );
      destination.addAll([
        for (final row in rows)
          {
            't': row['t'],
            'dir': row['dir'],
            'from': row['from_call'],
            'author': row['author_pubkey'],
            'text': row['text'],
            'convo': row['convo'],
            'kind': row['kind'],
            'via': row['via'],
            'meta': row['meta'],
            'lat': row['lat'],
            'lon': row['lon'],
            'time': row['time'],
            'mid': row['mid'],
            'parent': row['parent'],
            'pop': row['pop'],
            'source': 'following',
            'batch': row['batch'],
          },
      ]);
    } catch (e) {
      LogService.instance.add('ActivityArchive: follow copy failed: $e');
    }
  }

  /// Route the legacy unified feed into the two Social stores. A curated event
  /// can also belong to Following, but an unproven legacy row must never become
  /// public discovery content merely because it existed in the old database.
  /// Event-id uniqueness makes repeat startup calls harmless.
  void copyRoutedTo({
    required ActivityArchive all,
    required ActivityArchive following,
    required Set<String> followedPubkeys,
  }) {
    final db = _ensureDb();
    if (db == null) return;
    final follows = followedPubkeys.map((e) => e.toLowerCase()).toSet();
    try {
      // Batched by rowid: the legacy table is whatever the biggest device
      // accumulated, and one unbounded SELECT materialised all of it as Dart
      // maps at startup. 500 rows at a time bounds the peak.
      var lastRowid = 0;
      while (true) {
        final rows = db.select(
          'SELECT rowid AS rid,t,dir,from_call,author_pubkey,text,convo,kind,via,meta,lat,lon,time,mid,parent,pop,source,batch FROM activity WHERE rowid > ? ORDER BY rowid LIMIT 500',
          [lastRowid],
        );
        if (rows.isEmpty) break;
        for (final row in rows) {
          lastRowid = row['rid'] as int;
          final post = <String, dynamic>{
            't': row['t'],
            'dir': row['dir'],
            'from': row['from_call'],
            'author': row['author_pubkey'],
            'text': row['text'],
            'convo': row['convo'],
            'kind': row['kind'],
            'via': row['via'],
            'meta': row['meta'],
            'lat': row['lat'],
            'lon': row['lon'],
            'time': row['time'],
            'mid': row['mid'],
            'parent': row['parent'],
            'pop': row['pop'],
            'source': row['source'],
            'batch': row['batch'],
          };
          final source = (row['source'] ?? '').toString();
          final author = (row['author_pubkey'] ?? '').toString().toLowerCase();
          if (source == 'firehose' || source == 'discovery') all.add(post);
          if (source == 'following' || follows.contains(author)) {
            following.add({...post, 'source': 'following'});
          }
        }
        if (rows.length < 500) break;
      }
    } catch (e) {
      LogService.instance.add('ActivityArchive: migration copy failed: $e');
    }
  }

  /// Remove rows that do not belong to this archive's provenance. Used once
  /// while repairing builds that copied the complete legacy mixed feed into
  /// `social_all.zx`.
  void retainSources(Set<String> sources) {
    final db = _ensureDb();
    if (db == null || sources.isEmpty) return;
    final marks = List.filled(sources.length, '?').join(',');
    try {
      db.execute(
        'DELETE FROM activity WHERE source NOT IN ($marks)',
        sources.toList(),
      );
      _seenMids.clear();
    } catch (e) {
      LogService.instance.add('ActivityArchive: provenance cleanup failed: $e');
    }
  }

  /// Replace one transient feed source without touching follows, replies,
  /// authored notes or bookmarks. Used by automatic curated firehose batches.
  void clearSource(String source) {
    final db = _ensureDb();
    if (db == null || source.isEmpty) return;
    try {
      db.execute('DELETE FROM activity WHERE source = ?', [source]);
      _seenMids.clear();
    } catch (e) {
      LogService.instance.add('ActivityArchive: source clear failed: $e');
    }
  }

  /// The direct replies to post [mid], oldest→newest (for the thread view).
  List<Map<String, dynamic>> repliesFor(String mid, {int limit = 300}) {
    final db = _ensureDb();
    if (db == null || mid.isEmpty) return const [];
    ZxRows rows;
    try {
      rows = db.select(
        'SELECT t,dir,from_call,author_pubkey,text,convo,kind,via,meta,lat,lon,time,mid,parent,pop '
        'FROM activity WHERE parent = ? ORDER BY t ASC LIMIT ?',
        [mid, limit],
      );
    } catch (e) {
      LogService.instance.add('ActivityArchive: repliesFor failed: $e');
      return const [];
    }
    final out = <Map<String, dynamic>>[];
    for (final r in rows) {
      final m = <String, dynamic>{
        't': r['t'],
        'dir': r['dir'] ?? 'in',
        'from': r['from_call'] ?? '',
        'author': r['author_pubkey'] ?? '',
        'text': r['text'] ?? '',
        'kind': r['kind'] ?? 'msg',
        'mid': (r['mid'] ?? '').toString(),
        'parent': (r['parent'] ?? '').toString(),
        'time': (r['time'] ?? '').toString(),
        'pop': (r['pop'] as int?) ?? 0,
      };
      for (final f in const ['convo', 'via', 'meta']) {
        final v = (r[f] ?? '').toString();
        if (v.isNotEmpty) m[f] = v;
      }
      final lat = (r['lat'] as num?)?.toDouble();
      final lon = (r['lon'] as num?)?.toDouble();
      if (lat != null) m['lat'] = lat;
      if (lon != null) m['lon'] = lon;
      out.add(m);
    }
    return out;
  }

  /// Every reply in the thread rooted at [rootMid] — direct replies and replies
  /// to those replies (BFS over parent links) — oldest→newest. Used for the
  /// thread view so each message is replyable and shows its own reply count.
  List<Map<String, dynamic>> threadReplies(
    String rootMid, {
    int maxDepth = 12,
    int limit = 500,
  }) {
    if (rootMid.isEmpty) return const [];
    final out = <Map<String, dynamic>>[];
    final seen = <String>{rootMid};
    var frontier = <String>[rootMid];
    var depth = 0;
    while (frontier.isNotEmpty && depth < maxDepth && out.length < limit) {
      final next = <String>[];
      for (final pid in frontier) {
        for (final r in repliesFor(pid)) {
          final mid = (r['mid'] ?? '').toString();
          if (mid.isEmpty || seen.add(mid)) {
            out.add(r);
            if (mid.isNotEmpty) next.add(mid);
          }
        }
      }
      frontier = next;
      depth++;
    }
    out.sort((a, b) => (a['t'] as int? ?? 0).compareTo(b['t'] as int? ?? 0));
    return out;
  }

  /// The stored post with this [mid], in the same map shape [recent] emits, or
  /// null. Lets the host open a thread for a post it learned about elsewhere
  /// (e.g. the launcher hero card).
  Map<String, dynamic>? byMid(String mid) {
    final db = _ensureDb();
    if (db == null || mid.isEmpty) return null;
    ZxRows rows;
    try {
      rows = db.select(
        'SELECT t,dir,from_call,author_pubkey,text,convo,kind,via,meta,lat,lon,time,mid,parent,pop '
        'FROM activity WHERE mid = ? LIMIT 1',
        [mid],
      );
    } catch (_) {
      return null;
    }
    if (rows.isEmpty) return null;
    final r = rows.first;
    final m = <String, dynamic>{
      't': r['t'],
      'dir': r['dir'] ?? 'in',
      'from': r['from_call'] ?? '',
      'author': r['author_pubkey'] ?? '',
      'text': r['text'] ?? '',
      'kind': r['kind'] ?? 'msg',
      'mid': (r['mid'] ?? '').toString(),
      'parent': (r['parent'] ?? '').toString(),
      'time': (r['time'] ?? '').toString(),
      'pop': (r['pop'] as int?) ?? 0,
    };
    for (final f in const ['convo', 'via', 'meta']) {
      final v = (r[f] ?? '').toString();
      if (v.isNotEmpty) m[f] = v;
    }
    final lat = (r['lat'] as num?)?.toDouble();
    final lon = (r['lon'] as num?)?.toDouble();
    if (lat != null) m['lat'] = lat;
    if (lon != null) m['lon'] = lon;
    return m;
  }

  /// Whether a post with this [mid] is already stored (content-hash dedup, used
  /// to avoid re-inserting backfilled notes we already have).
  bool hasMid(String mid) {
    final db = _ensureDb();
    if (db == null || mid.isEmpty) return false;
    try {
      return db.select('SELECT 1 FROM activity WHERE mid = ? LIMIT 1', [
        mid,
      ]).isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  /// Add authoritative identity metadata to a row created by an older Wapp.
  void enrichAuthor(String mid, String author) {
    final normalized = author.toLowerCase();
    if (mid.isEmpty || normalized.length != 64) return;
    _do(['author', mid, normalized]);
  }

  bool _enrich(ZxSqlDb db, String mid, String author) {
    try {
      if (!storeExists(
          db,
          "SELECT 1 FROM activity WHERE mid = ? AND IFNULL(author_pubkey, '') = ''",
          [mid])) {
        return false;
      }
      db.execute(
          'UPDATE activity SET author_pubkey = ? WHERE mid = ?', [author, mid]);
      return true;
    } catch (e) {
      LogService.instance.add('ActivityArchive: author enrichment failed: $e');
      return false;
    }
  }

  /// Whether this exact (from, text) post is already stored — robust dedup for
  /// backfill (old rows may lack a `mid`, so we match on content directly).
  bool hasContent(String from, String text) {
    final db = _ensureDb();
    if (db == null || text.isEmpty) return false;
    try {
      return db.select(
        'SELECT 1 FROM activity WHERE from_call = ? AND text = ? LIMIT 1',
        [from, text],
      ).isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  /// Number of direct replies to post [mid].
  int replyCount(String mid) {
    final db = _ensureDb();
    if (db == null || mid.isEmpty) return 0;
    try {
      return db.select('SELECT COUNT(*) c FROM activity WHERE parent = ?', [
            mid,
          ]).first['c']
          as int;
    } catch (_) {
      return 0;
    }
  }

  /// Total replies in the thread rooted at [mid] — direct replies AND their
  /// nested descendants — matching what the thread view expands. The post card's
  /// reply badge uses this so "3 replies" agrees with the three messages shown,
  /// instead of only counting the direct children (which read as "2" when one of
  /// those replies had a reply of its own). `UNION` (not `UNION ALL`) dedups by
  /// mid so a malformed parent cycle can't loop forever.
  int threadReplyCount(String mid) {
    final db = _ensureDb();
    if (db == null || mid.isEmpty) return 0;
    try {
      return db.select(
            'WITH RECURSIVE sub(mid) AS ('
            '  SELECT mid FROM activity WHERE parent = ?1'
            '  UNION'
            '  SELECT a.mid FROM activity a JOIN sub ON a.parent = sub.mid'
            ') SELECT COUNT(*) c FROM sub',
            [mid],
          ).first['c']
          as int;
    } catch (_) {
      // Fall back to the direct count if the recursive query is unavailable.
      return replyCount(mid);
    }
  }

  /// Posts authored by [callsign], oldest→newest (for a profile page).
  List<Map<String, dynamic>> byAuthor(String callsign, {int limit = 200}) {
    final db = _ensureDb();
    if (db == null || callsign.isEmpty) return const [];
    ZxRows rows;
    try {
      rows = db.select(
        'SELECT t,dir,from_call,author_pubkey,text,convo,kind,via,meta,lat,lon,time,mid,parent,pop '
        'FROM activity WHERE from_call = ? ORDER BY t DESC LIMIT ?',
        [callsign, limit],
      );
    } catch (e) {
      LogService.instance.add('ActivityArchive: byAuthor failed: $e');
      return const [];
    }
    final out = <Map<String, dynamic>>[];
    for (final r in rows) {
      final m = <String, dynamic>{
        't': r['t'],
        'dir': r['dir'] ?? 'in',
        'from': r['from_call'] ?? '',
        'author': r['author_pubkey'] ?? '',
        'text': r['text'] ?? '',
        'kind': r['kind'] ?? 'msg',
        'mid': (r['mid'] ?? '').toString(),
        'parent': (r['parent'] ?? '').toString(),
        'time': (r['time'] ?? '').toString(),
        'pop': (r['pop'] as int?) ?? 0,
      };
      for (final f in const ['convo', 'via', 'meta']) {
        final v = (r[f] ?? '').toString();
        if (v.isNotEmpty) m[f] = v;
      }
      out.add(m);
    }
    return out.reversed.toList();
  }

  // ── Likes ────────────────────────────────────────────────────────────────

  /// Record (or retract) a like on post [mid] by [liker]. [mine] flags our vote.
  void setReaction(String mid, String liker, bool like, bool mine) {
    if (mid.isEmpty || liker.isEmpty) return;
    _do(['react', mid, liker, like, mine]);
  }

  bool _react(ZxSqlDb db, String mid, String liker, bool like, bool mine) {
    try {
      final held = db.select(
          'SELECT mine FROM activity_likes WHERE mid=? AND liker=? LIMIT 1',
          [mid, liker]).firstOrNull;
      if (like) {
        if (held != null && held['mine'] == (mine ? 1 : 0)) return false;
        db.execute(
          'INSERT OR REPLACE INTO activity_likes(mid,liker,mine) VALUES(?,?,?)',
          [mid, liker, mine ? 1 : 0],
        );
      } else {
        if (held == null) return false;
        db.execute('DELETE FROM activity_likes WHERE mid=? AND liker=?', [
          mid,
          liker,
        ]);
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Like count + whether WE liked, for post [mid].
  ({int count, bool mine}) likeInfo(String mid) {
    final db = _ensureDb();
    if (db == null || mid.isEmpty) return (count: 0, mine: false);
    try {
      final c = db.select(
        'SELECT COUNT(*) c, MAX(mine) m FROM activity_likes WHERE mid=?',
        [mid],
      ).first;
      return (count: (c['c'] as int?) ?? 0, mine: ((c['m'] as int?) ?? 0) == 1);
    } catch (_) {
      return (count: 0, mine: false);
    }
  }

  // ── Saved (bookmarks) ──────────────────────────────────────────────────────

  bool isSaved(String mid) {
    final db = _ensureDb();
    if (db == null || mid.isEmpty) return false;
    try {
      return db.select('SELECT 1 FROM activity_saved WHERE mid=?', [
        mid,
      ]).isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  /// Toggle saving [post] (a post map carrying a `mid`). Returns the new state.
  bool toggleSaved(Map<String, dynamic> post) {
    final db = _ensureDb();
    final mid = (post['mid'] ?? '').toString();
    if (db == null || mid.isEmpty) return false;
    try {
      if (isSaved(mid)) {
        db.execute('DELETE FROM activity_saved WHERE mid=?', [mid]);
        return false;
      }
      db.execute(
        'INSERT OR REPLACE INTO activity_saved(mid,t,json) VALUES(?,?,?)',
        [mid, DateTime.now().millisecondsSinceEpoch, jsonEncode(post)],
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Saved posts, newest first.
  List<Map<String, dynamic>> savedPosts({int limit = 300}) {
    final db = _ensureDb();
    if (db == null) return const [];
    try {
      final rows = db.select(
        'SELECT json FROM activity_saved ORDER BY t DESC LIMIT ?',
        [limit],
      );
      return [
        for (final r in rows)
          (jsonDecode(r['json'] as String) as Map).cast<String, dynamic>(),
      ];
    } catch (_) {
      return const [];
    }
  }

  /// Epoch-ms of the first post we ever archived from [callsign], or null.
  int? firstSeenMs(String callsign) {
    final db = _ensureDb();
    if (db == null || callsign.isEmpty) return null;
    try {
      final r = db.select('SELECT MIN(t) m FROM activity WHERE from_call = ?', [
        callsign,
      ]);
      final v = r.isEmpty ? null : r.first['m'];
      return v is int ? v : null;
    } catch (_) {
      return null;
    }
  }

  /// Number of posts archived from [callsign].
  int postCount(String callsign) {
    final db = _ensureDb();
    if (db == null || callsign.isEmpty) return 0;
    try {
      return db.select('SELECT COUNT(*) c FROM activity WHERE from_call = ?', [
            callsign,
          ]).first['c']
          as int;
    } catch (_) {
      return 0;
    }
  }

  void _pruneOnce(ZxSqlDb db) {
    // Protected (followed / follower) authors are never firehose-evicted.
    final prot = protectedAuthors?.call() ?? const <String>{};
    final protList = prot.toList();
    final notProt = prot.isEmpty
        ? ''
        : ' AND from_call NOT IN (${List.filled(prot.length, '?').join(',')})';

    // Age prune (60 days) runs once per session; protected rows are kept.
    if (!_prunedThisSession) {
      _prunedThisSession = true;
      try {
        final cutoff = DateTime.now().millisecondsSinceEpoch - _maxAgeMs;
        db.execute('DELETE FROM activity WHERE t < ?$notProt', [
          cutoff,
          ...protList,
        ]);
      } catch (e) {
        LogService.instance.add('ActivityArchive: age-prune failed: $e');
      }
    }

    // ZxRow + byte caps run periodically — a firehose floods within one session,
    // so a once-per-session prune is not enough. This MUST stay cheap: it runs
    // on the add() hot path (the engine thread), so it does O(1) DELETEs and
    // converges over successive calls rather than looping-until-under.
    if (++_addsSincePrune < 400) return;
    _addsSincePrune = 0;
    try {
      // ZxRow cap: keep the newest _maxRows unprotected rows.
      db.execute(
        'DELETE FROM activity WHERE id NOT IN '
        '(SELECT id FROM activity ORDER BY t DESC LIMIT ?)$notProt',
        [_maxRows, ...protList],
      );
      // Byte cap: one bounded batch. The file holds superseded pages until a
      // compaction, which follows this commit (it only rewrites once the
      // file has doubled). Estimate how many oldest
      // unprotected rows to drop from the average row size, capped at 20k so
      // this stays cheap; if still over next time, the next prune trims more.
      _compact ??= false;
      final bytes = _dataBytes(db);
      if (bytes > _maxBytes) {
        final rows =
            db
                    .select(
                      'SELECT COUNT(*) c FROM activity WHERE 1=1$notProt',
                      protList,
                    )
                    .first['c']
                as int;
        if (rows > 0) {
          final avg = (bytes / rows).clamp(64, 1 << 20);
          var drop = ((bytes - _maxBytes) / avg).ceil() + 500;
          if (drop > 20000) drop = 20000;
          db.execute(
            'DELETE FROM activity WHERE id IN '
            '(SELECT id FROM activity WHERE 1=1$notProt ORDER BY t ASC LIMIT ?)',
            [...protList, drop],
          );
        }
      }
    } catch (e) {
      LogService.instance.add('ActivityArchive: cap-prune failed: $e');
    }
  }

  /// On-disk size of the store, a file stat: safe on the add() hot path.
  int _dataBytes(ZxSqlDb db) => db.stats().fileBytes;

  /// Wipe every archived post (the "Clear feed" action). Likes/saved rows are
  /// kept — a user's bookmarks shouldn't vanish with a feed clear.
  /// The full 64-char author pubkey behind a 12-char feed key, from any row we
  /// hold. Lets the host turn a feed's short author key into a real callsign.
  String? authorForShort(String short12) {
    if (short12.isEmpty) return null;
    final db = _ensureDb();
    if (db == null) return null;
    try {
      // A prefix as a range on idx_activity_author_pubkey (keys are lower
      // case hex, so 'g' sorts after every key starting with the prefix).
      final lo = short12.toLowerCase();
      final r = db.select(
        'SELECT author_pubkey FROM activity WHERE author_pubkey >= ? '
        'AND author_pubkey < ? AND length(author_pubkey) = 64 LIMIT 1',
        [lo, '${lo}g'],
      );
      if (r.isNotEmpty) {
        return (r.first['author_pubkey'] as String?)?.toLowerCase();
      }
    } catch (_) {}
    return null;
  }

  /// Drop optimistic ("pending", mid-less) rows for [authorHex] whose text
  /// matches [text] — called when the real signed event arrives so the
  /// placeholder is replaced by the real-id row instead of duplicating it.
  void removePending(String authorHex, String text) {
    final db = _ensureDb();
    if (db == null) return;
    try {
      db.execute(
        "DELETE FROM activity WHERE IFNULL(mid,'') = '' "
        "AND author_pubkey = ? AND text = ?",
        [authorHex.toLowerCase(), text],
      );
    } catch (_) {}
  }

  void clearAll() {
    _recent.clear();
    _do(const ['clear']);
  }

  bool _clear(ZxSqlDb db) {
    try {
      db.execute('DELETE FROM activity;');
      _compact = true;
      return true;
    } catch (e) {
      LogService.instance.add('ActivityArchive: clear failed: $e');
      return false;
    }
  }

  void close() {
    _idle?.cancel();
    if (_ops.isNotEmpty) {
      final left = List.of(_ops);
      _ops.clear();
      _applyAll(left, protectedAuthors?.call().toList() ?? const []);
    }
    _worker?.close();
    _worker = null;
    try {
      _db?.dispose();
    } catch (_) {}
    _db = null;
  }
}

/// The feed's store on its own thread.
class _FeedWriter implements StoreWorkerTarget {
  _FeedWriter(this._a);
  final ActivityArchive _a;

  @override
  Object? handle(String op, Object? arg) => switch (op) {
        'batch' => _a._applyAll((arg as List)[1] as List<Object?>,
            (arg[0] as List).cast<String>()),
        _ => null,
      };

  @override
  void close() => _a.close();
}
