/*
 * The worker of a collection job (plan-collections §2c): everything a folder
 * of millions of files costs happens here, never on the isolate that draws
 * (architecture.md §2, performance.md §8.1, §8.5).
 *
 * It owns one store, the file index (`collection_files.zx`): the only writer
 * of that file (performance.md §8.28: a reader never waits, a writer may), so
 * the main isolate reads it by keyed lookups while a job runs.
 *
 * - `files`: each file a collection lists by reference: where it is on this
 *   device, its size and time when read, its hash. What a holder serves by
 *   hash, and what a job compares with to read nothing twice.
 * - `todo`: what is left to read, written while looking, so a phone holds no
 *   list of millions in memory and a job resumed reads on from there.
 * - `walks`: a job's own record (looked at the whole folder yet, totals).
 *
 * Two phases, each told twice a second from its first moment:
 *   looking  walk the folder, compare each file with the index; files known
 *            by their path, size and time go to the catalog at once, the rest
 *            to `todo`
 *   reading  hash what `todo` holds: by the host (Android's own SHA-256,
 *            in the phone's crypto instructions) a group of files at a
 *            time when it can, here a MiB at a time when it cannot
 * The catalog grows a batch at a time (at most [batchMax] files or
 * [batchMs] of work): the main isolate writes the batch into the collection,
 * signed, and acknowledges it; only then are its rows written here, so an
 * interrupted job never thinks a file is listed when it is not.
 */
import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show Digest, sha256;

import '../../platform/work_in_hand.dart';
import '../../storage/store_db.dart';
import 'collection_names.dart';
import 'torrent_lists_io.dart';
import 'collection_thumb.dart';

/// What a job is asked to do: the collection, and each source (a folder or
/// a file on disk, and the path in the collection it goes to).
class CollectionJobSpec {
  const CollectionJobSpec(this.zx, this.sources);
  final String zx;
  final List<(String from, String at)> sources;
}

/// What the file that a folder of this device has at [path] is called in the
/// torrent, by [renamed]; '' when it was taken out of it.
String collectionRenamed(Map<String, String> renamed, String path) {
  if (renamed.isEmpty) return path;
  final own = renamed[path];
  if (own != null) return own;
  for (var i = path.lastIndexOf('/'); i > 0; i = path.lastIndexOf('/', i - 1)) {
    final to = renamed[path.substring(0, i + 1)];
    if (to != null) return to.isEmpty ? '' : '$to${path.substring(i + 1)}';
  }
  return path;
}

/// [renamed] once [from] is called [to] as well ('' taken out).
void collectionRename(Map<String, String> renamed, String from, String to) {
  var was = false;
  for (final k in renamed.keys.toList()) {
    final v = renamed[k]!;
    if (v == from) {
      was = true;
      renamed[k] = to;
    } else if (from.endsWith('/') && v.startsWith(from)) {
      renamed[k] = to.isEmpty ? '' : '$to${v.substring(from.length)}';
    }
  }
  // Something in a folder that was called otherwise before: by that name here.
  for (final e in renamed.entries.toList()) {
    if (e.key.endsWith('/') && e.value.isNotEmpty && from.startsWith(e.value) && from != e.value) {
      renamed['${e.key}${from.substring(e.value.length)}'] = to;
    }
  }
  // Only what this device has by that name itself.
  if (!was) renamed[from] = to;
  renamed.removeWhere((k, v) => k == v);
}

/// What was taken out comes back as [path]: what a folder here has of it counts
/// again.
void collectionCameBack(Map<String, String> renamed, String path) {
  for (final k in [for (final e in renamed.entries) if (e.value.isEmpty && !e.key.endsWith('/')) e.key]) {
    renamed.remove(k);
    if (collectionRenamed(renamed, k) != path) renamed[k] = '';
  }
}

/// Opens the file index's tables (the worker; a reader needs none).
void collectionFilesSchema(dynamic db) {
  db.execute('CREATE TABLE IF NOT EXISTS files (zx TEXT, path TEXT, disk TEXT, '
      'size INTEGER, mtime INTEGER, sha BLOB, PRIMARY KEY (zx, path))');
  db.execute('CREATE INDEX IF NOT EXISTS files_sha ON files (sha)');
  db.execute('CREATE INDEX IF NOT EXISTS files_disk ON files (disk)');
  db.execute('CREATE TABLE IF NOT EXISTS todo (zx TEXT, seq INTEGER, disk TEXT, '
      'path TEXT, size INTEGER, mtime INTEGER, PRIMARY KEY (zx, seq))');
  db.execute('CREATE TABLE IF NOT EXISTS walks (zx TEXT PRIMARY KEY, walked INTEGER, '
      'files INTEGER, bytes INTEGER, known INTEGER, knownBytes INTEGER, readTo INTEGER)');
  // What a walk found, so a file listed before and not found again is taken
  // out once the walk is whole.
  db.execute('CREATE TABLE IF NOT EXISTS seen (zx TEXT, path TEXT, PRIMARY KEY (zx, path))');
  // The pictures whose thumbnail is in the collection (ok 1) or could not be
  // made here (ok 0), so neither is made again.
  db.execute('CREATE TABLE IF NOT EXISTS thumbs (zx TEXT, sha BLOB, ok INTEGER, PRIMARY KEY (zx, sha))');
}

/// Starts a job's worker. [onMessage] gets what it says (see [_work]);
/// the returned port takes `['ack', id]`, `['hashed', id, hashes]`,
/// `'stop'` (cancel: what is left is forgotten) and `'pause'` (what was
/// read is listed, and the next job on this collection goes on from there).
/// [hostHash]: the host hashes files (`['hash', id, paths]`), not this
/// worker.
Future<({Isolate iso, SendPort to})> collectionJobSpawn(
    {required String store,
    required String? secret,
    required CollectionJobSpec spec,
    required void Function(List msg) onMessage,
    int batchMax = 20000,
    int batchMs = 600000,
    Map<String, String> renamed = const {},
    bool keepGone = false,
    bool hostHash = false}) async {
  final port = ReceivePort();
  final ready = Completer<SendPort>();
  final work = WorkInHand.begin('collection-job');
  port.listen((m) {
    if (m is List && m.isNotEmpty && m[0] == 'hello') {
      ready.complete(m[1] as SendPort);
    } else if (m == null) {
      // The worker ended (or died): its last word was 'end', or it never came.
      port.close();
      WorkInHand.end(work);
      onMessage(const ['exit']);
    } else if (m is List) {
      onMessage(m);
    }
  });
  final iso = await Isolate.spawn(
      _work,
      [
        port.sendPort,
        store,
        secret,
        spec.zx,
        [for (final (f, a) in spec.sources) [f, a]],
        batchMax,
        batchMs,
        hostHash,
        renamed,
        keepGone,
      ],
      debugName: 'collection-job',
      onExit: port.sendPort);
  return (iso: iso, to: await ready.future);
}

/// The worker. Says, to the main isolate:
/// - `['looking', found, bytes, known]` while it walks (files found so far
///   and their bytes; those already listed, nothing to read)
/// - `['reading', done, total, bytesDone, bytesTotal, current]` while it reads
/// - `['batch', id, [[path, size, shaHex], ...]]`, answered with `['ack', id]`
/// - `['hash', id, [disk, ...]]` (with [hostHash]), answered with
///   `['hashed', id, [shaHex or null, ...]]`, or `['hashed', id, null]`
///   when the host cannot (this worker hashes from then on)
/// - `['gone', id, [path, ...]]` once every source was looked at whole: files
///   listed before under a source that was read and not found again,
///   answered with `['ack', id]` once they are out of the collection
/// - `['previews', done, bytes, current]` while it makes thumbnails (pictures
///   done, bytes of pictures decoded whole)
/// - `['thumbs', id, [[shaHex, width, height, jpg], ...]]`, answered with
///   `['ack', id]` once they are in the collection
/// - `['left', from, count, [why, ...]]` once a source is looked at whole:
///   how many names in it the torrent does not accept (collection_names.dart)
///   and why, for the first twenty
/// - `['end', state, failed, firstError, perf]`: done, paused, cancelled or
///   failed, and what it cost (counts and milliseconds)
Future<void> _work(List a) async {
  final to = a[0] as SendPort;
  final zx = a[3] as String;
  final sources = [for (final s in a[4] as List) ((s as List)[0] as String, s[1] as String)];
  final batchMax = a[5] as int, batchMs = a[6] as int;
  var hostHash = a[7] as bool;
  // What moderators named otherwise, or took out (''): a folder ends in '/'.
  final renamed = a[8] as Map<String, String>;
  final keepGone = a[9] as bool;
  final inbox = ReceivePort();
  to.send(['hello', inbox.sendPort]);
  var stop = false, pause = false;
  final acks = <int, Completer<void>>{};
  final hashed = <int, Completer<List?>>{};
  inbox.listen((m) {
    if (m == 'stop') {
      stop = true;
      // A batch the main isolate could not write is never acknowledged.
      for (final c in acks.values) {
        c.completeError(StateError('stopped'));
      }
      acks.clear();
      for (final c in hashed.values) {
        c.complete(null);
      }
      hashed.clear();
    }
    // Paused: the loops end where they are, and what was read is still
    // written into the collection (the acks are awaited) and kept here; a
    // group the host has not hashed yet is read first next time.
    if (m == 'pause') {
      stop = pause = true;
      for (final c in hashed.values) {
        c.complete(null);
      }
      hashed.clear();
    }
    if (m is List && m[0] == 'ack') acks.remove(m[1])?.complete();
    if (m is List && m[0] == 'hashed') hashed.remove(m[1])?.complete(m[2] as List?);
  });
  var hashId = 0;
  var failed = 0;
  String? firstError;
  // What it cost, for the `perf: collection-job` line (performance.md §8.5).
  final perf = <String, int>{'looked': 0, 'read': 0, 'readBytes': 0, 'batches': 0,
    'lookMs': 0, 'hashMs': 0, 'ackMs': 0, 'indexMs': 0};
  int ms() => DateTime.now().millisecondsSinceEpoch;
  void fail(String what) {
    failed++;
    firstError ??= what;
  }

  final db = openStoreDbWithSecret(a[1] as String, a[2] as String?, pageSize: 4096);
  try {
    collectionFilesSchema(db);

    // ── the batch: committed to the collection by the main isolate first ──
    final pending = <(String path, String disk, int size, int mtime, String sha, int? seq)>[];
    // The piece lists of the large files in it, by the file's hash.
    final lists = <String, String>{};
    var batchAt = DateTime.now().millisecondsSinceEpoch;
    var batchId = 0;
    Future<void> flush() async {
      if (pending.isEmpty) return;
      final id = ++batchId;
      final done = Completer<void>();
      acks[id] = done;
      var t = ms();
      to.send(['batch', id, [for (final p in pending) [p.$1, p.$3, p.$5]],
        {for (final p in pending) if (lists[p.$5] case final ph?) p.$1: ph}]);
      lists.clear();
      try {
        await done.future;
      } catch (_) {
        // Not written into the collection: not noted as listed either, so
        // the next job reads these again.
        pending.clear();
        return;
      }
      perf['ackMs'] = perf['ackMs']! + ms() - t;
      perf['batches'] = perf['batches']! + 1;
      t = ms();
      db.transaction(() {
        // Many rows a statement: one at a time cost five times as much.
        for (var i = 0; i < pending.length; i += 50) {
          final rows = pending.skip(i).take(50).toList();
          db.execute('INSERT OR REPLACE INTO files (zx, path, disk, size, mtime, sha) VALUES '
              '${List.filled(rows.length, '(?, ?, ?, ?, ?, ?)').join(', ')}', [
            for (final p in rows) ...[zx, p.$1, p.$2, p.$3, p.$4, _bytesOf(p.$5)],
          ]);
        }
        // How far the reading went: a job resumed starts after it.
        final last = pending.map((p) => p.$6 ?? -1).fold(-1, (a, b) => a > b ? a : b);
        if (last >= 0) db.execute('UPDATE walks SET readTo = ? WHERE zx = ?', [last, zx]);
      });
      perf['indexMs'] = perf['indexMs']! + ms() - t;
      pending.clear();
      batchAt = DateTime.now().millisecondsSinceEpoch;
    }

    bool batchFull() =>
        pending.length >= batchMax ||
        DateTime.now().millisecondsSinceEpoch - batchAt >= batchMs;

    var toldAt = 0;
    bool time() {
      final now = DateTime.now().millisecondsSinceEpoch;
      if (now - toldAt < 500) return false;
      toldAt = now;
      return true;
    }

    // ── thumbnails, a batch at a time (at most 100 or 4 MiB), written into
    // the collection by the main isolate before they are noted here ──
    Future<void> makeThumbs() async {
      final known = db.prepare('SELECT COUNT(*) AS n FROM thumbs WHERE zx = ? AND sha = ?');
      final made = <(String, int, int, Uint8List)>[];
      final failedShas = <String>[];
      var madeBytes = 0, decoded = 0, doneN = 0;
      Future<bool> send() async {
        if (made.isEmpty && failedShas.isEmpty) return true;
        if (made.isNotEmpty) {
          final id = ++batchId;
          final done = Completer<void>();
          acks[id] = done;
          to.send(['thumbs', id, [for (final m in made) [m.$1, m.$2, m.$3, m.$4]]]);
          try {
            await done.future;
          } catch (_) {
            made.clear();
            failedShas.clear();
            return false;
          }
        }
        db.transaction(() {
          for (final m in made) {
            db.execute('INSERT OR REPLACE INTO thumbs (zx, sha, ok) VALUES (?, ?, 1)', [zx, _bytesOf(m.$1)]);
          }
          for (final h in failedShas) {
            db.execute('INSERT OR REPLACE INTO thumbs (zx, sha, ok) VALUES (?, ?, 0)', [zx, _bytesOf(h)]);
          }
        });
        made.clear();
        failedShas.clear();
        madeBytes = 0;
        return true;
      }

      var last = '';
      final asked = <String>{};
      try {
        while (!stop) {
          final page = db.select(
              'SELECT path, disk, size, sha FROM files WHERE zx = ? AND path > ? ORDER BY path LIMIT 200',
              [zx, last]);
          if (page.isEmpty) break;
          for (final r in page) {
            if (stop) break;
            last = r['path'] as String;
            if (!collectionThumbable(last)) continue;
            final shaHex = _hexOf(r['sha']);
            if (shaHex.isEmpty || !asked.add(shaHex)) continue;
            if ((known.select([zx, r['sha']]).first['n'] as num) > 0) continue;
            final t = _thumbOfFile(r['disk'] as String, r['size'] as int, (n) => decoded += n);
            if (t == null) {
              failedShas.add(shaHex);
            } else {
              made.add((shaHex, t.width, t.height, t.jpg));
              madeBytes += t.jpg.length;
            }
            doneN++;
            if (time()) {
              to.send(['previews', doneN, decoded, last]);
              await Future<void>.delayed(Duration.zero);
            }
            if ((made.length >= 100 || madeBytes >= 4 << 20) && !await send()) return;
          }
        }
        to.send(['previews', doneN, decoded, last]);
        await send();
      } finally {
        known.dispose();
      }
    }

    // ── what is gone: listed before, under a source that was read, not
    // found again (a source that is not there, a card taken out, takes
    // nothing out) ──
    final readRoots = <String>[];
    Future<void> takeOutGone() async {
      bool underRead(String disk) =>
          readRoots.any((r) => disk == r || disk.startsWith(r.endsWith('/') ? r : '$r/'));
      final seenQ = db.prepare('SELECT COUNT(*) AS n FROM seen WHERE zx = ? AND path = ?');
      var last = '';
      final gone = <(String, Object?)>[];
      Future<bool> send() async {
        if (gone.isEmpty) return true;
        final id = ++batchId;
        final done = Completer<void>();
        acks[id] = done;
        to.send(['gone', id, [for (final g in gone) g.$1]]);
        try {
          await done.future;
        } catch (_) {
          gone.clear();
          return false;
        }
        db.transaction(() {
          for (final g in gone) {
            db.execute('DELETE FROM files WHERE zx = ? AND path = ?', [zx, g.$1]);
            final other = db.select('SELECT 1 AS one FROM files WHERE zx = ? AND sha = ? LIMIT 1', [zx, g.$2]);
            if (other.isEmpty) db.execute('DELETE FROM thumbs WHERE zx = ? AND sha = ?', [zx, g.$2]);
          }
        });
        gone.clear();
        return true;
      }

      try {
        while (!stop) {
          final page = db.select(
              'SELECT path, disk, sha FROM files WHERE zx = ? AND path > ? ORDER BY path LIMIT 500', [zx, last]);
          if (page.isEmpty) break;
          for (final r in page) {
            last = r['path'] as String;
            if (!underRead(r['disk'] as String)) continue;
            if ((seenQ.select([zx, last]).first['n'] as num) > 0) continue;
            gone.add((last, r['sha']));
          }
          if (gone.length >= 500 && !await send()) return;
          await Future<void>.delayed(Duration.zero);
        }
        if (!stop) await send();
      } finally {
        seenQ.dispose();
        db.execute('DELETE FROM seen WHERE zx = ?', [zx]);
      }
    }

    // ── looking ──
    final walk = db.select('SELECT walked, files, bytes, known, knownBytes, readTo FROM walks WHERE zx = ? LIMIT 1', [zx]);
    var after = walk.isEmpty ? -1 : (walk.first['readTo'] as int? ?? -1);
    var found = 0, bytes = 0, known = 0, knownBytes = 0;
    if (walk.isEmpty || walk.first['walked'] != 1) {
      db.execute('DELETE FROM todo WHERE zx = ?', [zx]);
      var seq = 0;
      final todo = <List<Object?>>[];
      void writeTodo() {
        if (todo.isEmpty) return;
        db.transaction(() {
          for (var i = 0; i < todo.length; i += 50) {
            final rows = todo.skip(i).take(50).toList();
            db.execute('INSERT INTO todo (zx, seq, disk, path, size, mtime) VALUES '
                '${List.filled(rows.length, '(?, ?, ?, ?, ?, ?)').join(', ')}', [for (final t in rows) ...t]);
          }
        });
        todo.clear();
      }

      to.send(['looking', 0, 0, 0]);
      // Nothing listed by reference on this device yet: nothing to compare.
      final empty = db.select('SELECT 1 AS one FROM files LIMIT 1').firstOrNull == null;
      // Listed here before: what the walk does not find again is taken out.
      final listedBefore =
          db.select('SELECT 1 AS one FROM files WHERE zx = ? LIMIT 1', [zx]).firstOrNull != null;
      db.execute('DELETE FROM seen WHERE zx = ?', [zx]);
      final seen = <String>[];
      void writeSeen() {
        if (seen.isEmpty) return;
        db.transaction(() {
          for (var i = 0; i < seen.length; i += 100) {
            final rows = seen.skip(i).take(100).toList();
            db.execute('INSERT OR IGNORE INTO seen (zx, path) VALUES '
                '${List.filled(rows.length, '(?, ?)').join(', ')}', [for (final p in rows) ...[zx, p]]);
          }
        });
        seen.clear();
      }

      final mineQ = db.prepare('SELECT size, mtime FROM files WHERE zx = ? AND path = ? LIMIT 1');
      final beforeQ = db.prepare('SELECT size, mtime, sha FROM files WHERE disk = ? LIMIT 1');
      var yieldAt = DateTime.now().millisecondsSinceEpoch;
      final lookAt = ms();
      for (final (from, at) in sources) {
        if (stop) break;
        var leftOut = 0;
        final leftSome = <String>[];
        void left(String rel, String why) {
          if (leftOut++ < 20) leftSome.add('$rel: $why');
        }

        if (FileSystemEntity.typeSync(from, followLinks: false) != FileSystemEntityType.notFound) {
          readRoots.add(File(from).absolute.path);
        }
        for (final chunk in _walk(from, at, fail, left)) {
          if (stop) break;
          for (final g in chunk) {
            final as = collectionRenamed(renamed, g.path);
            if (as.isEmpty) continue;
            final f = (disk: g.disk, path: as, size: g.size, mtime: g.mtime);
            found++;
            if (listedBefore) seen.add(f.path);
            bytes += f.size;
            // Two keyed reads, prepared once: listed here already, or read
            // before under another name. (zx reads an `IN (...)` list as a
            // filter over the whole table, so no list of paths is asked.)
            (int, int)? m;
            (int, int, String)? b;
            if (!empty) {
              final r = mineQ.select([zx, f.path]);
              if (r.isNotEmpty) m = (r.first['size'] as int, r.first['mtime'] as int);
              if (m == null) {
                final o = beforeQ.select([f.disk]);
                if (o.isNotEmpty) {
                  b = (o.first['size'] as int, o.first['mtime'] as int, _hexOf(o.first['sha']));
                }
              }
            }
            if (m != null && m.$1 == f.size && m.$2 == f.mtime) {
              known++;
              knownBytes += f.size;
            } else if (b != null && b.$1 == f.size && b.$2 == f.mtime) {
              known++;
              knownBytes += f.size;
              pending.add((f.path, f.disk, f.size, f.mtime, b.$3, null));
            } else {
              todo.add([zx, seq++, f.disk, f.path, f.size, f.mtime]);
            }
          }
          if (todo.length >= 2000) writeTodo();
          if (seen.length >= 2000) writeSeen();
          if (batchFull()) {
            writeTodo();
            await flush();
          }
          if (time()) to.send(['looking', found, bytes, known]);
          // A turn of this isolate's loop now and then: a stop is heard.
          final now = DateTime.now().millisecondsSinceEpoch;
          if (now - yieldAt > 100) {
            yieldAt = now;
            await Future<void>.delayed(Duration.zero);
          }
        }
        if (!stop) to.send(['left', from, leftOut, leftSome]);
      }
      writeTodo();
      writeSeen();
      mineQ.dispose();
      beforeQ.dispose();
      if (!stop && listedBefore && !keepGone) await takeOutGone();
      perf['looked'] = found;
      perf['lookMs'] = ms() - lookAt - perf['ackMs']!;
      if (!stop) {
        db.execute('INSERT OR REPLACE INTO walks (zx, walked, files, bytes, known, knownBytes, readTo) '
            'VALUES (?, 1, ?, ?, ?, ?, -1)', [zx, found, bytes, known, knownBytes]);
      }
    } else {
      final w = walk.first;
      found = w['files'] as int;
      bytes = w['bytes'] as int;
      known = w['known'] as int;
      knownBytes = w['knownBytes'] as int;
    }

    // ── reading ──
    if (!stop) {
      // What was read before an interruption counts as done.
      final left = db.select('SELECT COUNT(*) AS n, TOTAL(size) AS b FROM todo WHERE zx = ? AND seq > ? LIMIT 1', [zx, after]);
      final leftN = (left.first['n'] as num).toInt();
      final leftB = (left.first['b'] as num).toInt();
      var done = found - leftN, bytesDone = bytes - leftB;
      var current = '';
      to.send(['reading', done, found, bytesDone, bytes, current]);
      while (!stop) {
        final page = db.select(
            'SELECT seq, disk, path, size, mtime FROM todo WHERE zx = ? AND seq > ? ORDER BY seq LIMIT 200',
            [zx, after]);
        if (page.isEmpty) break;
        // One file read: listed with the next batch when it has a hash.
        Future<void> read(Map<String, Object?> r, String? read, {int bytesRead = 0}) async {
          // `<sha256>` or, for a large file, `<sha256>|<piece list>`.
          final (sha, ph) = TorrentLists.take(read, '${File(a[1] as String).parent.path}/pieces');
          if (sha != null && ph != null) lists[sha] = ph;
          after = r['seq'] as int;
          current = r['path'] as String;
          bytesDone += bytesRead;
          perf['read'] = perf['read']! + 1;
          perf['readBytes'] = perf['readBytes']! + (r['size'] as int);
          done++;
          if (sha != null) {
            pending.add((current, r['disk'] as String, r['size'] as int, r['mtime'] as int, sha, after));
          }
          if (batchFull()) await flush();
          if (time()) {
            to.send(['reading', done, found, bytesDone, bytes, current]);
            // A turn of the loop: a stop is heard among small files too.
            await Future<void>.delayed(Duration.zero);
          }
        }

        var i = 0;
        while (i < page.length && !stop) {
          if (hostHash) {
            // A group for the host: at most 64 files or 256 MiB (one file
            // of gigabytes alone), so a stop is heard within a second or so.
            final group = <Map<String, Object?>>[];
            var groupBytes = 0;
            while (i + group.length < page.length && group.length < 64) {
              final r = page[i + group.length];
              final size = r['size'] as int;
              if (group.isNotEmpty && groupBytes + size > 256 << 20) break;
              group.add({for (final k in ['seq', 'disk', 'path', 'size', 'mtime']) k: r[k]});
              groupBytes += size;
            }
            final id = ++hashId;
            final answer = hashed[id] = Completer<List?>();
            final h0 = ms();
            to.send(['hash', id, [for (final r in group) r['disk']]]);
            final shas = await answer.future;
            if (shas == null) {
              // Cancelled, or the host cannot: this worker hashes from here.
              if (!stop) hostHash = false;
              continue;
            }
            perf['hashMs'] = perf['hashMs']! + ms() - h0;
            for (var k = 0; k < group.length; k++) {
              final sha = k < shas.length ? shas[k] as String? : null;
              if (sha == null) fail('${group[k]['disk']}: not read');
              await read(group[k], sha, bytesRead: group[k]['size'] as int);
            }
            i += group.length;
            // Told after each group, before the next is asked: what the
            // owner counts (a battery's share) is never a group behind.
            to.send(['reading', done, found, bytesDone, bytes, current]);
            continue;
          }
          final row = page[i++];
          final r = {for (final k in ['seq', 'disk', 'path', 'size', 'mtime']) k: row[k]};
          current = r['path'] as String;
          final h0 = ms();
          final sha = await _hash(r['disk'] as String, (n) {
            bytesDone += n;
            if (time()) to.send(['reading', done, found, bytesDone, bytes, current]);
          }, fail);
          perf['hashMs'] = perf['hashMs']! + ms() - h0;
          await read(r, sha);
        }
      }
      to.send(['reading', done, found, bytesDone, bytes, current]);
    }
    await flush();

    // ── thumbnails: each picture listed by reference that has none yet ──
    if (!stop) await makeThumbs();
    if (pause) {
      // Paused (waiting for a charger): what was read is listed, and what
      // is left stays in `todo` for the next job to read on from.
      to.send(['end', 'paused', failed, firstError, perf]);
      return;
    }
    // Done, or stopped by its owner: nothing to go on with. (A job cut short
    // by the app stopping never gets here, and goes on where it was.)
    db.execute('DELETE FROM walks WHERE zx = ?', [zx]);
    db.execute('DELETE FROM todo WHERE zx = ?', [zx]);
    to.send(['end', stop ? 'cancelled' : 'done', failed, firstError, perf]);
  } catch (e) {
    to.send(['end', 'failed', failed, '$e', perf]);
  } finally {
    db.dispose();
    inbox.close();
  }
}

/// A file found: where it is, its path in the collection, size and time.
typedef _Found = ({String disk, String path, int size, int mtime});

/// Every file under [from] (or [from] itself), with its path in the
/// collection under [at], in chunks of at most 500; hidden ones (a name
/// starting with a dot) and links left out without a word, and a name the
/// torrent does not accept (collection_names.dart, or one differing only in
/// case from a name before it in the same folder) told to [left] with why:
/// a folder so named is left out with all in it. Synchronous: this is a
/// worker, and a directory read and a stat each cost a round trip to the
/// I/O thread when asked asynchronously (ten times slower on a card).
Iterable<List<_Found>> _walk(String from, String at, void Function(String) fail,
    void Function(String rel, String why) left) sync* {
  final base = at.replaceAll(RegExp(r'/+$'), '');
  String under(String rel) => base.isEmpty ? rel : '$base/$rel';
  final type = FileSystemEntity.typeSync(from, followLinks: false);
  if (type == FileSystemEntityType.file) {
    final name = from.split('/').last;
    final why = torrentNameRefusal(name);
    if (why != null) {
      left(name, why);
      return;
    }
    final st = File(from).statSync();
    yield [(disk: File(from).absolute.path, path: under(name), size: st.size,
        mtime: st.modified.millisecondsSinceEpoch)];
    return;
  }
  if (type != FileSystemEntityType.directory) return;
  final root = Directory(from).absolute.path;
  final dirs = <String>[root];
  while (dirs.isNotEmpty) {
    final d = dirs.removeLast();
    List<FileSystemEntity> list;
    try {
      list = Directory(d).listSync(followLinks: false);
    } catch (e) {
      fail('$d: $e');
      continue;
    }
    // By name, so which of two names alike but for case is kept does not
    // depend on the order the disk lists them in.
    list.sort((a, b) => a.path.compareTo(b.path));
    final seen = <String>{};
    var chunk = <_Found>[];
    for (final e in list) {
      final name = e.path.substring(e.path.lastIndexOf('/') + 1);
      if (name.startsWith('.')) continue;
      if (e is! Directory && e is! File) continue;
      final rel = e.path.substring(root.length + 1);
      final why = torrentNameRefusal(name, folder: e is Directory) ??
          (seen.add(name.toLowerCase()) ? null : 'another name here differs from it only in case');
      if (why != null) {
        left(e is Directory ? '$rel/' : rel, why);
        continue;
      }
      if (e is Directory) {
        dirs.add(e.path);
      } else if (e is File) {
        try {
          final st = e.statSync();
          chunk.add((disk: e.path, path: under(rel), size: st.size,
              mtime: st.modified.millisecondsSinceEpoch));
        } catch (err) {
          fail('${e.path}: $err');
        }
        if (chunk.length >= 500) {
          yield chunk;
          chunk = [];
        }
      }
    }
    if (chunk.isNotEmpty) yield chunk;
  }
}

/// The hash of the file at [disk], a MiB at a time, telling [bytes] as it
/// goes; null (and [fail]) when it cannot be read. Synchronous reads (this
/// is a worker), with a turn of the loop every 64 MiB so a stop is heard
/// in a file of gigabytes.
Future<String?> _hash(String disk, void Function(int) bytes, void Function(String) fail) async {
  RandomAccessFile? raf;
  try {
    raf = File(disk).openSync();
    final sink = _Sink();
    final h = sha256.startChunkedConversion(sink);
    final pieces = TorrentLists.cutterFor(raf.lengthSync());
    final buf = _buf;
    var since = 0;
    while (true) {
      final n = raf.readIntoSync(buf);
      if (n <= 0) break;
      h.add(n == buf.length ? buf : Uint8List.sublistView(buf, 0, n));
      pieces?.add(buf, n);
      bytes(n);
      since += n;
      if (since >= 64 << 20) {
        since = 0;
        await Future<void>.delayed(Duration.zero);
      }
    }
    h.close();
    return TorrentLists.join(sink.value.toString(), pieces?.close());
  } catch (e) {
    fail('$disk: $e');
    return null;
  } finally {
    raf?.closeSync();
  }
}

/// The thumbnail of the picture at [disk] ([size] bytes): its EXIF one when
/// it has a good one (its first bytes read), else the whole picture decoded
/// ([decoded] told how many bytes); null when neither works.
CollectionThumb? _thumbOfFile(String disk, int size, void Function(int) decoded) {
  RandomAccessFile? raf;
  try {
    raf = File(disk).openSync();
    final head = raf.readSync(size < collectionThumbHead ? size : collectionThumbHead);
    final exif = collectionThumbFromExif(head);
    if (exif != null) return exif;
    if (size > collectionThumbSourceMax) return null;
    raf.setPositionSync(0);
    final all = raf.readSync(size);
    decoded(size);
    return collectionThumbOf(all);
  } catch (_) {
    return null;
  } finally {
    raf?.closeSync();
  }
}

/// The one read buffer (a MiB zeroed per file was most of the cost of a
/// folder of small files).
final Uint8List _buf = Uint8List(1 << 20);

Uint8List _bytesOf(String hex) => Uint8List.fromList([
      for (var i = 0; i + 1 < hex.length; i += 2) int.parse(hex.substring(i, i + 2), radix: 16),
    ]);

String _hexOf(Object? v) =>
    v is List<int> ? v.map((b) => b.toRadixString(16).padLeft(2, '0')).join() : '${v ?? ''}';

class _Sink implements Sink<Digest> {
  late Digest value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}
