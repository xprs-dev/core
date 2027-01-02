/*
 * XprsCollectionBook: one collection's zx archive, written and read
 * (docs/plan-collections.md §2, plan-collections-impl.md §3.2).
 *
 * - Every file is an archive entry, large ones included: zx streams it in,
 *   keeps only the chunks it did not have (dedup across versions), and an
 *   edit of a big file costs the changed chunks.
 * - Every edit is one generation, sealed by the key that made it (the
 *   admin's or a maintainer's): ZxOptions.signKey / signKey:, zx 16ef4a0.
 * - Metadata (title, description, tags) is zx_meta, in the same file,
 *   written as a database commit sealed by the same key.
 * - What changed is not a table of ours: zx_files (since_generation) and
 *   zx_file_history are views over the archive itself.
 * - Edits run one after another (one writer per file); reads see the last
 *   complete version meanwhile, because a version exists only once its
 *   Footer is written (zx-format §9.1).
 *
 * Every zx call runs in a worker isolate (ZxArchive, ZxDatabaseAsync), so a
 * screen can await these without the UI isolate doing the work.
 */
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart' show NostrCrypto;
import 'package:crypto/crypto.dart' show Digest, sha256;
import 'package:zx/zx.dart';
import 'package:zx/zxdb.dart';

import '../../platform/work_in_hand.dart';
import '../xprs/xprs_folder.dart' show xprsFileRefOf;
import 'collection.dart';
import 'collection_ref.dart';

/// A file as [XprsCollectionBook.addRefs] wrote it; [was]: the content its path
/// had before, '' when it is new.
typedef CollectionWritten = ({String path, int size, String shaHex, String was});

class XprsCollectionBook {
  XprsCollectionBook._(this.path, this._archive) : _length = _lengthOf(path);

  static int _lengthOf(String p) {
    try {
      return File(p).lengthSync();
    } catch (_) {
      return 0;
    }
  }

  /// The file's length when this book last read it.
  int _length;

  /// Files listed by reference (plan-collections §2c): the catalog row of a
  /// file whose bytes stay on the owner's device. Who owns the collection
  /// knows where each one is; the archive never says (a phone's folders are
  /// its own business).
  /// `dir`: the folder it is in ('' the top, else ending in '/'), so one
  /// folder's files are a keyed read in a catalog of millions.
  static const String _refsTable = 'CREATE TABLE IF NOT EXISTS xprs_refs ('
      'path TEXT PRIMARY KEY, size INTEGER, sha256 BLOB, since_generation INTEGER, dir TEXT)';

  /// Each folder of the files listed by reference with how many files are
  /// under it and how many bytes they weigh (all levels; '' is the whole
  /// collection), counted as they are listed: browsing, counting and
  /// weighing never scan the catalog.
  static const String _dirsTable = 'CREATE TABLE IF NOT EXISTS xprs_dirs ('
      'dir TEXT PRIMARY KEY, parent TEXT, name TEXT, files INTEGER, bytes INTEGER)';

  /// The questions asked of them by hash, by version and by folder are keyed.
  static const List<String> _refsIndexes = [
    'CREATE INDEX IF NOT EXISTS xprs_refs_sha ON xprs_refs (sha256)',
    'CREATE INDEX IF NOT EXISTS xprs_refs_gen ON xprs_refs (since_generation)',
    'CREATE INDEX IF NOT EXISTS xprs_refs_dir ON xprs_refs (dir, path)',
    'CREATE INDEX IF NOT EXISTS xprs_dirs_parent ON xprs_dirs (parent, name)',
  ];

  /// The folder [path] is in: '' at the top, else ending in '/'.
  static String _dirOf(String path) {
    final i = path.lastIndexOf('/');
    return i < 0 ? '' : path.substring(0, i + 1);
  }

  /// Whether this archive has the references table (one made before it
  /// lists only the files inside). Asked once per reader.
  bool? _hasRefs;
  bool? _hasVersion;

  bool? _hasDirs;

  bool? _hasBytes;

  /// Whether the folders are weighed too (xprs_dirs.bytes; a catalog
  /// counted before 2026-12-09 counts files only until it is weighed,
  /// [weigh]).
  Future<bool> _weighed() async {
    final known = _hasBytes;
    if (known != null) return known;
    if (!await _dirs()) return _hasBytes = false;
    try {
      await (await _db()).execute('SELECT bytes FROM xprs_dirs LIMIT 1');
      return _hasBytes = true;
    } catch (_) {
      return _hasBytes = false;
    }
  }

  /// Whether the folders of the references are counted (xprs_dirs).
  Future<bool> _dirs() async {
    final known = _hasDirs;
    if (known != null) return known;
    try {
      await (await _db()).execute('SELECT 1 FROM xprs_dirs LIMIT 1');
      return _hasDirs = true;
    } catch (_) {
      return _hasDirs = false;
    }
  }

  /// Whether the references carry each file's own version
  /// (xprs_refs.version, 2026-12-09; before it every file counts as 1).
  Future<bool> _versioned() async {
    final known = _hasVersion;
    if (known != null) return known;
    if (!await _refs()) return _hasVersion = false;
    try {
      await (await _db()).execute('SELECT version FROM xprs_refs LIMIT 1');
      return _hasVersion = true;
    } catch (_) {
      return _hasVersion = false;
    }
  }

  Future<bool> _refs() async {
    final known = _hasRefs;
    if (known != null) return known;
    try {
      await (await _db()).execute('SELECT 1 FROM xprs_refs LIMIT 1');
      return _hasRefs = true;
    } catch (_) {
      return _hasRefs = false;
    }
  }

  /// The catalog rows matching [where] (over `f.path`, with [params]):
  /// the files inside and those listed by reference, with their metadata,
  /// by path. Each half keeps its own index; [tail] follows the union
  /// (`ORDER BY path LIMIT ?`).
  Future<List<List<Object?>>> _catalog(String where, List<Object?> params,
      {String tail = 'ORDER BY 1', bool packedOnly = false}) async {
    final db = await _db();
    const cols = _cols;
    var q = 'SELECT $cols, 0 FROM zx_files f LEFT JOIN zx_meta m ON m.sha256 = f.sha256 '
        "WHERE f.kind = 'file' AND $where";
    var p = [...params];
    if (!packedOnly && await _refs()) {
      q += ' UNION ALL SELECT $cols, 1 FROM xprs_refs f '
          'LEFT JOIN zx_meta m ON m.sha256 = f.sha256 WHERE $where';
      p = [...params, ...params];
    }
    final r = await db.execute('$q $tail', p);
    return [for (final row in r.rows) row];
  }

  /// The columns of a catalog row (see [_entryOf]).
  static const String _cols =
      'f.path, f.size, f.sha256, f.since_generation, m.title, m.description, m.tags';

  CollectionEntry _entryOf(List<Object?> row) => CollectionEntry(
        path: row[0] as String,
        size: (row[1] as num?)?.toInt() ?? 0,
        shaHex: _hexOf(row[2]),
        sinceGeneration: (row[3] as num?)?.toInt() ?? 0,
        title: row[4] as String?,
        description: row[5] as String?,
        tags: _tagsOf(row[6]),
        byRef: row[7] == 1,
      );

  /// The hash (hex) of the piece list of the file at [path] as its owner
  /// signed it, or null (a small file, or one listed before 2026-12-27).
  Future<String?> pieceListOf(String path) async {
    if (!await _refs()) return null;
    try {
      final r = await (await _db())
          .execute('SELECT ph FROM xprs_refs WHERE path = ? LIMIT 1', [path]);
      final v = r.rows.firstOrNull?[0];
      return v == null ? null : _hexOf(v);
    } catch (_) {
      return null; // a catalog without the column
    }
  }

  /// Every file under [prefix] ('' the whole torrent), in the order of
  /// their paths, a page at a time after [after].
  Future<List<CollectionEntry>> filesUnder(String prefix,
      {String after = '', int limit = 500}) async {
    final p = prefix.isEmpty || prefix.endsWith('/') ? prefix : '$prefix/';
    final rows = await _catalog(
        'f.path ${after.isEmpty ? '>=' : '>'} ?${p.isEmpty ? '' : ' AND f.path < ?'}',
        [
          after.isEmpty ? p : after,
          // '0' follows '/': everything under the folder and nothing else.
          if (p.isNotEmpty) '${p.substring(0, p.length - 1)}0',
        ],
        tail: 'ORDER BY 1 LIMIT $limit');
    return [
      for (final r in rows)
        if (r[0] != '.collection.json') _entryOf(r)
    ];
  }

  /// Lists [refs] by reference, in one version signed by [signKey]: each
  /// file's path in the collection, size and hash (hex). A path listed
  /// before is replaced, by reference or inside. The folders' counts grow
  /// by the paths not listed before, their weights by the bytes added (a
  /// replaced file by the difference).
  ///
  /// [pieceLists]: by path, the hash (hex) of the file's piece list
  /// (XPRS.md 7.7.2), for files large enough to have one: signed with the
  /// version, it lets a reader check every piece on its own, whoever it
  /// came from.
  ///
  /// [note] writes in the same version what was written: the files that are new
  /// or have another content, and whether the list had none before. Not called
  /// when there are none, nor for a catalog from before the folder counts.
  Future<void> addRefs(List<({String path, int size, String shaHex})> refs,
          {required String signKey,
          Map<String, String> pieceLists = const {},
          Future<void> Function(ZxDatabaseAsync db, List<CollectionWritten> wrote, bool first)? note}) =>
      _serial(() async {
        if (refs.isEmpty) return;
        // A catalog from before the folder counts (2026-12-02) stays as it
        // is: its folders are counted by a grouped query when browsed.
        final legacy = await _refs() && !await _dirs();
        // One counted but not weighed (before 2026-12-09) is weighed in
        // this version, once.
        final unweighed = !legacy && await _dirs() && !await _weighed();
        final unversioned = !legacy && !await _versioned();
        final db = await ZxDatabaseAsync.open(path,
            options: _options(signKey));
        try {
          final g = generation + 1;
          await db.execute('BEGIN');
          if (!legacy) {
            await db.execute(_refsTable);
            await db.execute(_dirsTable);
            for (final q in _refsIndexes) {
              await db.execute(q);
            }
            if (unweighed) await _weighIn(db);
            if (unversioned) {
              try {
                await db.execute('ALTER TABLE xprs_refs ADD COLUMN version INTEGER');
              } catch (_) {
                // Added already (a version that wrote it before this reader looked).
              }
            }
            if (pieceLists.isNotEmpty) {
              try {
                await db.execute('ALTER TABLE xprs_refs ADD COLUMN ph BLOB');
              } catch (_) {/* it has it */}
            }
          }
          final grew = <String, ({int files, int bytes})>{};
          final wrote = <CollectionWritten>[];
          final first = note != null && !legacy &&
              (await db.execute('SELECT 1 FROM xprs_refs LIMIT 1')).rows.isEmpty;
          // Many rows a statement: each is a round trip to the store's
          // worker, and one row at a time cost five times as much.
          for (var i = 0; i < refs.length; i += 100) {
            final rows = refs.skip(i).take(100).toList();
            if (legacy) {
              await db.execute(
                  'INSERT OR REPLACE INTO xprs_refs (path, size, sha256, since_generation) VALUES '
                  '${List.filled(rows.length, '(?, ?, ?, ?)').join(', ')}',
                  [for (final r in rows) ...[r.path, r.size, _bytesOfHex(r.shaHex), g]]);
              continue;
            }
            // A folder at a time: what it lists already of these paths is
            // one keyed range (dir, path), so the new ones and the bytes a
            // replaced one changes by are known before anything is written.
            final byDir = <String, List<({String path, int size, String shaHex})>>{};
            for (final r in rows) {
              (byDir[_dirOf(r.path)] ??= []).add(r);
            }
            for (final MapEntry(key: dir, value: some) in byDir.entries) {
              var lo = some.first.path, hi = lo;
              for (final r in some) {
                if (r.path.compareTo(lo) < 0) lo = r.path;
                if (r.path.compareTo(hi) > 0) hi = r.path;
              }
              // Each file's own version: 1 when first listed, one more each
              // time its content changes. The same content listed again (a
              // file touched, not changed) is left as it was: no new
              // version of it, no news for its followers.
              final had = <String, ({int size, String sha, int version})>{
                for (final row in (await db.execute(
                        'SELECT path, size, sha256, version FROM xprs_refs '
                        'WHERE dir = ? AND path >= ? AND path <= ?',
                        [dir, lo, hi]))
                    .rows)
                  row[0] as String: (
                    size: (row[1] as num?)?.toInt() ?? 0,
                    sha: _hexOf(row[2]),
                    version: (row[3] as num?)?.toInt() ?? 1,
                  ),
              };
              var added = 0, bytes = 0;
              final write = <({String path, int size, String shaHex, int version})>[];
              final seen = <String>{};
              for (final r in some.reversed) {
                // The last of a path in the batch is the one that counts.
                if (!seen.add(r.path)) continue;
                final was = had[r.path];
                if (was != null && was.sha == r.shaHex && was.size == r.size) continue;
                if (was == null) added++;
                bytes += r.size - (was?.size ?? 0);
                write.add((path: r.path, size: r.size, shaHex: r.shaHex, version: (was?.version ?? 0) + 1));
                if (note != null) wrote.add((path: r.path, size: r.size, shaHex: r.shaHex, was: was?.sha ?? ''));
              }
              if (write.isEmpty) continue;
              await db.execute(
                  'INSERT OR REPLACE INTO xprs_refs (path, size, sha256, since_generation, dir, version) VALUES '
                  '${List.filled(write.length, '(?, ?, ?, ?, ?, ?)').join(', ')}',
                  [for (final r in write) ...[r.path, r.size, _bytesOfHex(r.shaHex), g, dir, r.version]]);
              for (final r in write) {
                final ph = pieceLists[r.path];
                if (ph == null) continue;
                await db.execute('UPDATE xprs_refs SET ph = ? WHERE path = ?',
                    [_bytesOfHex(ph), r.path]);
              }
              if (added == 0 && bytes == 0) continue;
              // The change counts in every folder above them, and the top.
              var d = dir;
              while (true) {
                final w = grew[d];
                grew[d] = (files: (w?.files ?? 0) + added, bytes: (w?.bytes ?? 0) + bytes);
                if (d.isEmpty) break;
                d = _dirOf(d.substring(0, d.length - 1));
              }
            }
          }
          // Each folder touched: made when new, then its count and weight
          // grown (two keyed writes; a batch touches a few hundred folders
          // at most).
          for (final MapEntry(key: d, value: n) in grew.entries) {
            final parent = d.isEmpty ? null : _dirOf(d.substring(0, d.length - 1));
            await db.execute(
                'INSERT OR IGNORE INTO xprs_dirs (dir, parent, name, files, bytes) VALUES (?, ?, ?, 0, 0)',
                [d, parent, d.isEmpty ? '' : d.substring(parent!.length, d.length - 1)]);
            await db.execute(
                'UPDATE xprs_dirs SET files = files + ?, bytes = coalesce(bytes, 0) + ? WHERE dir = ?',
                [n.files, n.bytes, d]);
          }
          if (wrote.isNotEmpty) await note!(db, wrote, first);
          await db.execute('COMMIT');
        } finally {
          await db.close();
        }
        _hasRefs = null;
        _hasVersion = null;
        await _afterWrite();
      });

  /// Weighs a catalog counted before its folders were weighed: the
  /// column, then every folder's bytes from one grouped pass over the
  /// references (once, inside the version that writes it).
  static Future<void> _weighIn(ZxDatabaseAsync db) async {
    try {
      await db.execute('ALTER TABLE xprs_dirs ADD COLUMN bytes INTEGER');
    } catch (_) {
      // Added already (a version that wrote it before this reader looked).
    }
    final own = <String, int>{
      for (final row in (await db.execute('SELECT dir, SUM(size) FROM xprs_refs GROUP BY dir')).rows)
        (row[0] as String?) ?? '': (row[1] as num?)?.toInt() ?? 0,
    };
    final total = <String, int>{};
    for (final MapEntry(key: dir, value: n) in own.entries) {
      var d = dir;
      while (true) {
        total[d] = (total[d] ?? 0) + n;
        if (d.isEmpty) break;
        d = _dirOf(d.substring(0, d.length - 1));
      }
    }
    for (final MapEntry(key: d, value: n) in total.entries) {
      await db.execute('UPDATE xprs_dirs SET bytes = ? WHERE dir = ?', [n, d]);
    }
  }

  /// Weighs the folders of a catalog counted before they were weighed, in
  /// one version signed by [signKey]; false when there is nothing to weigh
  /// (weighed already, or no counted folders).
  Future<bool> weigh({required String signKey}) => _serial(() async {
        if (!await _dirs() || await _weighed()) return false;
        final db = await ZxDatabaseAsync.open(path,
            options: _options(signKey));
        try {
          await db.execute('BEGIN');
          await _weighIn(db);
          await db.execute('COMMIT');
        } finally {
          await db.close();
        }
        await _afterWrite();
        return true;
      });

  /// Whether the folders' weights are known (a counted catalog from before
  /// 2026-12-09 says no until [weigh]).
  Future<bool> weighed() async => !await _dirs() || await _weighed();

  /// The entry that names the collection; written in version 1, so the id
  /// (the bytes of version 1) says what the collection was made as.
  static const String descriptorPath = '.collection.json';

  final String path;
  final ZxArchive _archive;
  ZxDatabaseAsync? _reader;
  Future<void> _tail = Future<void>.value();

  /// The newest version (generation) of the archive.
  int get generation => _archive.numVersions;

  static final StreamController<({String path, int generation})> _versions =
      StreamController.broadcast();

  /// Each new version written by a book in this process (an edit, or a
  /// keeper's tail fetch through [reload]): whoever serves that file looks
  /// again (XprsServedCollection). An event, not a watch on the file.
  static Stream<({String path, int generation})> get versions => _versions.stream;

  /// Makes a new collection at [path], sealed by [signKey] (an nsec or 64
  /// hex digits), which becomes its admin.
  static Future<XprsCollectionBook> create(String path,
      {required String name,
      String description = '',
      required String signKey}) async {
    final tmp = await Directory.systemTemp.createTemp('xprs_collection_');
    try {
      final d = File('${tmp.path}/collection.json');
      await d.writeAsString(jsonEncode({
        'format': 'xprs-collection/1',
        'name': name,
        if (description.isNotEmpty) 'description': description,
      }));
      final a = await ZxArchive.create(
          path, [ZxSource(d.path, storedAs: descriptorPath)],
          options: ZxOptions(signKey: signKey));
      // The metadata tables live in the archive's database, made now so
      // every later commit is an ordinary one.
      final db = await ZxDatabaseAsync.open(path,
          create: true, options: _options(signKey));
      try {
        await db.execute(_refsTable);
        await db.execute(_dirsTable);
        for (final q in _refsIndexes) {
          await db.execute(q);
        }
      } finally {
        await db.close();
      }
      await a.reload();
      return XprsCollectionBook._(path, a);
    } finally {
      await tmp.delete(recursive: true);
    }
  }

  /// Opens the collection at [path].
  static Future<XprsCollectionBook> open(String path) async =>
      XprsCollectionBook._(path, await ZxArchive.open(path));

  /// Named 'fast': store options alone mean zx's strongest compressor
  /// (performance.md 8.47).
  /// '' signs nothing: a copy of this device's own, which nobody else reads.
  static ZxDbStoreOptions _options(String signKey) =>
      ZxDbStoreOptions(signer: signKey.isEmpty ? null : parseSecretKey(signKey), compression: 'fast');
  static String? _keyOr(String signKey) => signKey.isEmpty ? null : signKey;

  /// Runs [op] after every edit queued before it (one writer per file).
  Future<T> _serial<T>(Future<T> Function() op) {
    final run = _tail.then((_) => WorkInHand.run('collection-edit', op));
    _tail = run.then((_) {}, onError: (_) {});
    return run;
  }

  Future<void> _afterWrite({bool tell = true}) async {
    await _archive.reload();
    _length = _lengthOf(path);
    final r = _reader;
    if (r != null) await r.resetSql();
    _hasRefs = null;
    _hasDirs = null;
    _hasBytes = null;
    if (tell) _versions.add((path: File(path).absolute.path, generation: generation));
  }

  /// Looks at the file again after another writer grew it (a keeper that
  /// fetched a new tail). [tell]: say so on [versions] (false for a book
  /// that only follows a version another book announced).
  Future<void> reload({bool tell = true}) => _serial(() => _afterWrite(tell: tell));

  /// Reads the file again when it is not the length this book last read
  /// (another process wrote a version: the CLI, a keeper elsewhere), and
  /// says so on [versions]. True when it did.
  Future<bool> catchUp() async {
    if (_lengthOf(path) == _length) return false;
    await reload();
    return true;
  }

  /// Adds or replaces files: each `(file on disk, path in the collection)`.
  Future<void> add(List<(String, String)> files, {required String signKey}) =>
      _serial(() async {
        await _archive.add(
            [for (final (disk, at) in files) ZxSource(disk, storedAs: at)],
            options: ZxOptions(signKey: signKey));
        await _afterWrite();
      });

  /// Removes [paths] (a folder with everything below it).
  Future<void> remove(List<String> paths, {required String signKey}) =>
      _serial(() async {
        await _archive.delete(paths, signKey: _keyOr(signKey));
        await _afterWrite();
      });

  /// Moves [from] to [to] (a folder with everything below it).
  Future<void> rename(String from, String to, {required String signKey}) =>
      _serial(() async {
        await _archive.rename(from, to, signKey: _keyOr(signKey));
        await _afterWrite();
      });

  /// Describes the file at [filePath] (it must be in the collection).
  Future<void> setMeta(String filePath, CollectionMeta meta,
          {required String signKey}) =>
      _serial(() async {
        final e = (await entries(prefix: filePath))
            .where((x) => x.path == filePath)
            .firstOrNull;
        if (e == null) throw StateError('$filePath is not in the collection');
        final db = await ZxDatabaseAsync.open(path,
            options: _options(signKey));
        try {
          await db.execute(
              'INSERT OR REPLACE INTO zx_meta '
              '(sha256, path, size, title, description, mime, tags) '
              'VALUES (?, ?, ?, ?, ?, ?, ?)',
              [
                _bytesOfHex(e.shaHex),
                e.path,
                e.size,
                meta.title,
                meta.description,
                meta.mime,
                jsonEncode(meta.tags),
              ]);
        } finally {
          await db.close();
        }
        await _afterWrite();
      });

  /// Removed files listed by reference: what each version took out, so a
  /// follower's [changesSince] says so (the rows themselves are gone).
  static const String _goneTable = 'CREATE TABLE IF NOT EXISTS xprs_gone ('
      'path TEXT PRIMARY KEY, generation INTEGER, sha256 BLOB, size INTEGER)';

  /// Takes [paths] (files listed by reference) out of the catalog, in one
  /// version signed by [signKey]: their rows, what was said of them, their
  /// thumbnails when no other path has the same content, and their share of
  /// every folder's count and weight. A path not listed is ignored. [note]
  /// writes in the same version how many were taken out.
  Future<int> removeRefs(List<String> paths,
          {required String signKey, Future<void> Function(ZxDatabaseAsync db, int removed)? note}) =>
      _serial(() async {
        if (paths.isEmpty || !await _refs() || !await _dirs()) return 0;
        final db = await ZxDatabaseAsync.open(path,
            options: _options(signKey));
        var removed = 0;
        try {
          final g = generation + 1;
          await db.execute('BEGIN');
          await db.execute(_goneTable);
          final shrank = <String, ({int files, int bytes})>{};
          for (final p in paths.toSet()) {
            final r = (await db.execute(
                    'SELECT size, sha256 FROM xprs_refs WHERE path = ? LIMIT 1', [p]))
                .rows;
            if (r.isEmpty) continue;
            final size = (r.first[0] as num?)?.toInt() ?? 0;
            final sha = r.first[1];
            await db.execute('DELETE FROM xprs_refs WHERE path = ?', [p]);
            await db.execute(
                'INSERT OR REPLACE INTO xprs_gone (path, generation, sha256, size) VALUES (?, ?, ?, ?)',
                [p, g, sha, size]);
            // The same content elsewhere keeps its description and thumbnail.
            final still = (await db.execute(
                    'SELECT path FROM xprs_refs WHERE sha256 = ? LIMIT 1', [sha]))
                .rows;
            if (still.isEmpty) {
              await db.execute('DELETE FROM zx_meta WHERE sha256 = ?', [sha]);
              await db.execute("DELETE FROM zx_media WHERE sha256 = ? AND kind = 'thumbnail'", [sha]);
            }
            removed++;
            var d = _dirOf(p);
            while (true) {
              final w = shrank[d];
              shrank[d] = (files: (w?.files ?? 0) + 1, bytes: (w?.bytes ?? 0) + size);
              if (d.isEmpty) break;
              d = _dirOf(d.substring(0, d.length - 1));
            }
          }
          for (final MapEntry(key: d, value: n) in shrank.entries) {
            await db.execute(
                'UPDATE xprs_dirs SET files = files - ?, bytes = coalesce(bytes, 0) - ? WHERE dir = ?',
                [n.files, n.bytes, d]);
            // A folder left empty is no folder (the top stays).
            if (d.isNotEmpty) {
              await db.execute('DELETE FROM xprs_dirs WHERE dir = ? AND files <= 0', [d]);
            }
          }
          if (removed == 0) {
            await db.execute('ROLLBACK');
            return 0;
          }
          await note?.call(db, removed);
          await db.execute('COMMIT');
        } finally {
          await db.close();
        }
        await _afterWrite();
        return removed;
      });

  /// Runs [fn] on the tables of this list in one version signed by [signKey],
  /// with the number of that version (torrent_fold_io.dart: changes of several
  /// people). The tables are as [addRefs] has them. Null from [fn]: nothing to
  /// write, no version.
  Future<T?> edit<T>(String signKey, Future<T?> Function(ZxDatabaseAsync db, int generation) fn) =>
      _serial(() async {
        if (await _refs() && !await _dirs()) {
          throw StateError('this torrent uses an old list format that does not support team editing');
        }
        final unweighed = await _dirs() && !await _weighed();
        final unversioned = !await _versioned();
        final db = await ZxDatabaseAsync.open(path, options: _options(signKey));
        final T? out;
        try {
          await db.execute('BEGIN');
          await db.execute(_refsTable);
          await db.execute(_dirsTable);
          for (final q in _refsIndexes) {
            await db.execute(q);
          }
          if (unweighed) await _weighIn(db);
          for (final c in [if (unversioned) 'version INTEGER', 'ph BLOB']) {
            try {
              await db.execute('ALTER TABLE xprs_refs ADD COLUMN $c');
            } catch (_) {/* it has it */}
          }
          await db.execute(_goneTable);
          out = await fn(db, generation + 1);
          await db.execute(out == null ? 'ROLLBACK' : 'COMMIT');
        } finally {
          await db.close();
        }
        if (out == null) return null;
        _hasRefs = null;
        _hasVersion = null;
        await _afterWrite();
        return out;
      });

  /// Rows of a question to the tables of this list, none when it has no such
  /// table.
  Future<List<List<Object?>>> ask(String sql, [List<Object?> params = const []]) async {
    try {
      return [for (final r in (await (await _db()).execute(sql, params)).rows) r];
    } catch (_) {
      return const [];
    }
  }

  /// Keeps [thumbs] (by the picture's SHA-256, hex) in the catalog's
  /// `zx_media` as kind `thumbnail`, in one version signed by [signKey].
  Future<void> addThumbs(List<({String shaHex, Uint8List jpg, int width, int height})> thumbs,
          {required String signKey}) =>
      _serial(() async {
        if (thumbs.isEmpty) return;
        final db = await ZxDatabaseAsync.open(path,
            options: _options(signKey));
        try {
          await db.execute('BEGIN');
          for (final t in thumbs) {
            await db.execute(
                'INSERT OR REPLACE INTO zx_media (sha256, kind, n, width, height, mime, data) '
                "VALUES (?, 'thumbnail', 0, ?, ?, 'image/jpeg', ?)",
                [_bytesOfHex(t.shaHex), t.width, t.height, t.jpg]);
          }
          await db.execute('COMMIT');
        } finally {
          await db.close();
        }
        // Not told as a new version per batch: each would be announced
        // (signed, deposited). The job tells once when it ends (the shelf's
        // `reload`).
        await _afterWrite(tell: false);
      });

  /// The thumbnail of the picture with SHA-256 [shaHex], or null.
  Future<Uint8List?> thumbOf(String shaHex) async {
    try {
      final r = await (await _db()).execute(
          "SELECT data FROM zx_media WHERE sha256 = ? AND kind = 'thumbnail' AND n = 0 LIMIT 1",
          [_bytesOfHex(shaHex)]);
      final v = r.rows.firstOrNull?.first;
      return v is Uint8List ? v : (v is List<int> ? Uint8List.fromList(v) : null);
    } catch (_) {
      return null;
    }
  }

  /// The pictures that have a thumbnail (SHA-256, hex), at most [max].
  Future<Set<String>> thumbedAll({int max = 5000}) async {
    try {
      final r = await (await _db()).execute(
          "SELECT sha256 FROM zx_media WHERE kind = 'thumbnail' LIMIT ?", [max]);
      return {for (final row in r.rows) _hexOf(row[0])};
    } catch (_) {
      return {};
    }
  }

  /// Which of [shas] (hex) have a thumbnail: one keyed read each.
  Future<Set<String>> thumbed(Iterable<String> shas) async {
    final out = <String>{};
    try {
      final db = await _db();
      for (final s in shas) {
        if (s.isEmpty) continue;
        final r = await db.execute(
            "SELECT 1 FROM zx_media WHERE sha256 = ? AND kind = 'thumbnail' AND n = 0 LIMIT 1",
            [_bytesOfHex(s)]);
        if (r.rows.isNotEmpty) out.add(s);
      }
    } catch (_) {}
    return out;
  }

  /// Adds and removes maintainers (npubs); only the admin's key may.
  /// Maintainers sign edits of their own (the write rule `maintainers`).
  Future<void> setMaintainers(
          {required String adminKey,
          List<String> add = const [],
          List<String> remove = const []}) =>
      _serial(() async {
        await _archive.sign(adminKey,
            addMaintainers: add,
            removeMaintainers: remove,
            rule: ZxWriteRule.maintainers);
        await _afterWrite();
      });

  /// The seals of every version, newest first, as checked.
  Future<List<ZxGenerationSeal>> seals() => _archive.seals(full: true);

  /// The admin of the newest version (npub), or null when unsealed.
  Future<String?> admin() async {
    final s = await seals();
    for (final g in s) {
      final p = g.policy;
      if (p != null) return npubEncode(p.admin);
    }
    return null;
  }

  Future<ZxDatabaseAsync> _db() async =>
      _reader ??= await ZxDatabaseAsync.open(path, readOnly: true);

  /// The files under [prefix] ('' for all, a folder ends with '/'), with
  /// their metadata, sorted by path. The descriptor is not a file of the
  /// collection.
  ///
  /// [packedOnly]: only the files inside the archive (what a holder reads
  /// out of it), not those listed by reference, which may be millions.
  Future<List<CollectionEntry>> entries({String prefix = '', bool packedOnly = false}) async {
    final rows = await _catalog('f.path >= ? AND f.path < ?', [prefix, '$prefix\u{10FFFF}'],
        packedOnly: packedOnly);
    return [
      for (final row in rows)
        if (row[0] != descriptorPath && collectionPathUnder(row[0] as String, prefix))
          _entryOf(row),
    ];
  }

  /// What the described files under [prefix] are said to be (zx_meta,
  /// what [setMeta] wrote): each with a title or a description, by hash
  /// (hex), at most [max]. One keyed range read; a collection nobody
  /// described answers nothing.
  Future<List<({String shaHex, String path, CollectionMeta meta})>> described(
      {String prefix = '', int max = 5000}) async {
    final db = await _db();
    try {
      final r = await db.execute(
          'SELECT sha256, path, title, description, tags FROM zx_meta '
          'WHERE path >= ? AND path < ? AND (title IS NOT NULL OR description IS NOT NULL) LIMIT ?',
          [prefix, '$prefix\u{10FFFF}', max]);
      return [
        for (final row in r.rows)
          (
            shaHex: _hexOf(row[0]),
            path: '${row[1] ?? ''}',
            meta: CollectionMeta(
                title: row[2] as String?, description: row[3] as String?, tags: _tagsOf(row[4])),
          ),
      ];
    } catch (_) {
      return const []; // no zx_meta yet: nothing was described
    }
  }

  /// One folder level under [prefix] ('' or a folder ending in '/'): the
  /// folders directly in it with how many files each holds and what they
  /// weigh (`bytes`, all levels under it; absent while a catalog from
  /// before 2026-12-09 is not weighed yet), then its files
  /// by name, at most [max] rows together; `more` when some were left out.
  /// Asked of the catalog, not built from it: a folder of millions costs a
  /// grouped count in the reader's worker, never a list in memory.
  Future<Map<String, Object?>> level(String prefix, {int max = 200}) async {
    final p = prefix.isEmpty || prefix.endsWith('/') ? prefix : '$prefix/';
    final n = p.length + 1;
    const rest = 'substr(f.path, ?)';
    final range = [p, '$p\u{10FFFF}'];
    final db = await _db();
    final folders = <String, int>{};
    final weights = <String, int>{};
    var weighed = true;
    void weigh(String d, Object? n) {
      if (n == null) {
        weighed = false;
        return;
      }
      weights[d] = (weights[d] ?? 0) + (n as num).toInt();
    }

    Future<void> group(String from, String kind) async {
      final r = await db.execute(
          'SELECT substr($rest, 1, instr($rest, \'/\') - 1) AS d, COUNT(*), SUM(f.size) FROM $from f '
          'WHERE $kind f.path >= ? AND f.path < ? AND instr($rest, \'/\') > 0 GROUP BY d',
          [n, n, ...range, n]);
      for (final row in r.rows) {
        final d = row[0] as String;
        folders[d] = (folders[d] ?? 0) + (row[1] as num).toInt();
        weigh(d, row[2] ?? 0);
      }
    }

    // The files inside the archive are few (submissions accepted): grouped.
    await group('zx_files', "f.kind = 'file' AND");
    final counted = await _dirs();
    if (counted) {
      // The references' folders as counted when they were listed.
      final w = await _weighed();
      final r = await db.execute(
          'SELECT name, files${w ? ', bytes' : ''} FROM xprs_dirs WHERE parent = ? '
          'ORDER BY name LIMIT ${max + 1}',
          [p]);
      for (final row in r.rows) {
        final d = row[0] as String;
        folders[d] = (folders[d] ?? 0) + (row[1] as num).toInt();
        weigh(d, w ? row[2] : null);
      }
    } else if (await _refs()) {
      await group('xprs_refs', '');
    }
    final names = folders.keys.toList()..sort();
    final room = max - (names.length < max ? names.length : max);
    final directly = 'f.path >= ? AND f.path < ? AND instr(substr(f.path, ?), \'/\') = 0';
    final files = room <= 0
        ? const <List<Object?>>[]
        : counted
            ? [
                ...await _catalog(directly, [...range, n],
                    tail: 'ORDER BY 1 LIMIT ${room + 1}', packedOnly: true),
                ...[
                  for (final row in (await db.execute(
                          'SELECT $_cols, 1 FROM xprs_refs f LEFT JOIN zx_meta m ON m.sha256 = f.sha256 '
                          'WHERE f.dir = ? ORDER BY f.path LIMIT ${room + 1}',
                          [p]))
                      .rows)
                    row,
                ],
              ]
            : await _catalog(directly, [...range, n], tail: 'ORDER BY 1 LIMIT ${room + 1}');
    final listed = [
      for (final row in files)
        if (row[0] != descriptorPath) _entryOf(row),
    ]..sort((a, b) => a.path.compareTo(b.path));
    return {
      'folders': [
        for (final d in names.take(max))
          {'name': d, 'files': folders[d], if (weighed) 'bytes': weights[d] ?? 0},
      ],
      'files': [
        for (final e in listed.take(room < 0 ? 0 : room))
          {
            'path': e.path,
            'name': e.path.substring(p.length),
            'size': e.size,
            'ref': xprsFileRefOf(e.shaHex, e.ext),
            if (e.title != null) 'title': e.title,
          },
      ],
      'more': names.length > max || listed.length > room,
    };
  }

  /// How many files the collection holds (the descriptor not counted).
  Future<int> count() async {
    final db = await _db();
    final r = await db.execute(
        "SELECT COUNT(*) FROM zx_files WHERE kind = 'file' AND path <> ?", [descriptorPath]);
    var n = r.rows.isEmpty ? 0 : (r.rows.first[0] as num).toInt();
    if (await _dirs()) {
      // Counted as they were listed: one keyed read, not a scan of millions.
      final q = await db.execute("SELECT files FROM xprs_dirs WHERE dir = '' LIMIT 1");
      n += q.rows.isEmpty ? 0 : (q.rows.first[0] as num).toInt();
    } else if (await _refs()) {
      final q = await db.execute('SELECT COUNT(*) FROM xprs_refs');
      n += q.rows.isEmpty ? 0 : (q.rows.first[0] as num).toInt();
    }
    return n;
  }

  /// What the collection's files weigh together (the descriptor not
  /// counted): the files inside summed, the references' top folder read.
  /// Null while a catalog from before 2026-12-09 is not weighed yet.
  Future<int?> bytes() async {
    final db = await _db();
    final r = await db.execute(
        "SELECT SUM(size) FROM zx_files WHERE kind = 'file' AND path <> ?", [descriptorPath]);
    var n = r.rows.isEmpty ? 0 : ((r.rows.first[0] as num?)?.toInt() ?? 0);
    if (await _dirs()) {
      if (!await _weighed()) return null;
      final q = await db.execute("SELECT bytes FROM xprs_dirs WHERE dir = '' LIMIT 1");
      n += q.rows.isEmpty ? 0 : ((q.rows.first[0] as num?)?.toInt() ?? 0);
    } else if (await _refs()) {
      final q = await db.execute('SELECT SUM(size) FROM xprs_refs');
      n += q.rows.isEmpty ? 0 : ((q.rows.first[0] as num?)?.toInt() ?? 0);
    }
    return n;
  }

  /// The files whose paths lie in [lo, hi), with their metadata: one
  /// keyed range of the catalog.
  Future<List<CollectionEntry>> _range(String lo, String hi) async {
    final rows = await _catalog('f.path >= ? AND f.path < ?', [lo, hi]);
    return [
      for (final row in rows)
        if (row[0] != descriptorPath) _entryOf(row),
    ];
  }

  /// The path of the file whose SHA-256 starts with [prefix] (a torrent
  /// reference carries six bytes of it, `@X6ABCD-1F3A9C04B2E7`), or null
  /// when none does or the prefix is shorter than four bytes. A keyed range
  /// of the hash, not a scan of the catalog; the lowest path when two share
  /// the prefix.
  Future<String?> pathOfSha(List<int> prefix) async {
    if (prefix.length < 4 || prefix.length > 32) return null;
    final lo = Uint8List.fromList(prefix);
    final hi = Uint8List.fromList(prefix);
    var i = hi.length - 1;
    while (i >= 0 && hi[i] == 0xff) {
      hi[i] = 0;
      i--;
    }
    final open = i < 0; // all 0xff: no upper bound
    if (!open) hi[i]++;
    final rows = await _catalog(
        open ? 'f.sha256 >= ?' : 'f.sha256 >= ? AND f.sha256 < ?', [lo, if (!open) hi],
        tail: 'ORDER BY 1 LIMIT 2');
    for (final row in rows) {
      final path = row[0] as String?;
      if (path != null && path != descriptorPath) return path;
    }
    return null;
  }

  /// Is a file called [path] in it?
  Future<bool> has(String path) async =>
      (await _catalog('f.path = ?', [path], tail: 'LIMIT 1')).isNotEmpty;

  /// The folder names directly under [prefix], as [level] lists them.
  Future<List<String>> _folderNames(String prefix) async => [
        for (final f in ((await level(prefix, max: 1000))['folders'] as List? ?? const []))
          '${(f as Map)['name']}',
      ];

  /// The files directly in folder [dir] whose name [torrentRefName] writes
  /// as [name]. Keyed: the real name starts with the same letter or digit in
  /// either case, so two ranges on the folder's (dir, path) index find it;
  /// a name that starts otherwise (an accent, a '.') is looked for in the
  /// first [scan] files of the folder.
  Future<List<String>> _filesNamed(String dir, String name, {int scan = 2000}) async {
    final db = await _db();
    final out = <String>{};
    Future<void> look(String lo, String hi, int limit) async {
      final rows = [
        ...await _catalog("f.path >= ? AND f.path < ? AND instr(substr(f.path, ?), '/') = 0",
            [lo, hi, dir.length + 1],
            tail: 'ORDER BY 1 LIMIT $limit', packedOnly: true),
        if (await _refs())
          ...(await db.execute(
                  'SELECT path FROM xprs_refs WHERE dir = ? AND path >= ? AND path < ? '
                  'ORDER BY path LIMIT $limit',
                  [dir, lo, hi]))
              .rows,
      ];
      for (final row in rows) {
        final p = row[0] as String;
        if (p != descriptorPath && torrentRefName(p.substring(dir.length)) == name) out.add(p);
      }
    }

    final c = name[0];
    for (final first in {c, c.toLowerCase()}) {
      await look('$dir$first', '$dir${String.fromCharCode(first.codeUnitAt(0) + 1)}', scan);
    }
    if (out.isEmpty) await look(dir, '$dir\u{10FFFF}', scan);
    return out.toList()..sort();
  }

  /// Where reference [ref] (collection_ref.dart) leads in this catalog.
  /// A version: the file whose hash starts with it, or null once that
  /// content is not in it any more. A place: each name against the names
  /// really there (a reference writes them in capitals, anything else '-',
  /// so "Field day" and "field_day" read alike): folders first, and at the
  /// last name also files; alike names are tried in order of their real
  /// names. The first reading that uses every name wins ([whole]); else the
  /// deepest folder reached ([whole] false). Null: not even the first name
  /// is here. At most [steps] folders are looked into.
  ///
  /// A version no longer the present one is found in the archive's history
  /// ([pastOfSha]): [generation] then names the version of the archive to
  /// read it as ([saveAt]); 0 is the present.
  Future<({String path, bool file, bool whole, int generation})?> resolveRef(TorrentRef ref,
      {int steps = 64}) async {
    if (ref.version.isNotEmpty) {
      final hex = ref.version.toLowerCase();
      final prefix = [
        for (var i = 0; i < hex.length; i += 2) int.parse(hex.substring(i, i + 2), radix: 16),
      ];
      final at = await pathOfSha(prefix);
      if (at != null) return (path: at, file: true, whole: true, generation: 0);
      final past = await pastOfSha(prefix);
      return past == null ? null : (path: past.path, file: true, whole: true, generation: past.generation);
    }
    if (ref.names.isEmpty) return (path: '', file: false, whole: true, generation: 0);
    var budget = steps;
    String? nearest;
    var nearestDepth = 0;
    Future<({String path, bool file})?> walk(String prefix, int i) async {
      if (--budget < 0) return null;
      final name = ref.names[i];
      final last = i == ref.names.length - 1;
      for (final f in await _folderNames(prefix)) {
        if (torrentRefName(f) != name) continue;
        final at = '$prefix$f/';
        if (i + 1 > nearestDepth) {
          nearestDepth = i + 1;
          nearest = at;
        }
        if (last) return (path: at, file: false);
        final hit = await walk(at, i + 1);
        if (hit != null) return hit;
      }
      if (last) {
        final files = await _filesNamed(prefix, name);
        if (files.isNotEmpty) return (path: files.first, file: true);
      }
      return null;
    }

    final hit = await walk('', 0);
    if (hit != null) return (path: hit.path, file: hit.file, whole: true, generation: 0);
    final n = nearest;
    return n == null ? null : (path: n, file: false, whole: false, generation: 0);
  }

  /// The reference to [path] in the collection called [x6]: a folder (ending
  /// in '/') or a file by its place, or with [version] a file's present
  /// content (its hash). [exact] false: another name beside it reads the
  /// same, so the reference may open that one; a name with no letter or
  /// digit ends the reference at its parent (also not [exact]), and a file
  /// so named is given by its version.
  ///
  /// `address` is what is handed out: it carries the whole key, and for a
  /// version the whole hash.
  Future<({String ref, String address, bool exact})> refOf(String x6, String path, {bool version = false}) async {
    final id = x6.toUpperCase();
    final npub = await admin();
    final key = npub == null ? '' : NostrCrypto.decodeNpub(npub).toLowerCase();
    String address(TorrentRef r) => key.isEmpty
        ? '$r'
        : TorrentRef.ofKey(key, names: r.names, version: r.version).address;
    final file = path.isNotEmpty && !path.endsWith('/');
    if (file && version) {
      final f = (await _range(path, '$path\u{0}')).firstOrNull;
      if (f != null && f.shaHex.length >= 12) {
        final whole = f.shaHex.toUpperCase();
        return (
          ref: '${TorrentRef(id, version: whole.substring(0, 12))}',
          address: address(TorrentRef(id, version: whole)),
          exact: true
        );
      }
    }
    final parts = [for (final s in path.split('/')) if (s.isNotEmpty) s];
    final names = <String>[];
    for (final s in parts) {
      final n = torrentRefName(s);
      if (n.isEmpty) break;
      names.add(n);
    }
    if (file && names.length < parts.length) return refOf(x6, path, version: true);
    final ref = TorrentRef(id, names: names);
    if (names.length < parts.length) return (ref: '$ref', address: address(ref), exact: false);
    final to = await resolveRef(ref);
    return (ref: '$ref', address: address(ref), exact: to != null && to.whole && to.path == path);
  }

  /// The file at [filePath] with what the collection knows about it, and
  /// its companions (collectionCompanionsOf: subtitles, a cover, stills
  /// beside it). Null when the collection does not list it. Two keyed
  /// ranges of the catalog: the file, and the names that start with its
  /// stem in its folder.
  Future<({CollectionEntry file, List<CollectionEntry> companions})?> describe(
      String filePath) async {
    final main = (await _range(filePath, '$filePath\u{0}')).firstOrNull;
    if (main == null) return null;
    final slash = filePath.lastIndexOf('/');
    final name = filePath.substring(slash + 1);
    final dot = name.lastIndexOf('.');
    final stemPath = filePath.substring(0, slash + 1) + (dot <= 0 ? name : name.substring(0, dot));
    final near = await _range('$stemPath.', '$stemPath.\u{10FFFF}');
    final keep = collectionCompanionsOf(filePath, [for (final e in near) e.path]).toSet();
    return (file: main, companions: [for (final e in near) if (keep.contains(e.path)) e]);
  }

  /// The files that match [query], best first, at most [n]: zx's
  /// full-text index over the metadata (title, description, tags, the
  /// subtitles' words; zxdb-sql.md `fts_search`), then files whose path
  /// holds every word, for those nobody described. The path pass reads the
  /// catalog until it has [n]; a catalog of millions wants a name index,
  /// with the zx performance work.
  Future<List<CollectionEntry>> search(String query, {int n = 20}) async {
    final db = await _db();
    final out = <CollectionEntry>[];
    final seen = <String>{};
    Future<void> addPath(String path) async {
      if (path == descriptorPath || !seen.add(path) || out.length >= n) return;
      final e = (await _range(path, '$path\u{0}')).firstOrNull;
      if (e != null) out.add(e);
    }

    try {
      final r = await db.execute('SELECT path FROM fts_search(?, ?)', [query, n]);
      for (final row in r.rows) {
        final path = row[0] as String?;
        if (path != null) await addPath(path);
      }
    } catch (_) {
      // A query the full-text language does not take: the path pass alone.
    }
    final words = [
      for (final w in query.toLowerCase().split(RegExp(r'\s+')))
        if (w.isNotEmpty && !w.contains(':') && !w.startsWith('-'))
          w.replaceAll(RegExp(r'[*"%_]'), ''),
    ].where((w) => w.isNotEmpty).toList();
    if (out.length < n && words.isNotEmpty) {
      final rows = await _catalog(
          List.filled(words.length, 'lower(f.path) LIKE ?').join(' AND '),
          [for (final w in words) '%$w%'],
          tail: 'ORDER BY 1 LIMIT ${n + 1}');
      for (final row in rows) {
        await addPath(row[0] as String);
      }
    }
    return out;
  }

  /// The collection's name and description, from the entry version 1
  /// wrote ([descriptorPath]).
  Future<({String name, String description})> name() async {
    try {
      final b = await _archive.readRange(descriptorPath, 0, 64 << 10);
      final d = jsonDecode(utf8.decode(b ?? const []));
      if (d is Map) {
        return (
          name: '${d['name'] ?? ''}',
          description: '${d['description'] ?? ''}',
        );
      }
    } catch (_) {}
    return (name: path.split('/').last, description: '');
  }

  /// What changed under [prefix] in the versions after [generation],
  /// oldest first: one indexed comparison per version, never a scan of
  /// the bytes.
  Future<List<CollectionChange>> changesSince(int generation,
      {String prefix = ''}) async {
    final db = await _db();
    final out = <CollectionChange>[];
    for (var g = generation + 1; g <= this.generation; g++) {
      final r = await db.execute(
          'SELECT path, generation, time, sha256, size, event '
          'FROM zx_file_history WHERE generation = ?',
          [g]);
      for (final row in r.rows) {
        final p = row[0] as String;
        if (p == descriptorPath || !collectionPathUnder(p, prefix)) continue;
        out.add(CollectionChange(
          path: p,
          generation: (row[1] as num).toInt(),
          time: _timeOf(row[2]),
          shaHex: row[3] == null ? null : _hexOf(row[3]),
          size: (row[4] as num?)?.toInt(),
          kind: switch (row[5]) {
            'added' => CollectionChangeKind.added,
            'deleted' => CollectionChangeKind.deleted,
            _ => CollectionChangeKind.changed,
          },
        ));
      }
    }
    if (await _refs() && generation < this.generation) {
      final r = await db.execute(
          'SELECT r.path, r.since_generation, g.time, r.sha256, r.size FROM xprs_refs r '
          'LEFT JOIN zx_generations g ON g.number = r.since_generation '
          'WHERE r.since_generation > ?',
          [generation]);
      for (final row in r.rows) {
        final p = row[0] as String;
        if (!collectionPathUnder(p, prefix)) continue;
        out.add(CollectionChange(
          path: p,
          generation: (row[1] as num).toInt(),
          time: _timeOf(row[2]),
          shaHex: _hexOf(row[3]),
          size: (row[4] as num?)?.toInt(),
          kind: CollectionChangeKind.added,
        ));
      }
      if (await _hasGone()) {
        final gone = await db.execute(
            'SELECT x.path, x.generation, g.time, x.sha256, x.size FROM xprs_gone x '
            'LEFT JOIN zx_generations g ON g.number = x.generation '
            'WHERE x.generation > ?',
            [generation]);
        for (final row in gone.rows) {
          final p = row[0] as String;
          if (!collectionPathUnder(p, prefix)) continue;
          out.add(CollectionChange(
            path: p,
            generation: (row[1] as num).toInt(),
            time: _timeOf(row[2]),
            shaHex: _hexOf(row[3]),
            size: (row[4] as num?)?.toInt(),
            kind: CollectionChangeKind.deleted,
          ));
        }
      }
      out.sort((a, b) => a.generation.compareTo(b.generation));
    }
    return out;
  }

  /// Whether the catalog has the removals table (one that never removed a
  /// file listed by reference has none).
  Future<bool> _hasGone() async {
    try {
      await (await _db()).execute('SELECT path FROM xprs_gone LIMIT 1');
      return true;
    } catch (_) {
      return false;
    }
  }

  /// The files version [generation] wrote (added or changed), with their
  /// hashes and sizes, both those listed by reference and those inside: what
  /// an archiver indexes against a collection's holders (plan-collections
  /// §2d). One version at a time (keyed on `xprs_refs_gen`), so what is read
  /// is bounded by a version (a job's batch), never the whole catalog.
  Future<List<({String path, String shaHex, int size})>> membersAt(int generation) async {
    final db = await _db();
    final out = <({String path, String shaHex, int size})>[];
    final h = await db.execute(
        'SELECT path, sha256, size, event FROM zx_file_history WHERE generation = ?',
        [generation]);
    for (final row in h.rows) {
      final p = row[0] as String;
      if (p == descriptorPath || row[3] == 'deleted' || row[1] == null) continue;
      out.add((path: p, shaHex: _hexOf(row[1]), size: (row[2] as num?)?.toInt() ?? 0));
    }
    if (await _refs()) {
      final r = await db.execute(
          'SELECT path, sha256, size FROM xprs_refs WHERE since_generation = ?', [generation]);
      for (final row in r.rows) {
        out.add((
          path: row[0] as String,
          shaHex: _hexOf(row[1]),
          size: (row[2] as num?)?.toInt() ?? 0
        ));
      }
    }
    return out;
  }

  /// The version of the file at [path] (1 when first listed, one more each
  /// time its content changed); 1 for a file listed before versions were
  /// counted or kept inside the archive, null when there is none.
  ///
  /// One notion of a file's version, wherever its bytes are: a file packed
  /// in the archive counts the archive's own history of it (zx keeps every
  /// version it wrote, so a copy kept from it has them all, [saveAt]);
  /// a file listed where it lies on disk counts in `xprs_refs` (its old
  /// content is gone). A setting that packs an owner's changed files later
  /// moves them to the first kind, with nothing else to change.
  Future<int?> fileVersion(String path) async {
    final db = await _db();
    if (await _versioned()) {
      final r = await db.execute('SELECT version FROM xprs_refs WHERE path = ?', [path]);
      if (r.rows.isNotEmpty) return (r.rows.first[0] as num?)?.toInt() ?? 1;
    }
    if ((await _range(path, '$path\u{0}')).isEmpty) return null;
    final h = await db.execute(
        "SELECT count(*) FROM zx_file_history WHERE path = ? AND event != 'deleted'", [path]);
    final n = h.rows.isEmpty ? 0 : (h.rows.first[0] as num?)?.toInt() ?? 0;
    return n < 1 ? 1 : n;
  }

  /// An earlier content of a packed file, by the start of its SHA-256: its
  /// path and the newest version of the archive that holds it (zx keeps
  /// them, see [fileVersion]). Null when no version had it, or only a file
  /// on disk did.
  Future<({String path, int generation})?> pastOfSha(List<int> prefix) async {
    if (prefix.length < 4 || prefix.length > 32) return null;
    final want = _hexOf(Uint8List.fromList(prefix));
    final r = await (await _db()).execute(
        "SELECT path, generation, sha256 FROM zx_file_history WHERE event != 'deleted' ORDER BY generation DESC");
    for (final row in r.rows) {
      final path = row[0] as String?;
      if (path == null || path == descriptorPath) continue;
      if (_hexOf(row[2]).startsWith(want)) return (path: path, generation: (row[1] as num).toInt());
    }
    return null;
  }

  /// Writes [filePath] as version [generation] of the archive had it (an
  /// earlier content, [pastOfSha]) to [to]; false when it was not in it.
  Future<bool> saveAt(String filePath, int generation, String to) async {
    final a = await ZxArchive.open(path, version: generation);
    try {
      final item = a.items.where((i) => i.path == filePath && !i.isImplied).firstOrNull;
      final size = item?.size;
      if (item == null || size == null) return false;
      final sink = File('$to.part').openWrite();
      try {
        for (var at = 0; at < size; at += 1 << 20) {
          final n = size - at < 1 << 20 ? size - at : 1 << 20;
          final bytes = await a.readRange(item, at, n);
          if (bytes == null) return false;
          sink.add(bytes);
        }
      } finally {
        await sink.close();
      }
      await File('$to.part').rename(to);
      return true;
    } finally {
      await a.close();
    }
  }

  /// When the newest version was written: when the torrent last changed
  /// (null before the first).
  Future<DateTime?> lastChanged() async {
    final r = await (await _db())
        .execute('SELECT time FROM zx_generations WHERE number = ?', [generation]);
    return r.rows.isEmpty ? null : _timeOf(r.rows.first[0]);
  }

  /// The newest version written at or before [t] (0 before the first).
  Future<int> generationAt(DateTime t) async {
    final db = await _db();
    final r = await db.execute('SELECT number, time FROM zx_generations ORDER BY number');
    var g = 0;
    for (final row in r.rows) {
      if (!_timeOf(row[1]).isAfter(t)) g = (row[0] as num).toInt();
    }
    return g;
  }

  /// The collection's id (docs/plan-collections.md §3.1): the SHA-256 of
  /// the bytes of version 1, which zx never changes, as a `file:` ref
  /// (`<b64u>.zx`). Null for an archive without seals (no version 1 end
  /// known).
  Future<String?> id() async {
    final seals = await _archive.seals(full: true);
    final first = seals.where((s) => s.generation == 1).firstOrNull;
    if (first == null || first.footerEnd <= 0) return null;
    final raf = await File(path).open();
    try {
      final out = _DigestSink();
      final h = sha256.startChunkedConversion(out);
      var left = first.footerEnd;
      while (left > 0) {
        final b = await raf.read(left < 1 << 20 ? left : 1 << 20);
        if (b.isEmpty) break;
        h.add(b);
        left -= b.length;
      }
      h.close();
      return '${base64Url.encode(out.value!.bytes).replaceAll('=', '')}.zx';
    } finally {
      await raf.close();
    }
  }

  /// [length] bytes of the file at [filePath] from [offset], decoding only
  /// the blocks that hold them.
  Future<Uint8List?> readRange(String filePath, int offset, int length) =>
      _archive.readRange(filePath, offset, length);

  Future<void> close() async {
    await _tail;
    await _reader?.close();
    _reader = null;
    await _archive.close();
  }
}

String _hexOf(Object? v) {
  if (v is Uint8List) {
    return v.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }
  return '${v ?? ''}'.toLowerCase();
}

Uint8List _bytesOfHex(String hex) => Uint8List.fromList([
      for (var i = 0; i + 1 < hex.length; i += 2)
        int.parse(hex.substring(i, i + 2), radix: 16),
    ]);

List<String> _tagsOf(Object? v) {
  if (v == null) return const [];
  if (v is List) return [for (final t in v) '$t'];
  try {
    final d = jsonDecode('$v');
    if (d is List) return [for (final t in d) '$t'];
  } catch (_) {}
  return const [];
}

DateTime _timeOf(Object? v) {
  if (v is int) {
    // zx keeps generation times in nanoseconds.
    return DateTime.fromMicrosecondsSinceEpoch(v ~/ 1000, isUtc: true);
  }
  return DateTime.tryParse('$v')?.toUtc() ??
      DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
}

class _DigestSink implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}
