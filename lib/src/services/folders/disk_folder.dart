/*
 * DiskFolderSource — serve an owner's on-disk directory by content hash, WITHOUT
 * copying the files into the zx archive. Indexes a directory (sha256 -> path)
 * and serves bytes straight from disk. The folder's master key file and dotfiles
 * are excluded from the index so they are never published or served.
 *
 * Headless: dart:io + crypto only. Used by disk_folder_manager (owner sync) and
 * registered into the file node's serve source via CompositeFileSource.
 */
import 'dart:convert';
import 'dart:typed_data';

import 'package:file/file.dart';

import 'package:crypto/crypto.dart' as crypto;
import '../../util/digest_sink.dart';

import 'package:reticulum/reticulum.dart' show PieceMask, RangedFileSource;
import '../../platform/fs.dart';
import 'package:xprs_core/src/platform/off_thread.dart';

/// The hidden key file kept inside an owned folder (excluded from sharing).
const String kFolderKeyFile = '.folder.json';

/// [length] bytes of the file at [path] from [offset] (fewer at its end), or
/// null when it cannot be read or [offset] is past the end. One seek and one
/// bounded read: how a file on disk is served in ranges without holding it.
/// [size], when known, saves a stat.
Uint8List? readFileRange(String path, int offset, int length, {int? size}) {
  RandomAccessFile? raf;
  try {
    final f = fs.file(path);
    final total = size ?? f.lengthSync();
    if (offset < 0 || length <= 0 || offset >= total) return null;
    final end = (offset + length > total) ? total : offset + length;
    raf = f.openSync();
    raf.setPositionSync(offset);
    return raf.readSync(end - offset);
  } catch (_) {
    return null;
  } finally {
    try {
      raf?.closeSync();
    } catch (_) {}
  }
}

class DiskFile {
  final String sha; // sha256 hex (64)
  final String name; // path relative to the folder root, '/'-separated
  final int size;
  final String path; // absolute path on disk
  final int mtimeMs; // file modified time (epoch ms)
  const DiskFile(this.sha, this.name, this.size, this.path,
      [this.mtimeMs = 0]);

  String get ext {
    final dot = name.lastIndexOf('.');
    final slash = name.lastIndexOf('/');
    return (dot > slash && dot >= 0) ? name.substring(dot + 1).toLowerCase() : 'bin';
  }
}

/// One cached hash result, keyed by absolute path. Lets a re-scan skip
/// re-hashing a file whose size and mtime are unchanged.
class _HashEntry {
  final int size;
  final int mtimeMs;
  final String sha;
  const _HashEntry(this.size, this.mtimeMs, this.sha);
}

/// Catches the single [crypto.Digest] emitted by a chunked sha256 conversion.
/// A hash-cache entry as it crosses to a worker isolate: (size, mtimeMs, sha).
typedef _Cached = (int, int, String);

/// What one directory walk produced.
typedef _Walk = ({
  List<DiskFile> files,
  Map<String, String> byHash,
  Map<String, _Cached> cache,
});

class DiskFolderSource implements RangedFileSource {
  final String dirPath;
  final Map<String, String> _byHash = {}; // hex32 -> absolute path
  // Per-file hash cache so a re-scan only re-reads files that actually changed
  // (the sync timer rescans every 60s — without this it re-hashed everything).
  final Map<String, _HashEntry> _hashCache = {}; // abs path -> entry
  List<DiskFile> _files = const [];

  /// Where the hashes are kept between runs, or null for memory only. A
  /// large folder (the maps, 140 GB) is hashed once: a restart reads this
  /// and re-hashes only files whose size or modified time changed.
  final String? indexPath;

  /// Whether files in subfolders are part of the folder. A shared folder of
  /// published files (`/srv/maps`) takes only its top level; its tools live
  /// in a subfolder beside them.
  final bool recursive;

  DiskFolderSource(this.dirPath, {this.indexPath, this.recursive = true}) {
    _loadIndex();
  }

  void _loadIndex() {
    final p = indexPath;
    if (p == null) return;
    try {
      final m = jsonDecode(fs.file(p).readAsStringSync());
      if (m is! Map || m['v'] != 1 || m['files'] is! Map) return;
      for (final e in (m['files'] as Map).entries) {
        final v = e.value;
        if (v is List && v.length == 3 && v[0] is int && v[1] is int && v[2] is String) {
          _hashCache['${e.key}'] = _HashEntry(v[0] as int, v[1] as int, v[2] as String);
        }
      }
    } catch (_) {
      // no index yet, or a broken one: the next scan hashes and writes it
    }
  }

  void _saveIndex() {
    final p = indexPath;
    if (p == null) return;
    try {
      final tmp = fs.file('$p.tmp');
      tmp.parent.createSync(recursive: true);
      tmp.writeAsStringSync(jsonEncode({
        'v': 1,
        'files': {
          for (final e in _hashCache.entries) e.key: [e.value.size, e.value.mtimeMs, e.value.sha],
        },
      }));
      tmp.renameSync(p);
    } catch (_) {}
  }

  List<DiskFile> get files => _files;
  int get fileCount => _files.length;

  /// (Re)build the index from the directory contents, on the calling isolate.
  /// Returns the file list.
  List<DiskFile> scan() => _apply(_walk(dirPath, _cacheOut(), recursive));

  /// Same result as [scan], built on a worker isolate; used at startup and by
  /// the periodic owner sync. The walk (`listSync`, `statSync`) and the sha256
  /// of every changed file used to run here with a yield every 4 MiB, and the
  /// hash cache lives only in memory, so each launch re-hashed every shared
  /// file on the UI isolate: 12.8 s of main-isolate CPU in the first 30 s on
  /// the desktop, and typing lagged until it finished (architecture.md 2).
  Future<List<DiskFile>> scanAsync() async =>
      _apply(await offThread(_walkOffThread, (dirPath, _cacheOut(), recursive)));

  static _Walk _walkOffThread((String, Map<String, _Cached>, bool) m) =>
      _walk(m.$1, m.$2, m.$3);

  Map<String, _Cached> _cacheOut() => {
        for (final e in _hashCache.entries)
          e.key: (e.value.size, e.value.mtimeMs, e.value.sha),
      };

  List<DiskFile> _apply(_Walk walked) {
    final changed = walked.cache.length != _hashCache.length ||
        walked.cache.entries.any((e) {
          final h = _hashCache[e.key];
          return h == null || h.size != e.value.$1 || h.mtimeMs != e.value.$2 || h.sha != e.value.$3;
        });
    _hashCache
      ..clear()
      ..addAll({
        for (final e in walked.cache.entries)
          e.key: _HashEntry(e.value.$1, e.value.$2, e.value.$3),
      });
    // Swap in the freshly-built index atomically.
    _byHash
      ..clear()
      ..addAll(walked.byHash);
    _files = walked.files;
    if (changed) _saveIndex();
    return _files;
  }

  /// Index [dirPath], reusing [cache] for files whose size and mtime are
  /// unchanged. Self-contained so it can run on any isolate.
  static _Walk _walk(String dirPath, Map<String, _Cached> cache, bool recursive) {
    final out = <DiskFile>[];
    final byHash = <String, String>{};
    final kept = <String, _Cached>{};
    final root = fs.directory(dirPath);
    if (!root.existsSync()) {
      return (files: const <DiskFile>[], byHash: byHash, cache: kept);
    }
    final base = root.absolute.path;
    final List<FileSystemEntity> all;
    try {
      all = root.listSync(recursive: recursive, followLinks: false);
    } on FileSystemException {
      // Moved or taken out since the question above (a torrent moved while it
      // was looked at in the background): as if it had not been there.
      if (root.existsSync()) rethrow;
      return (files: const <DiskFile>[], byHash: byHash, cache: kept);
    }
    for (final e in all) {
      if (e is! File) continue;
      final abs = e.absolute.path;
      var rel = abs.startsWith(base) ? abs.substring(base.length) : abs;
      rel = rel.replaceAll('\\', '/');
      if (rel.startsWith('/')) rel = rel.substring(1);
      // Skip the key file and any dot-prefixed file or path segment.
      if (rel.isEmpty) continue;
      if (rel == kFolderKeyFile) continue;
      if (rel.split('/').any((s) => s.startsWith('.'))) continue;
      // A file still being written (a download, a cut) is `<name>.part`
      // until it is renamed into place: hashing it would be hashing bytes
      // that are about to change.
      if (rel.endsWith('.part')) continue;
      try {
        final stat = e.statSync();
        final size = stat.size;
        final mtime = stat.modified.millisecondsSinceEpoch;
        final cached = cache[abs];
        final String sha;
        if (cached != null && cached.$1 == size && cached.$2 == mtime) {
          sha = cached.$3; // unchanged: reuse, no re-read
        } else {
          sha = _hashFile(e); // streaming hash, bounded memory
        }
        // Only files still present are kept, so vanished ones drop out.
        kept[abs] = (size, mtime, sha);
        byHash[sha] = abs;
        out.add(DiskFile(sha, rel, size, abs, mtime));
      } catch (_) {
        // unreadable file: skip it
      }
    }
    return (files: out, byHash: byHash, cache: kept);
  }

  /// sha256 of a file read in fixed-size chunks, so memory stays bounded
  /// regardless of file size (the old readAsBytesSync loaded the whole file;
  /// over a big shared tree that was the out-of-memory).
  static String _hashFile(File f) {
    final catcher = DigestSink();
    final input = crypto.sha256.startChunkedConversion(catcher);
    final raf = f.openSync();
    try {
      const chunkSize = 1 << 16; // 64 KiB
      while (true) {
        final chunk = raf.readSync(chunkSize);
        if (chunk.isEmpty) break;
        input.add(chunk);
      }
    } finally {
      raf.closeSync();
    }
    input.close();
    return _hex(catcher.value!.bytes);
  }

  @override
  Uint8List? read(Uint8List fileHash) {
    final path = _byHash[_hex(fileHash)];
    if (path == null) return null;
    try {
      return fs.file(path).readAsBytesSync();
    } catch (_) {
      return null;
    }
  }

  bool has(Uint8List fileHash) => _byHash.containsKey(_hex(fileHash));

  /// The file's real path on disk, when this folder is the one serving it.
  /// Opening a file with the OS needs a PATH, not bytes — [read] would pull the
  /// whole thing into memory to hand a viewer something it can open itself.
  String? pathOfHex(String shaHex) => _byHash[shaHex.toLowerCase()];

  // ── Serving PIECES (docs/torrents.md §8 step 2) ───────────────────────────
  //
  // A disk folder is the best possible piece server: the bytes are already a
  // file, so serving a range is a seek and a read — a 4 GB film is served one
  // piece at a time without ever holding 4 GB in memory (which [read] would).

  @override
  Uint8List? readRange(Uint8List fileHash, int offset, int length) {
    final path = _byHash[_hex(fileHash)];
    return path == null ? null : readFileRange(path, offset, length);
  }

  @override
  PieceMask? pieceMask(Uint8List fileHash, int pieceSize) {
    final path = _byHash[_hex(fileHash)];
    if (path == null) return null;
    try {
      // We hold the whole file (it is on disk and its hash is in our index), so
      // we hold every piece of it.
      return PieceMask.full(fs.file(path).lengthSync(), pieceSize);
    } catch (_) {
      return null;
    }
  }

  static String _hex(List<int> b) =>
      b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
}
