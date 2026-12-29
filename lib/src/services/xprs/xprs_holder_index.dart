/*
 * XprsHolderIndex: which device holds which file, as an archiver knows it
 * (XPRS.md 12.9.2, "the archiver is the index, people are the holders";
 * plan-collections §2d).
 *
 * An archiver never keeps other people's files. It keeps, for every file it
 * learns of, who holds it, how big it is, what type it is, whether the holder
 * has it whole and whether it carries text worth searching, so a reader is
 * pointed at holders and knows what a file, a device's offer or a collection
 * costs before fetching anything.
 *
 * Two ways a holder is learned, both signed by the holder:
 *  - a loose file: its `t:file f:<holder> file:<ref> size:` record, one row;
 *  - a collection: its `t:file ... tag:collection` announcement names the
 *    holder once; the collection's members are rows of their own, shared by
 *    every holder of that collection (a card of millions held by three
 *    people is millions of rows, not three times as many).
 *
 * One zx store of its own (`file_holders.zx`). Lookups are keyed reads on
 * the caller's isolate; writes go to the store's own thread (StoreWorker,
 * performance.md 8.28), where a batch of thousands of members costs the
 * isolate that draws nothing. Soft state: a holder not confirmed within
 * [maxAge] is dropped with what only it held; every holder is bounded.
 */
import 'dart:async';
import 'dart:typed_data';

import '../../platform/fs.dart';
import '../../storage/store_db.dart';
import '../../storage/store_worker.dart';
import '../log_service.dart';
import 'xprs_files.dart' show xprsFileSha;

/// One holder of a file, as the index has it.
class XprsHolding {
  const XprsHolding(this.holder, this.size,
      {this.ext = '', this.partial = false, this.hasText = false, this.seenMs = 0});
  final String holder;
  final int size;
  final String ext;
  final bool partial;
  final bool hasText;
  final int seenMs;

  Map<String, Object?> toJson() => {
        'holder': holder,
        'size': size,
        if (ext.isNotEmpty) 'ext': ext,
        if (partial) 'partial': true,
        if (hasText) 'text': true,
      };
}

/// One member of a collection, as the indexer hands it in.
typedef XprsMember = ({String shaHex, int size, String ext, bool hasText});

class XprsHolderIndex {
  XprsHolderIndex(this.path);

  /// The station's index; null until the host opens one.
  static XprsHolderIndex? instance;

  final String path;
  ZxSqlDb? _db;
  StoreWorker? _worker;

  /// Flags on a row.
  static const int flagPartial = 1, flagText = 2;

  /// A holder not confirmed in this long is dropped (12.11.1: soft state).
  static Duration maxAge = const Duration(days: 7);

  /// At most this many loose files and collections per holder, and members
  /// per collection: a stranger cannot fill the index by claiming.
  static int maxLoosePerHolder = 100000;
  static int maxCollectionsPerHolder = 1000;
  static int maxMembersPerCollection = 10000000;

  /// Holders named in one answer.
  static int maxHoldersAnswered = 8;

  bool get isOpen => _db != null;

  static const _schema = [
    'CREATE TABLE IF NOT EXISTS holders(id INTEGER PRIMARY KEY, call TEXT NOT NULL, seen INTEGER NOT NULL)',
    'CREATE UNIQUE INDEX IF NOT EXISTS holders_call ON holders(call)',
    'CREATE TABLE IF NOT EXISTS colls(id INTEGER PRIMARY KEY, ref TEXT NOT NULL, name TEXT, '
        'files INTEGER NOT NULL DEFAULT 0, bytes INTEGER NOT NULL DEFAULT 0, '
        'gen INTEGER NOT NULL DEFAULT 0, archive INTEGER NOT NULL DEFAULT 0)',
    'CREATE UNIQUE INDEX IF NOT EXISTS colls_ref ON colls(ref)',
    'CREATE TABLE IF NOT EXISTS coll_holders(coll INTEGER NOT NULL, holder INTEGER NOT NULL, '
        'seen INTEGER NOT NULL, PRIMARY KEY(coll, holder))',
    'CREATE INDEX IF NOT EXISTS coll_holders_holder ON coll_holders(holder)',
    'CREATE TABLE IF NOT EXISTS members(sha BLOB NOT NULL, coll INTEGER NOT NULL, '
        'size INTEGER NOT NULL, ext TEXT NOT NULL, flags INTEGER NOT NULL, PRIMARY KEY(sha, coll))',
    'CREATE INDEX IF NOT EXISTS members_coll ON members(coll)',
    'CREATE TABLE IF NOT EXISTS loose(sha BLOB NOT NULL, holder INTEGER NOT NULL, '
        'size INTEGER NOT NULL, ext TEXT NOT NULL, flags INTEGER NOT NULL, seen INTEGER NOT NULL, '
        'PRIMARY KEY(sha, holder))',
    'CREATE INDEX IF NOT EXISTS loose_holder ON loose(holder)',
  ];

  /// Opens (creating) the store. True when it is open.
  bool open() => _open(null, worker: false);

  bool _open(String? secret, {required bool worker}) {
    if (_db != null) return true;
    try {
      final parent = fs.file(path).parent;
      if (!parent.existsSync()) parent.createSync(recursive: true);
      final db = worker
          ? openStoreDbWithSecret(path, secret, pageSize: 4096)
          : openStoreDb(path, pageSize: 4096);
      for (final q in _schema) {
        db.execute(q);
      }
      _db = db;
      return true;
    } catch (e) {
      LogService.instance.add('holder index: not opened: $e');
      return false;
    }
  }

  /// Starts the store's own thread for writes. Until it answers, and where
  /// there is none (the web), writes are done here.
  Future<void> startWorker() async {
    if (_worker != null || _db == null) return;
    final w = await startStoreWorker(path, storeSecretFor(path), _openForWorker,
        name: 'holder-index');
    if (_db == null) {
      w?.close();
      return;
    }
    _worker = w;
  }

  static StoreWorkerTarget? _openForWorker(String path, String? secret) {
    final x = XprsHolderIndex(path);
    return x._open(secret, worker: true) ? _Target(x) : null;
  }

  void close() {
    _worker?.close();
    _worker = null;
    try {
      _db?.dispose();
    } catch (_) {}
    _db = null;
  }

  /// Runs [op] on the worker when there is one, else here.
  Future<Object?> _write(String op, Map<String, Object?> arg) {
    final w = _worker;
    if (w != null && w.alive) return w.call(op, arg);
    return Future.value(_handle(op, arg));
  }

  // ── What holders say ──

  /// [holder] holds the file [shaHex] of [size] bytes (a loose file's
  /// record). False when the holder is over its bound.
  Future<bool> noteLoose(String shaHex, String holder, int size,
      {String ext = '', bool partial = false, bool hasText = false, int? nowMs}) async {
    final sha = _shaBytes(shaHex);
    final call = _call(holder);
    if (sha == null || call.isEmpty || size < 0) return false;
    final r = await _write('loose', {
      'sha': sha,
      'call': call,
      'size': size,
      'ext': ext,
      'flags': (partial ? flagPartial : 0) | (hasText ? flagText : 0),
      'now': nowMs ?? DateTime.now().millisecondsSinceEpoch,
    });
    return r == true;
  }

  /// [holder] holds collection [ref] (its archive, `<b64u>.zx`), as its
  /// announcement says: [name], [files] and [archiveBytes] (the archive's
  /// own size). The generation already indexed, or -1 when the holder is
  /// over its bound.
  Future<int> noteCollection(String ref, String holder,
      {String name = '', int files = 0, int archiveBytes = 0, int? nowMs}) async {
    final call = _call(holder);
    if (ref.isEmpty || call.isEmpty) return -1;
    final r = await _write('coll', {
      'ref': ref,
      'call': call,
      'name': name,
      'files': files,
      'archive': archiveBytes,
      'now': nowMs ?? DateTime.now().millisecondsSinceEpoch,
    });
    return r is int ? r : -1;
  }

  /// The members of collection [ref] written by version [generation]:
  /// added or changed files, their sizes, types and text flags.
  Future<void> addMembers(String ref, int generation, List<XprsMember> members) async {
    final rows = <List<Object?>>[];
    for (final m in members) {
      final sha = _shaBytes(m.shaHex);
      if (sha == null || m.size < 0) continue;
      rows.add([sha, m.size, m.ext, m.hasText ? flagText : 0]);
    }
    await _write('members', {'ref': ref, 'gen': generation, 'rows': rows});
  }

  /// Drops holders not confirmed since [maxAge], and what only they held.
  /// The collections listed here that have file [shaHex], by their reference.
  List<String> collectionsWith(String shaHex, {int max = 10}) {
    final db = _db, sha = _shaBytes(shaHex);
    if (db == null || sha == null) return const [];
    final out = <String>[];
    for (final r in db.select('SELECT coll FROM members WHERE sha = ? LIMIT ?', [sha, max])) {
      final c = db.select('SELECT ref FROM colls WHERE id = ? LIMIT 1', [r['coll']]);
      if (c.isNotEmpty) out.add(c.first['ref'] as String);
    }
    return out;
  }

  Future<int> _unlist(String ref) async => _int(await _write('unlist', {'ref': ref}));

  /// The files of collection [ref] are forgotten; that it exists and who holds
  /// it stays. For one whose archives are others (12.9.2). How many went.
  Future<int> unlist(String ref) => _unlist(ref);

  Future<int> prune({int? nowMs}) async {
    final cut = (nowMs ?? DateTime.now().millisecondsSinceEpoch) - maxAge.inMilliseconds;
    final r = await _write('prune', {'cut': cut});
    return r is int ? r : 0;
  }

  // ── What readers ask ──

  /// The list of files (its ref) of the torrent with this key (hex), when one
  /// is indexed here: a torrent is asked for by its whole key as a file is by
  /// its hash (the indexer says).
  static String? Function(String keyHex)? listOfKey;

  /// [holdersOf] a file, or of the torrent whose key [hex] is.
  List<XprsHolding> holdersOfAny(String hex) {
    final found = holdersOf(hex);
    if (found.isNotEmpty) return found;
    final sha = xprsFileSha(listOfKey?.call(hex.toLowerCase()) ?? '');
    return sha == null ? const [] : holdersOf(sha);
  }

  /// Who holds [shaHex], newest confirmed first, at most [max].
  List<XprsHolding> holdersOf(String shaHex, {int? max}) {
    final db = _db;
    final sha = _shaBytes(shaHex);
    if (db == null || sha == null) return const [];
    final n = max ?? maxHoldersAnswered;
    final out = <XprsHolding>[];
    final seen = <String>{};
    try {
      for (final r in db.select(
          'SELECT h.call, l.size, l.ext, l.flags, l.seen FROM loose l '
          'JOIN holders h ON h.id = l.holder WHERE l.sha = ? LIMIT ?',
          [sha, n])) {
        final c = r['call'] as String;
        if (!seen.add(c)) continue;
        out.add(_holding(c, r['size'], r['ext'], r['flags'], r['seen']));
      }
      if (out.length < n) {
        for (final m in db.select(
            'SELECT coll, size, ext, flags FROM members WHERE sha = ? LIMIT ?', [sha, n])) {
          for (final r in db.select(
              'SELECT h.call, ch.seen FROM coll_holders ch JOIN holders h ON h.id = ch.holder '
              'WHERE ch.coll = ? LIMIT ?',
              [m['coll'], n])) {
            final c = r['call'] as String;
            if (out.length >= n || !seen.add(c)) continue;
            out.add(_holding(c, m['size'], m['ext'], m['flags'], r['seen']));
          }
          if (out.length >= n) break;
        }
      }
    } catch (e) {
      LogService.instance.add('holder index: holdersOf failed: $e');
    }
    out.sort((a, b) => b.seenMs.compareTo(a.seenMs));
    return out;
  }

  /// The exact size of [shaHex] as its holders say, or null.
  int? sizeOf(String shaHex) {
    final h = holdersOf(shaHex, max: 1);
    return h.isEmpty ? null : h.first.size;
  }

  /// What a collection weighs: its files and their bytes, as indexed.
  ({int files, int bytes, int holders, int generation})? collection(String ref) {
    final db = _db;
    if (db == null) return null;
    final r = db.select('SELECT id, files, bytes, gen FROM colls WHERE ref = ? LIMIT 1', [ref]);
    if (r.isEmpty) return null;
    final id = r.first['id'];
    final h = db.select('SELECT COUNT(*) AS n FROM coll_holders WHERE coll = ? LIMIT 1', [id]);
    return (
      files: _int(r.first['files']),
      bytes: _int(r.first['bytes']),
      holders: h.isEmpty ? 0 : _int(h.first['n']),
      generation: _int(r.first['gen']),
    );
  }

  /// What a holder offers: its loose files and the collections it holds,
  /// counted and summed from the index.
  ({int files, int bytes, int collections})? offeredBy(String holder) {
    final db = _db;
    if (db == null) return null;
    final h = db.select('SELECT id FROM holders WHERE call = ? LIMIT 1', [_call(holder)]);
    if (h.isEmpty) return null;
    final id = h.first['id'];
    final l = db.select('SELECT COUNT(*) AS n, SUM(size) AS b FROM loose WHERE holder = ? LIMIT 1', [id]);
    final c = db.select(
        'SELECT COUNT(*) AS n, SUM(c.files) AS f, SUM(c.bytes) AS b FROM coll_holders ch '
        'JOIN colls c ON c.id = ch.coll WHERE ch.holder = ? LIMIT 1',
        [id]);
    return (
      files: _int(l.first['n']) + _int(c.first['f']),
      bytes: _int(l.first['b']) + _int(c.first['b']),
      collections: _int(c.first['n']),
    );
  }

  /// Counts for a status page.
  Map<String, int> get counts {
    final db = _db;
    if (db == null) return const {};
    int n(String q) => _int(db.select(q).first['n']);
    return {
      'holders': n('SELECT COUNT(*) AS n FROM holders LIMIT 1'),
      'collections': n('SELECT COUNT(*) AS n FROM colls LIMIT 1'),
      // Kept per collection as it is indexed: never a count over millions.
      'members': n('SELECT SUM(files) AS n FROM colls LIMIT 1'),
      'loose': n('SELECT COUNT(*) AS n FROM loose LIMIT 1'),
    };
  }

  // ── The writer (on the worker, or here) ──

  Object? _handle(String op, Map<String, Object?> a) {
    final db = _db;
    if (db == null) return null;
    switch (op) {
      case 'loose':
        final h = _holderId(db, a['call'] as String, a['now'] as int);
        final had = db.select('SELECT 1 FROM loose WHERE sha = ? AND holder = ? LIMIT 1',
            [a['sha'], h]);
        if (had.isEmpty) {
          final over = db.select(
              'SELECT 1 FROM loose WHERE holder = ? LIMIT 1 OFFSET ?', [h, maxLoosePerHolder - 1]);
          if (over.isNotEmpty) return false;
        }
        db.execute(
            'INSERT OR REPLACE INTO loose(sha, holder, size, ext, flags, seen) VALUES (?, ?, ?, ?, ?, ?)',
            [a['sha'], h, a['size'], a['ext'], a['flags'], a['now']]);
        return true;
      case 'coll':
        final now = a['now'] as int;
        final h = _holderId(db, a['call'] as String, now);
        var c = db.select('SELECT id, gen FROM colls WHERE ref = ? LIMIT 1', [a['ref']]);
        if (c.isEmpty) {
          // files and bytes count what is indexed, not what was announced.
          db.execute('INSERT INTO colls(ref, name, archive) VALUES (?, ?, ?)',
              [a['ref'], a['name'], a['archive']]);
          c = db.select('SELECT id, gen FROM colls WHERE ref = ? LIMIT 1', [a['ref']]);
        } else {
          db.execute('UPDATE colls SET name = ?, archive = ? WHERE id = ?',
              [a['name'], a['archive'], c.first['id']]);
        }
        final id = c.first['id'];
        final had = db.select(
            'SELECT 1 FROM coll_holders WHERE coll = ? AND holder = ? LIMIT 1', [id, h]);
        if (had.isEmpty) {
          final over = db.select('SELECT 1 FROM coll_holders WHERE holder = ? LIMIT 1 OFFSET ?',
              [h, maxCollectionsPerHolder - 1]);
          if (over.isNotEmpty) return -1;
        }
        db.execute('INSERT OR REPLACE INTO coll_holders(coll, holder, seen) VALUES (?, ?, ?)',
            [id, h, now]);
        return _int(c.first['gen']);
      case 'members':
        final c = db.select('SELECT id, files FROM colls WHERE ref = ? LIMIT 1', [a['ref']]);
        if (c.isEmpty) return null;
        final id = c.first['id'];
        final rows = (a['rows'] as List).cast<List>();
        db.execute('BEGIN');
        try {
          // What the collection weighs, kept beside it and moved by what
          // this batch changes: one keyed read a row, never a COUNT over
          // millions of members per version.
          var files = _int(c.first['files']);
          var bytes = _int(db.select('SELECT bytes FROM colls WHERE id = ? LIMIT 1', [id]).first['bytes']);
          final take = <List>[];
          for (final r in rows) {
            final had = db.select(
                'SELECT size FROM members WHERE sha = ? AND coll = ? LIMIT 1', [r[0], id]);
            if (had.isEmpty) {
              if (files >= maxMembersPerCollection) continue;
              files++;
              bytes += r[1] as int;
            } else {
              bytes += (r[1] as int) - _int(had.first['size']);
            }
            take.add(r);
          }
          // Several rows a statement (performance.md 8.32: 5x fewer
          // statements); an earlier row of the same file is replaced.
          const per = 80;
          for (var i = 0; i < take.length; i += per) {
            final part = take.sublist(i, i + per > take.length ? take.length : i + per);
            final args = <Object?>[];
            for (final r in part) {
              args.addAll([r[0], id, r[1], r[2], r[3]]);
            }
            db.execute(
                'INSERT OR REPLACE INTO members(sha, coll, size, ext, flags) VALUES '
                '${List.filled(part.length, '(?, ?, ?, ?, ?)').join(', ')}',
                args);
          }
          db.execute('UPDATE colls SET files = ?, bytes = ?, gen = ? WHERE id = ?',
              [files, bytes, a['gen'], id]);
          db.execute('COMMIT');
        } catch (e) {
          db.execute('ROLLBACK');
          LogService.instance.add('holder index: members not written: $e');
        }
        return null;
      case 'unlist':
        final c = db.select('SELECT id FROM colls WHERE ref = ? LIMIT 1', [a['ref']]);
        if (c.isEmpty) return 0;
        db.execute('BEGIN');
        try {
          final n = _changes(db, 'DELETE FROM members WHERE coll = ?', [c.first['id']]);
          db.execute('UPDATE colls SET files = 0, bytes = 0, gen = 0 WHERE id = ?', [c.first['id']]);
          db.execute('COMMIT');
          return n;
        } catch (e) {
          db.execute('ROLLBACK');
          LogService.instance.add('holder index: files not forgotten: $e');
        }
        return 0;
      case 'prune':
        final cut = a['cut'] as int;
        var n = 0;
        db.execute('BEGIN');
        try {
          n += _changes(db, 'DELETE FROM loose WHERE seen < ?', [cut]);
          n += _changes(db, 'DELETE FROM coll_holders WHERE seen < ?', [cut]);
          // A collection nobody holds any more: its members go, a bounded
          // number of collections a pass.
          for (final c in db.select(
              'SELECT c.id FROM colls c WHERE NOT EXISTS '
              '(SELECT 1 FROM coll_holders ch WHERE ch.coll = c.id) LIMIT 20')) {
            n += _changes(db, 'DELETE FROM members WHERE coll = ?', [c['id']]);
            db.execute('DELETE FROM colls WHERE id = ?', [c['id']]);
          }
          db.execute('DELETE FROM holders WHERE seen < ?', [cut]);
          db.execute('COMMIT');
        } catch (e) {
          db.execute('ROLLBACK');
          LogService.instance.add('holder index: prune failed: $e');
        }
        return n;
    }
    return null;
  }

  static int _changes(ZxSqlDb db, String sql, List<Object?> args) {
    db.execute(sql, args);
    final r = db.select('SELECT changes() AS n LIMIT 1');
    return r.isEmpty ? 0 : _int(r.first['n']);
  }

  static Object _holderId(ZxSqlDb db, String call, int now) {
    final r = db.select('SELECT id FROM holders WHERE call = ? LIMIT 1', [call]);
    if (r.isNotEmpty) {
      db.execute('UPDATE holders SET seen = ? WHERE id = ?', [now, r.first['id']]);
      return r.first['id'] as Object;
    }
    db.execute('INSERT INTO holders(call, seen) VALUES (?, ?)', [call, now]);
    return db.select('SELECT id FROM holders WHERE call = ? LIMIT 1', [call]).first['id'] as Object;
  }

  static XprsHolding _holding(String call, Object? size, Object? ext, Object? flags, Object? seen) {
    final f = _int(flags);
    return XprsHolding(call, _int(size),
        ext: '${ext ?? ''}',
        partial: f & flagPartial != 0,
        hasText: f & flagText != 0,
        seenMs: _int(seen));
  }

  static int _int(Object? v) => v is int ? v : (v is num ? v.toInt() : 0);

  static String _call(String c) => c.split('-').first.trim().toUpperCase();

  static Uint8List? _shaBytes(String shaOrRef) {
    final hex = xprsFileSha(shaOrRef) ?? (shaOrRef.length == 64 ? shaOrRef.toLowerCase() : null);
    if (hex == null || hex.length != 64) return null;
    final out = Uint8List(32);
    for (var i = 0; i < 32; i++) {
      final b = int.tryParse(hex.substring(i * 2, i * 2 + 2), radix: 16);
      if (b == null) return null;
      out[i] = b;
    }
    return out;
  }
}

class _Target implements StoreWorkerTarget {
  _Target(this.x);
  final XprsHolderIndex x;

  @override
  Object? handle(String op, Object? arg) =>
      x._handle(op, Map<String, Object?>.from(arg as Map));

  @override
  void close() => x.close();
}
