/*
 * XprsServedCollection: a collection whose files this station serves, on
 * every lane, by hash (docs/plan-collections.md §2a). A file inside a
 * collection is answered exactly as one in a disk folder or the media
 * store: nothing on the wire says where it lives.
 *
 * - Each file is held in XprsFileServer with a reader (HTTP ranges,
 *   cmd:file over Bluetooth through the spool), and the collection is an
 *   AsyncRangedFileSource on Reticulum (GET_HAVE, GET_RANGE).
 * - Nothing stays open per collection: reads go through the process's
 *   CollectionReaderPool (a few readers open, least recently used closed
 *   first), and the archive is opened only to look again after a new
 *   version (XprsCollectionBook.versions), then closed. A station can
 *   serve hundreds of collections.
 *
 * Every lookup is a map of this collection's files. A collection of
 * millions of files wants the archive's own sorted SHA-256 table instead
 * (zx_files sha256 = ?), with the zx performance work.
 */
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart' show AsyncRangedFileSource, PieceMask;

import '../log_service.dart';
import '../reticulum/rns_service.dart';
import '../xprs/xprs_files.dart';
import 'collection.dart';
import 'collection_book_io.dart';
import 'collection_pool_io.dart';

class XprsServedCollection implements AsyncRangedFileSource {
  XprsServedCollection(String path) : path = File(path).absolute.path;

  /// The collection's `.zx` file.
  final String path;

  StreamSubscription<({String path, int generation})>? _onVersion;
  bool _stopped = false;
  Future<void>? _refreshing;

  /// The version served.
  int generation = 0;

  /// sha256 hex -> the file's path in the collection and its size.
  final Map<String, ({String path, int size})> _bySha = {};

  /// How many files are served.
  int get files => _bySha.length;

  Future<void> start() async {
    _onVersion = XprsCollectionBook.versions
        .where((v) => v.path == path)
        .listen((_) => unawaited(refresh()));
    await refresh();
    RnsService.instance.addFileSource(this);
  }

  /// Serves the newest version: holds its files, drops the gone ones. The
  /// archive is opened for this and closed again.
  Future<void> refresh() => _refreshing ??= _refresh().whenComplete(() => _refreshing = null);

  Future<void> _refresh() async {
    if (_stopped) return;
    final b = await XprsCollectionBook.open(path);
    final List<CollectionEntry> entries;
    try {
      entries = await b.entries();
      generation = b.generation;
    } finally {
      await b.close();
    }
    final now = <String, CollectionEntry>{for (final e in entries) e.shaHex: e};
    for (final gone in _bySha.keys.where((k) => !now.containsKey(k)).toList()) {
      _bySha.remove(gone);
      XprsFileServer.instance.drop(gone);
    }
    for (final e in now.values) {
      _bySha[e.shaHex] = (path: e.path, size: e.size);
      final at = e.path;
      XprsFileServer.instance.hold(XprsHeldFile(
          reader: (o, n) => _read(at, o, n),
          shaHex: e.shaHex,
          size: e.size,
          name: at.split('/').last,
          ext: e.ext));
    }
    await CollectionReaderPool.instance.reload(path);
    LogService.instance.add('collection ${path.split('/').last}: serving '
        '${_bySha.length} files (version $generation)');
  }

  Future<Uint8List?> _read(String item, int offset, int length) async {
    if (_stopped) return null;
    return CollectionReaderPool.instance.read(path, item, offset, length);
  }

  static String _hex(Uint8List h) =>
      h.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  @override
  Uint8List? read(Uint8List fileHash) => null; // pieces only

  @override
  Future<Uint8List?> readRangeAsync(
      Uint8List fileHash, int offset, int length) async {
    final at = _bySha[_hex(fileHash)];
    if (at == null) return null;
    return _read(at.path, offset, length);
  }

  @override
  Future<PieceMask?> pieceMaskAsync(Uint8List fileHash, int pieceSize) async {
    final at = _bySha[_hex(fileHash)];
    if (at == null) return null;
    return PieceMask.full(at.size, pieceSize);
  }

  Future<void> stop() async {
    _stopped = true;
    await _onVersion?.cancel();
    RnsService.instance.removeFileSource(this);
    for (final sha in _bySha.keys) {
      XprsFileServer.instance.drop(sha);
    }
    _bySha.clear();
    CollectionReaderPool.instance.forget(path);
  }
}
