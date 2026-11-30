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

import 'package:crypto/crypto.dart' show Digest, sha256;
import 'package:zx/zx.dart';
import 'package:zx/zxdb.dart';

import 'collection.dart';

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
          create: true, options: ZxDbStoreOptions(signer: parseSecretKey(signKey)));
      await db.close();
      await a.reload();
      return XprsCollectionBook._(path, a);
    } finally {
      await tmp.delete(recursive: true);
    }
  }

  /// Opens the collection at [path].
  static Future<XprsCollectionBook> open(String path) async =>
      XprsCollectionBook._(path, await ZxArchive.open(path));

  /// Runs [op] after every edit queued before it (one writer per file).
  Future<T> _serial<T>(Future<T> Function() op) {
    final run = _tail.then((_) => op());
    _tail = run.then((_) {}, onError: (_) {});
    return run;
  }

  Future<void> _afterWrite({bool tell = true}) async {
    await _archive.reload();
    _length = _lengthOf(path);
    final r = _reader;
    if (r != null) await r.resetSql();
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
        await _archive.delete(paths, signKey: signKey);
        await _afterWrite();
      });

  /// Moves [from] to [to] (a folder with everything below it).
  Future<void> rename(String from, String to, {required String signKey}) =>
      _serial(() async {
        await _archive.rename(from, to, signKey: signKey);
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
            options: ZxDbStoreOptions(signer: parseSecretKey(signKey)));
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
  Future<List<CollectionEntry>> entries({String prefix = ''}) async {
    final db = await _db();
    final r = await db.execute(
        'SELECT f.path, f.size, f.sha256, f.since_generation, '
        'm.title, m.description, m.tags '
        'FROM zx_files f LEFT JOIN zx_meta m ON m.sha256 = f.sha256 '
        "WHERE f.kind = 'file' AND f.path >= ? AND f.path < ? "
        'ORDER BY f.path',
        [prefix, '$prefix\u{10FFFF}']);
    return [
      for (final row in r.rows)
        if (row[0] != descriptorPath &&
            collectionPathUnder(row[0] as String, prefix))
          CollectionEntry(
            path: row[0] as String,
            size: (row[1] as num?)?.toInt() ?? 0,
            shaHex: _hexOf(row[2]),
            sinceGeneration: (row[3] as num?)?.toInt() ?? 0,
            title: row[4] as String?,
            description: row[5] as String?,
            tags: _tagsOf(row[6]),
          ),
    ];
  }

  /// How many files the collection holds (one COUNT, the descriptor not
  /// counted).
  Future<int> count() async {
    final db = await _db();
    final r = await db.execute(
        "SELECT COUNT(*) FROM zx_files WHERE kind = 'file' AND path <> ?", [descriptorPath]);
    return r.rows.isEmpty ? 0 : (r.rows.first[0] as num).toInt();
  }

  /// The files whose paths lie in [lo, hi), with their metadata: one
  /// keyed range of the catalog.
  Future<List<CollectionEntry>> _range(String lo, String hi) async {
    final db = await _db();
    final r = await db.execute(
        'SELECT f.path, f.size, f.sha256, f.since_generation, '
        'm.title, m.description, m.tags '
        'FROM zx_files f LEFT JOIN zx_meta m ON m.sha256 = f.sha256 '
        "WHERE f.kind = 'file' AND f.path >= ? AND f.path < ? "
        'ORDER BY f.path',
        [lo, hi]);
    return [
      for (final row in r.rows)
        if (row[0] != descriptorPath)
          CollectionEntry(
            path: row[0] as String,
            size: (row[1] as num?)?.toInt() ?? 0,
            shaHex: _hexOf(row[2]),
            sinceGeneration: (row[3] as num?)?.toInt() ?? 0,
            title: row[4] as String?,
            description: row[5] as String?,
            tags: _tagsOf(row[6]),
          ),
    ];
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
      final r = await db.execute(
          "SELECT path FROM zx_files WHERE kind = 'file' AND "
          "${List.filled(words.length, 'lower(path) LIKE ?').join(' AND ')} "
          'ORDER BY path LIMIT ?',
          [for (final w in words) '%$w%', n + 1]);
      for (final row in r.rows) {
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
    return out;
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
