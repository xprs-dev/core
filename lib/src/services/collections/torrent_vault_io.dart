/*
 * The files of torrents kept in ZX archives (app docs/plan-torrents-together.md
 * §6): one more place a file can lie, beside the folder it came from or was
 * downloaded to. Several archives for a torrent, [archiveMax] each, so one can
 * be written again with little room and a damaged one takes few files with it.
 *
 * A file goes by its hash in them, never by its name: what moderators rename or
 * move changes nothing here, and the same content is there once. The list of the
 * torrent is not among them; it stays the small signed archive everybody gets.
 *
 * Which file is in which archive is a small table of this device. Reading goes
 * straight out of the archive, a range at a time, on a worker. Packing is done in
 * groups on a worker of the library, with what it may use of memory said, and
 * stops between two groups: what is not packed yet lies where it was, and is used
 * from there.
 *
 * "Save as one file" is the same archive with the signed list beside the files.
 */
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show Digest, sha256;
import 'package:reticulum/reticulum.dart' show AsyncRangedFileSource, PieceMask;
import 'package:zx/zx.dart';

import '../../storage/store_db.dart';
import '../log_service.dart';
import '../reticulum/rns_service.dart';
import 'collection_pool_io.dart';

/// A file to pack: where it lies, its hash and size, what the torrent calls it.
typedef VaultFile = ({String disk, String sha, int size, String path});

class TorrentVault implements AsyncRangedFileSource {
  TorrentVault._();
  static final TorrentVault instance = TorrentVault._();
  static TorrentVault debugFresh() => TorrentVault._();

  /// An archive gets no more files once it has this many bytes.
  static int archiveMax = 2 << 30;

  /// Packed in one go: between two of them packing can stop.
  static int groupFiles = 200;
  static int groupBytes = 64 << 20;

  /// Memory the library may use for it. Its own choice took 270 MB on a computer
  /// with 12 GB, which a phone does not have.
  static int memory = 48 << 20;

  /// The signed list in an archive that was saved as one file.
  static const String listEntry = 'list.zx';

  /// Is torrent [x6] given to others?
  bool Function(String x6) gives = (_) => true;

  ZxSqlDb? _db;
  String? _at;
  int given = 0;

  void start(String dir) {
    if (_db != null) return;
    _at = '$dir/vault.zx';
    final db = openStoreDb(_at!, pageSize: 4096);
    db.execute('CREATE TABLE IF NOT EXISTS held (sha TEXT PRIMARY KEY, x6 TEXT, zx TEXT, entry TEXT, '
        'size INTEGER, at INTEGER, path TEXT)');
    db.execute('CREATE INDEX IF NOT EXISTS held_x6 ON held (x6, path)');
    db.execute('CREATE INDEX IF NOT EXISTS held_zx ON held (zx)');
    // `mine` 0: a file the person gave us to read from. It is theirs: nothing is put
    // into it or taken out of it, and it is never deleted.
    db.execute('CREATE TABLE IF NOT EXISTS archives (zx TEXT PRIMARY KEY, x6 TEXT, n INTEGER, mine INTEGER)');
    db.execute('CREATE INDEX IF NOT EXISTS archives_x6 ON archives (x6, n)');
    _db = db;
    RnsService.instance.addFileSource(this);
  }

  void stop() {
    RnsService.instance.removeFileSource(this);
    try {
      _db?.dispose();
    } catch (_) {}
    _db = null;
  }

  // ── Where a file is ──

  ({String x6, String zx, String entry, int size})? where(String shaHex) {
    final r = _db?.select('SELECT x6, zx, entry, size FROM held WHERE sha = ? LIMIT 1', [shaHex.toLowerCase()]).firstOrNull;
    return r == null ? null : (x6: '${r['x6']}', zx: '${r['zx']}', entry: '${r['entry']}', size: (r['size'] as num).toInt());
  }

  bool has(String shaHex) => where(shaHex) != null;

  /// [length] bytes of the file with hash [shaHex] from [offset]; null: not here.
  Future<Uint8List?> bytes(String shaHex, int offset, int length) async {
    final w = where(shaHex);
    if (w == null) return null;
    try {
      return await CollectionReaderPool.instance.read(w.zx, w.entry, offset, length);
    } catch (e) {
      LogService.instance.add('torrents: $shaHex not read from ${w.zx}: $e');
      return null;
    }
  }

  /// The archives of torrent [x6], with how much is in each and how large it is.
  List<({String zx, int files, int bytes, bool mine})> archives(String x6) => [
        for (final r in _db?.select('SELECT zx, mine FROM archives WHERE x6 = ? ORDER BY n LIMIT 1000', [x6]) ?? const <Map<String, Object?>>[])
          if (_db!.select('SELECT COUNT(*) AS n, TOTAL(size) AS b FROM held WHERE zx = ? LIMIT 1', [r['zx']]).first case final s)
            (zx: '${r['zx']}', files: (s['n'] as num).toInt(), bytes: (s['b'] as num).toInt(), mine: r['mine'] == 1)
      ];

  /// Bytes of torrent [x6] here under folder [prefix], as they were called when they
  /// were packed.
  int weight(String x6, String prefix) {
    final r = _db?.select('SELECT TOTAL(size) AS b FROM held WHERE x6 = ? AND path >= ? AND path < ? LIMIT 1',
        [x6, prefix, '${prefix.substring(0, prefix.length - 1)}0']).firstOrNull;
    return ((r?['b'] as num?) ?? 0).toInt();
  }

  /// Contents [path] of torrent [x6] had here, the newest first.
  List<({String sha, int size, int at})> contentsOf(String x6, String path) => [
        for (final r in _db?.select('SELECT sha, size, at FROM held WHERE x6 = ? AND path = ? ORDER BY at DESC LIMIT 50', [x6, path]) ??
            const <Map<String, Object?>>[])
          (sha: '${r['sha']}', size: (r['size'] as num).toInt(), at: (r['at'] as num).toInt())
      ];

  /// The files of torrent [x6] here, a page after [after] (a hash).
  List<({String sha, String path, int size})> page(String x6, {String after = '', int limit = 500}) => [
        for (final r in _db?.select(
                'SELECT sha, path, size FROM held WHERE x6 = ? AND sha > ? ORDER BY sha LIMIT ?', [x6, after, limit]) ??
            const <Map<String, Object?>>[])
          (sha: '${r['sha']}', path: '${r['path']}', size: (r['size'] as num).toInt())
      ];

  // ── Packing ──

  static String _ext(String path) {
    final name = path.split('/').last, dot = name.lastIndexOf('.');
    final e = dot <= 0 ? '' : name.substring(dot + 1).toLowerCase();
    return RegExp(r'^[a-z0-9]{1,8}$').hasMatch(e) ? e : 'bin';
  }

  /// Stored as they are: trying to make them smaller costs the time and gains
  /// nothing. Words get smaller.
  static const _words = {'txt', 'md', 'csv', 'tsv', 'json', 'xml', 'html', 'htm', 'srt', 'vtt', 'log', 'svg', 'gpx', 'kml', 'ics', 'yaml'};
  static ZxOptions get _asIs => ZxOptions(method: 'Copy', dedup: false, memoryLimit: memory);
  static ZxOptions get _smaller => ZxOptions(level: 1, dedup: false, memoryLimit: memory);

  Future<void> _tail = Future.value();
  Future<T> _one<T>(Future<T> Function() f) {
    final r = _tail.then((_) => f());
    _tail = r.then((_) {}, onError: (_) {});
    return r;
  }

  /// Packs [files] into the archives of torrent [x6], which lie in [folder] and
  /// are called [name]. One that is there already is left out. [each]: bytes done
  /// so far; false from it stops after this group. Answers how many were packed.
  /// The files themselves stay where they are.
  Future<int> pack(String x6, String folder, String name, List<VaultFile> files, {bool Function(int bytes)? each}) =>
      _one(() async {
        final db = _db;
        if (db == null) return 0;
        final seen = <String>{};
        final todo = [for (final f in files) if (!has(f.sha) && seen.add(f.sha)) f];
        var done = 0, bytes = 0;
        for (var i = 0; i < todo.length;) {
          final group = <VaultFile>[];
          var n = 0;
          while (i < todo.length && group.length < groupFiles && (group.isEmpty || n + todo[i].size <= groupBytes)) {
            group.add(todo[i]);
            n += todo[i++].size;
          }
          final zx = _archiveFor(db, x6, folder, name, n);
          await Directory(folder).create(recursive: true);
          for (final small in [false, true]) {
            final some = [for (final f in group) if (_words.contains(_ext(f.path)) == small) f];
            if (some.isEmpty) continue;
            final src = [for (final f in some) ZxSource(f.disk, storedAs: '${f.sha}.${_ext(f.path)}')];
            final o = small ? _smaller : _asIs;
            final ZxArchive a;
            if (await File(zx).exists()) {
              a = await ZxArchive.open(zx);
              await a.add(src, options: o);
            } else {
              a = await ZxArchive.create(zx, src, options: o);
            }
            await a.close();
            await CollectionReaderPool.instance.reload(zx);
            final t = DateTime.now().millisecondsSinceEpoch;
            db.transaction(() {
              for (final f in some) {
                db.execute('INSERT OR REPLACE INTO held (sha, x6, zx, entry, size, at, path) VALUES (?, ?, ?, ?, ?, ?, ?)',
                    [f.sha, x6, zx, '${f.sha}.${_ext(f.path)}', f.size, t, f.path]);
              }
            });
            done += some.length;
          }
          bytes += n;
          if (each?.call(bytes) == false) break;
        }
        return done;
      });

  /// The archive that takes [bytes] more: the last one while it has room.
  String _archiveFor(ZxSqlDb db, String x6, String folder, String name, int bytes) {
    final last = db.select('SELECT zx, n, mine FROM archives WHERE x6 = ? ORDER BY n DESC LIMIT 1', [x6]).firstOrNull;
    if (last != null && last['mine'] == 1) {
      final f = File('${last['zx']}');
      if (f.existsSync() && f.lengthSync() + bytes <= archiveMax) return f.path;
    }
    var n = ((last?['n'] as num?)?.toInt() ?? 0) + 1;
    while (File('$folder/$name files $n.zx').existsSync()) {
      n++;
    }
    final zx = '$folder/$name files $n.zx';
    db.execute('INSERT OR REPLACE INTO archives (zx, x6, n, mine) VALUES (?, ?, ?, 1)', [zx, x6, n]);
    return zx;
  }

  /// Is the file with hash [shaHex] here whole? Read once, and its hash compared:
  /// before another copy of it is deleted.
  Future<bool> sound(String shaHex) async {
    final w = where(shaHex);
    if (w == null) return false;
    final out = _Hash();
    final h = sha256.startChunkedConversion(out);
    for (var at = 0; at < w.size;) {
      final b = await bytes(shaHex, at, w.size - at < 1 << 20 ? w.size - at : 1 << 20);
      if (b == null || b.isEmpty) return false;
      h.add(b);
      at += b.length;
    }
    h.close();
    return out.value.toString() == shaHex.toLowerCase();
  }

  // ── Taking out ──

  /// Writes the file with hash [shaHex] to [to]; false when it is not here whole.
  Future<bool> saveTo(String shaHex, String to) async {
    final w = where(shaHex);
    if (w == null) return false;
    await File(to).parent.create(recursive: true);
    final part = File('$to.part');
    final sink = part.openWrite();
    try {
      for (var at = 0; at < w.size;) {
        final b = await bytes(shaHex, at, w.size - at < 1 << 20 ? w.size - at : 1 << 20);
        if (b == null || b.isEmpty) return false;
        sink.add(b);
        await sink.flush();
        at += b.length;
      }
    } finally {
      await sink.close();
    }
    await part.rename(to);
    return true;
  }

  /// Takes [shas] out of the archives. Their room is free again once the archive is
  /// written anew ([tidy]).
  Future<void> drop(Iterable<String> shas) => _one(() async {
        final by = <String, List<(String, String)>>{};
        for (final s in shas) {
          final w = where(s);
          if (w != null) (by[w.zx] ??= []).add((s, w.entry));
        }
        for (final MapEntry(key: zx, value: some) in by.entries) {
          _db?.transaction(() {
            for (final (sha, _) in some) {
              _db?.execute('DELETE FROM held WHERE sha = ?', [sha]);
            }
          });
          final mine = _db?.select('SELECT mine FROM archives WHERE zx = ? LIMIT 1', [zx]).firstOrNull?['mine'] == 1;
          if (!mine || !await File(zx).exists()) continue;
          final a = await ZxArchive.open(zx);
          try {
            await a.delete([for (final (_, e) in some) e]);
          } finally {
            await a.close();
          }
          await CollectionReaderPool.instance.reload(zx);
        }
      });

  /// Writes the archives of torrent [x6] again that have room to give back, one at a
  /// time; how many bytes became free. One that is empty is deleted.
  Future<int> tidy(String x6) => _one(() async {
        var free = 0;
        for (final a in archives(x6)) {
          final f = File(a.zx);
          if (!a.mine || !await f.exists()) continue;
          final was = await f.length();
          CollectionReaderPool.instance.forget(a.zx);
          if (a.files == 0) {
            await f.delete();
            _db?.execute('DELETE FROM archives WHERE zx = ?', [a.zx]);
            free += was;
            continue;
          }
          if (was - a.bytes < (was ~/ 20) + (1 << 20)) continue; // little to gain
          final z = await ZxArchive.open(a.zx);
          try {
            await z.compact();
          } finally {
            await z.close();
          }
          free += was - await f.length();
        }
        return free;
      });

  /// Nothing is known of torrent [x6] any more; with [files] its archives go too.
  Future<void> forget(String x6, {bool files = false}) => _one(() async {
        for (final a in archives(x6)) {
          CollectionReaderPool.instance.forget(a.zx);
          if (!files || !a.mine) continue;
          for (final p in [a.zx, '${a.zx}.zx-lock']) {
            if (await File(p).exists()) await File(p).delete();
          }
        }
        _db?.execute('DELETE FROM held WHERE x6 = ?', [x6]);
        _db?.execute('DELETE FROM archives WHERE x6 = ?', [x6]);
      });

  // ── As one file ──

  /// Writes [to]: the signed list at [list] and [files], from where they lie or out
  /// of the archives here ([VaultFile.disk] empty). [each] as for [pack].
  Future<int> save(String to, String list, List<VaultFile> files, {bool Function(int bytes)? each}) async {
    final tmp = await Directory('${File(to).absolute.parent.path}/.saving-${DateTime.now().microsecondsSinceEpoch}').create();
    // The library goes by the ending of a name.
    final part = '${tmp.path}/one.zx';
    try {
      final copy = await File(list).copy('${tmp.path}/list.zx');
      final a = await ZxArchive.create(part, [ZxSource(copy.path, storedAs: listEntry)], options: _asIs);
      var bytes = 0, n = 0;
      final seen = <String>{};
      final todo = [for (final f in files) if (seen.add(f.sha)) f];
      for (var i = 0; i < todo.length;) {
        final group = <VaultFile>[];
        var size = 0;
        while (i < todo.length && group.length < groupFiles && (group.isEmpty || size + todo[i].size <= groupBytes)) {
          group.add(todo[i]);
          size += todo[i++].size;
        }
        final src = <ZxSource>[];
        for (final f in group) {
          var disk = f.disk;
          if (disk.isEmpty) {
            disk = '${tmp.path}/${f.sha}';
            if (!await saveTo(f.sha, disk)) throw StateError('${f.path} is not here whole');
          }
          src.add(ZxSource(disk, storedAs: '${f.sha}.${_ext(f.path)}'));
        }
        await a.add(src, options: _asIs);
        for (final f in group) {
          if (f.disk.isEmpty) await File('${tmp.path}/${f.sha}').delete();
        }
        bytes += size;
        n += group.length;
        if (each?.call(bytes) == false) throw StateError('stopped');
      }
      await a.close();
      await File(part).rename(to);
      return n;
    } finally {
      await tmp.delete(recursive: true);
    }
  }

  /// The signed list in the one file [from], written to [to]; the hashes of the
  /// files beside it. Null when it is no such file.
  static Future<Map<String, String>?> listOf(String from, String to) async {
    final ZxArchive a;
    try {
      a = await ZxArchive.open(from);
    } catch (e) {
      LogService.instance.add('torrents: $from does not open: $e');
      return null;
    }
    try {
      final item = a.items.where((i) => i.path == listEntry).firstOrNull;
      final size = item?.size ?? 0;
      if (item == null || size == 0) return null;
      final sink = File(to).openWrite();
      try {
        for (var at = 0; at < size;) {
          final b = await a.readRange(item, at, size - at < 1 << 20 ? size - at : 1 << 20);
          if (b == null || b.isEmpty) return null;
          sink.add(b);
          at += b.length;
        }
      } finally {
        await sink.close();
      }
      return {
        for (final i in a.items)
          if (RegExp(r'^([0-9a-f]{64})\.[a-z0-9]+$').firstMatch(i.path) case final m?) m[1]!: i.path
      };
    } finally {
      await a.close();
    }
  }

  /// The one file [zx] becomes an archive of torrent [x6]: each of [files]
  /// (hash, size, name, as the signed list has them) that is in it and has this
  /// hash. Answers how many, and which are not as the list says.
  Future<({int files, List<String> wrong})> adopt(
      String x6, String zx, Map<String, String> entries, List<({String sha, int size, String path})> files,
      {bool Function(int bytes)? each}) async {
    final db = _db;
    if (db == null) return (files: 0, wrong: const <String>[]);
    final wrong = <String>[];
    final n = ((db.select('SELECT MAX(n) AS n FROM archives WHERE x6 = ? LIMIT 1', [x6]).first['n'] as num?)?.toInt() ?? 0) + 1;
    db.execute('INSERT OR REPLACE INTO archives (zx, x6, n, mine) VALUES (?, ?, ?, 0)', [zx, x6, n]);
    var ok = 0, bytes = 0;
    for (final f in files) {
      final entry = entries[f.sha];
      if (entry == null || has(f.sha)) continue;
      db.execute('INSERT OR REPLACE INTO held (sha, x6, zx, entry, size, at, path) VALUES (?, ?, ?, ?, ?, ?, ?)',
          [f.sha, x6, zx, entry, f.size, DateTime.now().millisecondsSinceEpoch, f.path]);
      // Whoever gave the file may have changed it: the signed list decides.
      if (await sound(f.sha)) {
        ok++;
      } else {
        wrong.add(f.path);
        db.execute('DELETE FROM held WHERE sha = ?', [f.sha]);
      }
      bytes += f.size;
      if (each?.call(bytes) == false) break;
    }
    return (files: ok, wrong: wrong);
  }

  // ── Room ──

  /// Bytes free where [path] is; null: not known.
  static Future<int?> roomAt(String path) async {
    if (Platform.isWindows) return null;
    try {
      var d = Directory(path);
      while (!await d.exists() && d.parent.path != d.path) {
        d = d.parent;
      }
      final r = await Process.run('df', ['-k', d.path]);
      final line = '${r.stdout}'.trim().split('\n').skip(1).join(' ');
      final m = RegExp(r'(\d+)\s+(\d+)\s+(\d+)\s+\d+%').firstMatch(line);
      return m == null ? null : int.parse(m[3]!) * 1024;
    } catch (_) {
      return null;
    }
  }

  // ── Given to others ──

  static String _hex(List<int> b) => [for (final x in b) x.toRadixString(16).padLeft(2, '0')].join();

  @override
  Uint8List? read(Uint8List fileHash) => null;

  @override
  Future<Uint8List?> readRangeAsync(Uint8List fileHash, int offset, int length) async {
    final sha = _hex(fileHash);
    final w = where(sha);
    if (w == null || !gives(w.x6)) return null;
    final b = await bytes(sha, offset, length);
    given += b?.length ?? 0;
    return b;
  }

  @override
  Future<PieceMask?> pieceMaskAsync(Uint8List fileHash, int pieceSize) async {
    final w = where(_hex(fileHash));
    return w == null || !gives(w.x6) ? null : PieceMask.full(w.size, pieceSize);
  }
}

class _Hash implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest d) => value = d;
  @override
  void close() {}
}
