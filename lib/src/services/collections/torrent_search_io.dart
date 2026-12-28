/*
 * Finding torrents and files by words (plan-collections §2d.8).
 *
 * An archive that indexes torrents has their lists of files, never the
 * files. [TorrentSearchIndex] keeps the words of the names in them, so the
 * archive can answer "who shares something called like this" for torrents it
 * was told of (`GET /api/xprs/torrents?q=`, over HTTP and over a Reticulum
 * link alike). [TorrentFinder] is the asking side: several archives at once,
 * their answers joined.
 *
 * What an archive answers is a hint and nothing more: the torrent behind it
 * is read by its own key and proves itself, so an archive can leave something
 * out but not put anything in anybody's mouth.
 *
 * The index is one zx store with a thread of its own (StoreWorker): a word is
 * a key, a question reads ranges of keys, and nothing of it runs on the
 * isolate that draws.
 */
import 'dart:async';
import 'dart:io';

import '../../storage/store_db.dart';
import '../../storage/store_worker.dart';
import '../log_service.dart';
import '../preferences_service.dart';
import '../station/station_visits.dart';
import '../xprs/xprs_archive.dart';
import '../xprs/xprs_archivers_known.dart';
import '../xprs/xprs_packet.dart';
import '../xprs/xprs_primary.dart' show kXprsPrimaryCallsign;
import 'collection_ref.dart';

/// The words of [text]: letters and digits, small, Latin letters without
/// their marks; other scripts as they are written.
List<String> torrentWords(String text) => [
      for (final m in RegExp(r'[\p{L}\p{N}]+', unicode: true).allMatches(text))
        if (torrentRefName(m[0]!) case final latin)
          latin.isEmpty ? m[0]!.toLowerCase() : latin.toLowerCase(),
    ];

/// One thing found: a torrent (no [path]) or a file in it.
class TorrentFound {
  const TorrentFound(
      {required this.key,
      required this.name,
      this.files = 0,
      this.bytes = 0,
      this.path = '',
      this.size = 0});
  /// The torrent's whole key (hex).
  final String key;
  final String name, path;
  final int files, bytes, size;

  /// Its short name, for people.
  String get x6 => torrentX6Of(key);

  /// Its address, as the app shares it: with the whole key, so an archive
  /// cannot answer with somebody else's torrent of the same short name.
  String get address => TorrentRef.ofKey(key, names: [
        if (path.isNotEmpty)
          for (final n in path.split('/')) torrentRefName(n)
      ]).address;

  Map<String, Object?> toJson() => {
        'address': address,
        'x6': x6,
        'name': name,
        'files': files,
        'bytes': bytes,
        if (path.isNotEmpty) ...{'path': path, 'size': size},
      };

  static TorrentFound? fromJson(Object? j) {
    if (j is! Map) return null;
    final key = parseTorrentRef('${j['address'] ?? ''}')?.key ?? '';
    if (key.isEmpty) return null; // a short name is no answer
    String text(String k) => switch (j[k]) {
          final String s when s.length <= 1024 => s,
          _ => ''
        };
    int number(String k) => switch (j[k]) { final num n when n >= 0 => n.toInt(), _ => 0 };
    return TorrentFound(
        key: key,
        name: text('name'),
        files: number('files'),
        bytes: number('bytes'),
        path: text('path'),
        size: number('size'));
  }
}

class TorrentSearchIndex {
  TorrentSearchIndex(this.path);
  final String path;

  /// The station's index; null where nothing is indexed.
  static TorrentSearchIndex? instance;

  /// Of one torrent this many files are found by their names; the torrent
  /// itself always is.
  static int filesMax = 20000;

  /// Rows read for one word, answers given, and how many of one torrent.
  static const int perWord = 100000, most = 50, perTorrent = 5;

  /// Of one torrent this many files are listed under one word, so a map of
  /// a million tiles does not hide everybody else's.
  static const int perWordAndTorrent = 2000;

  /// Words shorter than this are not looked for.
  static const int shortest = 2;

  ZxSqlDb? _db;
  StoreWorker? _worker;

  static const _schema = [
    'CREATE TABLE IF NOT EXISTS torrents(id INTEGER PRIMARY KEY, ref TEXT NOT NULL, address TEXT NOT NULL, '
        'name TEXT NOT NULL, files INTEGER NOT NULL, bytes INTEGER NOT NULL, gen INTEGER NOT NULL)',
    'CREATE UNIQUE INDEX IF NOT EXISTS torrents_ref ON torrents(ref)',
    'CREATE TABLE IF NOT EXISTS files(id INTEGER PRIMARY KEY, torrent INTEGER NOT NULL, '
        'path TEXT NOT NULL, size INTEGER NOT NULL)',
    'CREATE INDEX IF NOT EXISTS files_torrent ON files(torrent)',
    // kind 0: the name of torrent [id]; 1: the path of file [id].
    'CREATE TABLE IF NOT EXISTS words(w TEXT NOT NULL, kind INTEGER NOT NULL, id INTEGER NOT NULL, '
        'torrent INTEGER NOT NULL, PRIMARY KEY(w, kind, id))',
    'CREATE INDEX IF NOT EXISTS words_torrent ON words(torrent)',
  ];

  bool _open(String? secret, {required bool worker}) {
    try {
      Directory(File(path).parent.path).createSync(recursive: true);
      final db = worker
          ? openStoreDbWithSecret(path, secret, pageSize: 4096)
          : openStoreDb(path, pageSize: 4096);
      _schema.forEach(db.execute);
      _db = db;
      return true;
    } catch (e) {
      LogService.instance.add('torrent search: not opened: $e');
      return false;
    }
  }

  /// Starts the index on its own thread; false when there is none.
  Future<bool> start() async {
    if (_worker != null) return true;
    final secret = storeSecretFor(path);
    final w = await startStoreWorker(path, secret, _forWorker, name: 'torrent-search');
    _worker = w;
    return w != null;
  }

  static StoreWorkerTarget? _forWorker(String path, String? secret) {
    final x = TorrentSearchIndex(path);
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

  Future<Object?> _ask(String op, Map<String, Object?> a) =>
      _worker?.call(op, a) ?? Future.value(null);

  /// Which version of torrent list [ref] the words are from; 0: none.
  Future<int> versionOf(String ref) async => (await _ask('version', {'ref': ref})) as int? ?? 0;

  /// Torrent [x6] with list [ref], as it is at [version].
  Future<void> put(
          {required String ref,
          required String key,
          required String name,
          required int version,
          required List<({String path, int size})> files}) =>
      _ask('put', {
        'ref': ref,
        'address': torrentAddressOf(key),
        'name': name,
        'version': version,
        'count': files.length,
        'bytes': files.fold<int>(0, (n, f) => n + f.size),
        'paths': [for (final f in files.take(filesMax)) f.path],
        'sizes': [for (final f in files.take(filesMax)) f.size],
      });

  /// Forgets every torrent whose list is not in [refs].
  Future<void> keepOnly(Set<String> refs) => _ask('keep', {'refs': refs.toList()});

  /// What matches every word of [query], torrents before files.
  Future<List<TorrentFound>> find(String query, {int n = most}) async {
    final r = await _ask('find', {'q': torrentWords(query), 'n': n.clamp(1, most)});
    return [
      for (final j in (r as List? ?? const []))
        if (TorrentFound.fromJson(j) case final f?) f
    ];
  }

  // ── On the thread ────────────────────────────────────────────────────────

  Object? _handle(String op, Map<String, Object?> a) {
    final db = _db;
    if (db == null) return null;
    switch (op) {
      case 'version':
        final r = db.select('SELECT gen FROM torrents WHERE ref = ? LIMIT 1', [a['ref']]);
        return r.isEmpty ? 0 : (r.first['gen'] as num).toInt();
      case 'put':
        _put(db, a);
      case 'keep':
        final keep = {...(a['refs'] as List).cast<String>()};
        for (var from = 0;;) {
          final page = db.select(
              'SELECT id, ref FROM torrents WHERE id > ? ORDER BY id LIMIT 500', [from]);
          if (page.isEmpty) break;
          for (final r in page) {
            from = (r['id'] as num).toInt();
            if (!keep.contains(r['ref'])) db.transaction(() => _drop(db, from));
          }
        }
      case 'find':
        return _find(db, (a['q'] as List).cast<String>(), a['n'] as int);
    }
    return null;
  }

  static void _drop(ZxSqlDb db, int id) {
    db.execute('DELETE FROM words WHERE torrent = ?', [id]);
    db.execute('DELETE FROM files WHERE torrent = ?', [id]);
    db.execute('DELETE FROM torrents WHERE id = ?', [id]);
  }

  /// The next free numbers, read once.
  int? _nextTorrent, _nextFile;
  static int _after(ZxSqlDb db, String table) {
    final r = db.select('SELECT id FROM $table WHERE id > 0 ORDER BY id DESC LIMIT 1');
    return r.isEmpty ? 1 : (r.first['id'] as num).toInt() + 1;
  }

  void _put(ZxSqlDb db, Map<String, Object?> a) => db.transaction(() {
        final had = db.select('SELECT id FROM torrents WHERE ref = ? LIMIT 1', [a['ref']]);
        if (had.isNotEmpty) _drop(db, (had.first['id'] as num).toInt());
        final id = _nextTorrent ??= _after(db, 'torrents');
        _nextTorrent = id + 1;
        db.execute(
            'INSERT INTO torrents(id, ref, address, name, files, bytes, gen) VALUES(?, ?, ?, ?, ?, ?, ?)',
            [id, a['ref'], a['address'], a['name'], a['count'], a['bytes'], a['version']]);
        final used = <String, int>{};
        void words(String text, int kind, int of) {
          for (final w in {...torrentWords(text)}) {
            if (w.length < shortest) continue;
            if (kind == 1 && (used[w] = (used[w] ?? 0) + 1) > perWordAndTorrent) continue;
            db.execute('INSERT OR IGNORE INTO words(w, kind, id, torrent) VALUES(?, ?, ?, ?)',
                [w, kind, of, id]);
          }
        }

        words('${a['name']}', 0, id);
        final paths = (a['paths'] as List).cast<String>();
        final sizes = (a['sizes'] as List).cast<int>();
        for (var i = 0; i < paths.length; i++) {
          final file = _nextFile ??= _after(db, 'files');
          _nextFile = file + 1;
          db.execute('INSERT INTO files(id, torrent, path, size) VALUES(?, ?, ?, ?)',
              [file, id, paths[i], sizes[i]]);
          words(paths[i], 1, file);
        }
      });

  static List<Map<String, Object?>> _find(ZxSqlDb db, List<String> query, int n) {
    final q = [for (final w in {...query}) if (w.length >= shortest) w].take(8).toList();
    if (q.isEmpty) return const [];
    // Which words each torrent (its name) and each file (its path) has; the
    // name of a torrent counts for the files in it.
    final torrents = <int, int>{};
    final files = <int, (int torrent, int words)>{};
    for (var i = 0; i < q.length; i++) {
      final end = '${q[i]}\u{10FFFF}';
      for (final kind in const [0, 1]) {
        for (final r in db.select(
            'SELECT kind, id, torrent FROM words WHERE w >= ? AND w < ? AND kind = ? LIMIT ?',
            [q[i], end, kind, perWord])) {
          final id = (r['id'] as num).toInt(), t = (r['torrent'] as num).toInt();
          if (kind == 0) {
            torrents[id] = (torrents[id] ?? 0) | 1 << i;
          } else {
            files[id] = (t, (files[id]?.$2 ?? 0) | 1 << i);
          }
        }
      }
    }
    final all = (1 << q.length) - 1;
    final out = <Map<String, Object?>>[];
    final known = <int, Map<String, Object?>>{};
    Map<String, Object?>? torrent(int id) {
      if (known[id] case final had?) return had;
      final r = db.select('SELECT address, name, files, bytes FROM torrents WHERE id = ? LIMIT 1', [id]);
      return r.isEmpty
          ? null
          : known[id] = {
              'address': r.first['address'],
              'name': r.first['name'],
              'files': r.first['files'],
              'bytes': r.first['bytes'],
            };
    }

    for (final e in torrents.entries) {
      if (e.value != all || out.length >= n) continue;
      if (torrent(e.key) case final t?) out.add({...t});
    }
    final of = <int, int>{};
    for (final e in files.entries) {
      if (out.length >= n) break;
      final (t, words) = e.value;
      if (words | (torrents[t] ?? 0) != all) continue;
      if ((of[t] ?? 0) >= perTorrent) continue;
      final r = db.select('SELECT path, size FROM files WHERE id = ? LIMIT 1', [e.key]);
      final about = torrent(t);
      if (r.isEmpty || about == null) continue;
      of[t] = (of[t] ?? 0) + 1;
      out.add({...about, 'path': r.first['path'], 'size': r.first['size']});
    }
    return out;
  }
}

class _Target implements StoreWorkerTarget {
  _Target(this.x);
  final TorrentSearchIndex x;
  @override
  Object? handle(String op, Object? arg) =>
      x._handle(op, Map<String, Object?>.from(arg as Map));
  @override
  void close() => x.close();
}

/// What this archive answers to `GET /api/xprs/torrents?q=`; null when it
/// indexes nothing.
Future<Map<String, Object?>?> torrentSearchReply(String q, int n) async {
  final x = TorrentSearchIndex.instance;
  if (x == null) return null;
  final found = await x.find(q, n: n);
  final shown = <String, bool>{};
  return {
    'ok': true,
    'rows': [
      for (final f in found)
        if (shown[f.x6] ??= _public(f.x6)) f.toJson()
    ],
  };
}

/// A torrent made private says so in its identity, which then names nothing
/// (plan-collections §2e): it is not shown from that moment on.
bool _public(String x6) {
  for (final r in XprsArchive.instance
      .query(from: x6, types: const ['identity'], limit: 4)) {
    final p = XprsPacket.parse('${r['wire'] ?? ''}');
    if (p != null && !p.has('idtype')) return p.has('nick');
  }
  return true;
}

/// The asking side.
class TorrentFinder {
  TorrentFinder._();
  static final TorrentFinder instance = TorrentFinder._();

  /// How many archives are asked, and how long one has.
  static int asks = 4;
  static Duration within = const Duration(seconds: 25);

  /// The archives asked: this device's own index, the ones it chose, hub1,
  /// then others it knows of, the best first (tests replace it).
  List<String> Function() archives = () => {
        ...?PreferencesService.instanceSync?.xprsArchivers,
        kXprsPrimaryCallsign,
        for (final k in xprsKnownArchivers(limit: 20))
          if (!k.stale) k.callsign,
      }.take(asks).toList();

  /// Asks [call]; the answer's rows, or null when it did not answer or does
  /// not search (tests replace it).
  Future<List<Object?>?> Function(String call, String q) ask = (call, q) async {
    final v = await StationVisits.instance.to(call);
    final r = await v?.call('GET', '/api/xprs/torrents', {'q': q});
    if (r == null || r.status != 200) return null;
    final j = r.json;
    return j['rows'] is List ? j['rows'] as List : null;
  };

  /// Looks for [q]; [found] gets everything known so far each time an archive
  /// has answered. Returns how many answered of how many asked.
  Future<({int asked, int answered})> find(
      String q, void Function(List<TorrentFound> all) found) async {
    final all = <String, TorrentFound>{};
    var answered = 0;
    Future<void> take(Future<List<Object?>?> from) async {
      List<Object?>? rows;
      try {
        rows = await from.timeout(within);
      } catch (_) {
        // Not reached, or too late: the others answer.
      }
      if (rows == null) return;
      answered++;
      for (final r in rows.take(TorrentSearchIndex.most)) {
        if (TorrentFound.fromJson(r) case final f?) {
          all.putIfAbsent('${f.key}|${f.path}', () => f);
        }
      }
      // Torrents before files, then as they came.
      found([
        for (final f in all.values) if (f.path.isEmpty) f,
        for (final f in all.values) if (f.path.isNotEmpty) f,
      ]);
    }

    final to = archives();
    final own = TorrentSearchIndex.instance;
    await Future.wait([
      if (own != null)
        take(torrentSearchReply(q, TorrentSearchIndex.most)
            .then((r) => r?['rows'] as List?)),
      for (final a in to) take(ask(a, q)),
    ]);
    return (asked: to.length + (own == null ? 0 : 1), answered: answered);
  }
}
