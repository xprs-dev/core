/*
 * Where an archiver keeps the sealed LXMF messages it holds as a propagation
 * node (app/docs/lxmf.md section 3): one zx store, `lxmf_prop.zx`, apart from
 * the XPRS archive and never served in a history answer.
 *
 * Kept 30 days, at most [maxBytes] in all, oldest out first. Every read is
 * keyed (by transient id, or by recipient through an index); the running
 * byte total is read once at open and kept, so no request counts the table
 * (performance.md 8.7). Commits are one per upload or fetch, which is how
 * often these happen: a few a minute on a busy node, not per packet.
 */
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart';

import '../../platform/fs.dart';
import '../../storage/store_db.dart';
import '../log_service.dart';

class LxmfPropZxStore implements LxmfPropagationStore {
  LxmfPropZxStore(
    this.dir, {
    this.maxBytes = 256 * 1024 * 1024,
    this.maxAge = const Duration(days: 30),
  });

  final String dir;
  final int maxBytes;
  final Duration maxAge;

  ZxSqlDb? _db;
  int _bytes = 0;
  int _count = 0;
  int evicted = 0;

  int get bytes => _bytes;
  int get count => _count;

  static String _hex(List<int> b) =>
      b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

  ZxSqlDb? _open() {
    final have = _db;
    if (have != null) return have;
    final path = '$dir/lxmf_prop.zx';
    try {
      fs.directory(dir).createSync(recursive: true);
      // Sealed for somebody else: nothing in it is ours to protect beyond
      // what the sender's encryption already does, so a plain store.
      final db = openStoreDb(path, kind: StoreKind.plain, autoCompact: false);
      db.execute('''
        CREATE TABLE IF NOT EXISTS held (
          tid TEXT PRIMARY KEY,
          dest TEXT NOT NULL,
          size INTEGER NOT NULL,
          stamp INTEGER NOT NULL,
          at INTEGER NOT NULL,
          data BLOB NOT NULL
        );
        CREATE INDEX IF NOT EXISTS held_dest ON held(dest, size);
        CREATE INDEX IF NOT EXISTS held_at ON held(at);
      ''');
      final r = db.select('SELECT COUNT(*) AS n, SUM(size) AS b FROM held');
      _count = (r.first['n'] as int?) ?? 0;
      _bytes = (r.first['b'] as int?) ?? 0;
      _db = db;
      return db;
    } catch (e) {
      LogService.instance.add('LXMF prop: cannot open $path: $e');
      return null;
    }
  }

  void close() {
    try {
      _db?.dispose();
    } catch (_) {}
    _db = null;
  }

  @override
  Future<bool> put(Uint8List transientId, Uint8List destHash, Uint8List entry,
      int stampValue) async {
    final db = _open();
    if (db == null || entry.length > maxBytes) return false;
    final tid = _hex(transientId);
    try {
      if (_holds(db, tid)) return false;
      final now = DateTime.now().millisecondsSinceEpoch;
      _expire(db, now);
      // Oldest out until the new one fits; a bounded number of rows per
      // put, since each removed row frees at least one entry's bytes.
      while (_bytes + entry.length > maxBytes && _count > 0) {
        final old = db.select(
            'SELECT tid, size FROM held ORDER BY at ASC LIMIT 16');
        if (old.isEmpty) break;
        for (final o in old) {
          if (_bytes + entry.length <= maxBytes) break;
          db.execute('DELETE FROM held WHERE tid = ?', [o['tid']]);
          _bytes -= o['size'] as int;
          _count--;
          evicted++;
        }
      }
      db.execute(
          'INSERT INTO held (tid, dest, size, stamp, at, data) '
          'VALUES (?, ?, ?, ?, ?, ?)',
          [tid, _hex(destHash), entry.length, stampValue, now, entry]);
      _bytes += entry.length;
      _count++;
      db.maybeCompact(factor: 2, minGrowth: 4 << 20);
      return true;
    } catch (e) {
      LogService.instance.add('LXMF prop: put failed: $e');
      return false;
    }
  }

  static bool _holds(ZxSqlDb db, String tid) =>
      ((db.select('SELECT COUNT(*) AS n FROM held WHERE tid = ?', [tid])
              .first['n'] as int?) ??
          0) >
      0;

  void _expire(ZxSqlDb db, int now) {
    final cutoff = now - maxAge.inMilliseconds;
    final old = db.select(
        'SELECT tid, size FROM held WHERE at < ? LIMIT 256', [cutoff]);
    for (final o in old) {
      db.execute('DELETE FROM held WHERE tid = ?', [o['tid']]);
      _bytes -= o['size'] as int;
      _count--;
    }
  }

  @override
  Future<bool> has(Uint8List transientId) async {
    final db = _open();
    if (db == null) return false;
    return _holds(db, _hex(transientId));
  }

  @override
  Future<List<LxmfHeld>> heldFor(Uint8List destHash) async {
    final db = _open();
    if (db == null) return const [];
    final rows = db.select(
        'SELECT tid, size FROM held WHERE dest = ? ORDER BY size ASC LIMIT 1000',
        [_hex(destHash)]);
    return [
      for (final r in rows)
        LxmfHeld(_unhex(r['tid'] as String), r['size'] as int),
    ];
  }

  @override
  Future<Uint8List?> get(Uint8List transientId) async {
    final db = _open();
    if (db == null) return null;
    final rows = db.select(
        'SELECT data FROM held WHERE tid = ?', [_hex(transientId)]);
    if (rows.isEmpty) return null;
    return Uint8List.fromList(rows.first['data'] as List<int>);
  }

  @override
  Future<bool> remove(Uint8List transientId, Uint8List destHash) async {
    final db = _open();
    if (db == null) return false;
    final tid = _hex(transientId);
    final rows = db.select('SELECT size FROM held WHERE tid = ? AND dest = ?',
        [tid, _hex(destHash)]);
    if (rows.isEmpty) return false;
    db.execute('DELETE FROM held WHERE tid = ?', [tid]);
    _bytes -= rows.first['size'] as int;
    _count--;
    return true;
  }

  Map<String, Object?> stats() {
    _open();
    return {'held': _count, 'bytes': _bytes, 'cap': maxBytes, 'evicted': evicted};
  }

  static Uint8List _unhex(String h) => Uint8List.fromList([
        for (var i = 0; i < h.length; i += 2)
          int.parse(h.substring(i, i + 2), radix: 16),
      ]);
}
