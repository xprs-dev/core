/*
 * XprsServedCollection: a collection whose files this station serves, on
 * every lane, by hash (docs/plan-collections.md §2a). A file inside a
 * collection is answered exactly as one in a disk folder or the media
 * store: nothing on the wire says where it lives.
 *
 * - Each file is held in XprsFileServer with a reader (HTTP ranges,
 *   cmd:file over Bluetooth through the spool), and the collection is an
 *   AsyncRangedFileSource on Reticulum (GET_HAVE, GET_RANGE).
 * - Reads go through one ZxRangeReader, opened on the first read and
 *   closed after [idleClose] without one: the timer is armed only while
 *   the reader is open (performance.md §8.31 shape 7).
 * - After a new version (an edit here, or a keeper's tail fetch) [refresh]
 *   holds the new files and drops the gone ones.
 * - Counters: the `perf: collections` line (CoreHost.perfSources).
 *
 * Every lookup is a map of this collection's files. A collection of
 * millions of files wants the archive's own sorted SHA-256 table instead
 * (zx_files sha256 = ?), with the zx performance work.
 */
import 'dart:async';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart'
    show AsyncRangedFileSource, PieceMask;
import 'package:zx/zx.dart' show ZxRangeReader;

import '../../platform/core_host.dart';
import '../log_service.dart';
import '../reticulum/rns_service.dart';
import '../xprs/xprs_files.dart';
import 'collection.dart';
import 'collection_book_io.dart';

class XprsServedCollection implements AsyncRangedFileSource {
  XprsServedCollection(this.path, {this.idleClose = const Duration(minutes: 10)});

  /// The collection's `.zx` file.
  final String path;

  /// How long the reader stays open with no read.
  final Duration idleClose;

  XprsCollectionBook? _book;
  Future<ZxRangeReader>? _reader;
  Timer? _idle;
  bool _stopped = false;

  /// sha256 hex -> the file's path in the collection and its size.
  final Map<String, ({String path, int size})> _bySha = {};

  static final Map<String, int> _perf = {'reads': 0, 'bytes': 0, 'opens': 0};
  static bool _perfOn = false;

  /// The book, for edits: each edit refreshes what is served.
  XprsCollectionBook get book => _book!;

  /// How many files are served.
  int get files => _bySha.length;

  Future<void> start() async {
    if (!_perfOn) {
      _perfOn = true;
      CoreHost.perfSources['collections'] = () {
        final c = Map<String, int>.of(_perf);
        _perf.updateAll((_, _) => 0);
        return c;
      };
    }
    final b = _book = await XprsCollectionBook.open(path);
    b.onVersion = (_) => unawaited(refresh());
    await refresh();
    RnsService.instance.addFileSource(this);
  }

  /// Serves the newest version: holds its files, drops the gone ones.
  Future<void> refresh() async {
    final b = _book;
    if (b == null || _stopped) return;
    final entries = await b.entries();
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
    final r = _reader;
    if (r != null) await (await r).reload();
    LogService.instance.add('collection ${_name()}: serving ${_bySha.length} files '
        '(version ${b.generation})');
  }

  String _name() => path.split('/').last;

  Future<Uint8List?> _read(String item, int offset, int length) async {
    if (_stopped) return null;
    final r = await (_reader ??= _open());
    _idle?.cancel();
    _idle = Timer(idleClose, _closeReader);
    final b = await r.read(item, offset, length);
    _perf['reads'] = _perf['reads']! + 1;
    _perf['bytes'] = _perf['bytes']! + (b?.length ?? 0);
    return b;
  }

  Future<ZxRangeReader> _open() {
    _perf['opens'] = _perf['opens']! + 1;
    return ZxRangeReader.open(path);
  }

  void _closeReader() {
    _idle = null;
    final r = _reader;
    _reader = null;
    if (r != null) unawaited(r.then((x) => x.close()));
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
    RnsService.instance.removeFileSource(this);
    for (final sha in _bySha.keys) {
      XprsFileServer.instance.drop(sha);
    }
    _bySha.clear();
    _idle?.cancel();
    _closeReader();
    await _book?.close();
    _book = null;
  }
}
