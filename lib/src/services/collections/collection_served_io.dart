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
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart' show AsyncRangedFileSource, PieceMask;

import '../log_service.dart';
import '../reticulum/rns_service.dart';
import '../xprs/xprs_files.dart';
import '../xprs/xprs_folder.dart' show xprsFileRefOf;
import '../xprs/xprs_history_server.dart';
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

  /// The collection's id (`<b64u>.zx`, the hash of version 1), once known.
  String? id;

  /// The collections served here, by id: who answers `cmd:history file:`.
  static final Map<String, XprsServedCollection> _byId = {};

  /// sha256 hex -> the file's path in the collection and its size.
  final Map<String, ({String path, int size})> _bySha = {};

  /// How many files are served.
  int get files => _bySha.length;

  /// The host's start of every collection it serves ([startAll]): a
  /// question about an id not known yet waits for it, so a station that
  /// is still opening its collections does not answer "not here".
  static Future<void> _startingAll = Future<void>.value();

  /// Starts serving each collection in [paths], one after another (one
  /// archive open at a time, for hundreds of them); a collection that
  /// does not open is logged and skipped. Questions asked meanwhile are
  /// answered once it is done.
  static Future<List<XprsServedCollection>> startAll(List<String> paths) {
    XprsHistoryServer.instance.collectionHistory ??= historyAnswer;
    final run = () async {
      final out = <XprsServedCollection>[];
      for (final p in paths) {
        final c = XprsServedCollection(p);
        try {
          await c.start();
          out.add(c);
        } catch (e) {
          LogService.instance.add('collection $p: not served: $e');
        }
      }
      return out;
    }();
    final before = _startingAll;
    _startingAll = Future.wait([before, run.then((_) {})]).then((_) {}, onError: (_) {});
    return run;
  }

  Future<void> start() async {
    XprsHistoryServer.instance.collectionHistory ??= historyAnswer;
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
      id ??= await b.id();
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
    final myId = id;
    if (myId != null) {
      _byId[myId] = this;
      // The collection itself, under its id: range reads answer from the
      // newest version of the file (a follower reads its catalog, a keeper
      // fetches the tail). Past version 1 the bytes are checked by the Seal
      // chain, not by the id's hash (plan-collections-impl.md §8.3).
      // The size as of this version: a holder that is read past it looks
      // again (refresh) when asked about the collection.
      final size = await File(path).length();
      XprsFileServer.instance.hold(XprsHeldFile(
          path: path,
          shaHex: _idHex(myId),
          size: size,
          name: path.split('/').last,
          ext: 'zx'));
    }
    await CollectionReaderPool.instance.reload(path);
    LogService.instance.add('collection ${path.split('/').last}: serving '
        '${_bySha.length} files (version $generation)');
  }

  /// The lines of a `cmd:history file:<id> only:<folder> since:` answer:
  /// one per file added or changed under the folder after that time, its
  /// newest content, oldest first. Null when the collection is not served
  /// here. Removals are read from the collection's catalog.
  static Future<List<String>?> historyAnswer(
      String fileRef, String only, int? sinceMs) async {
    var c = _byId[fileRef];
    if (c == null) {
      await _startingAll;
      c = _byId[fileRef];
    }
    if (c == null || c._stopped) return null;
    final b = await XprsCollectionBook.open(c.path);
    try {
      // Another process wrote a version (the CLI, a keeper): the question is
      // the event that says so; serve it before answering.
      if (b.generation != c.generation) await c.refresh();
      // `since:` has whole seconds: the second it names is seen whole
      // (a version written at 12:00:00.7 is not new to "since 12:00:00").
      final since = sinceMs == null
          ? 0
          : await b.generationAt(
              DateTime.fromMillisecondsSinceEpoch(sinceMs + 999, isUtc: true));
      final changes = await b.changesSince(since, prefix: only);
      final last = <String, CollectionChange>{};
      for (final ch in changes) {
        if (ch.kind == CollectionChangeKind.deleted) {
          last.remove(ch.path);
        } else {
          last[ch.path] = ch;
        }
      }
      // Each line carries the time of the version that wrote it (`ts:`):
      // the record is the file as of then, and a follower paging on asks
      // `since:` the newest it got.
      return [
        for (final ch in last.values)
          if (ch.shaHex != null)
            'ts:${_tsOf(ch.time)} file:${xprsFileRefOf(ch.shaHex!, _ext(ch.path))} '
                'size:${ch.size ?? 0} name:${_name(ch.path)} m:${ch.path}',
      ];
    } finally {
      await b.close();
    }
  }

  static String _tsOf(DateTime t) {
    final u = t.toUtc();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${u.year}-${two(u.month)}-${two(u.day)}_${two(u.hour)}:${two(u.minute)}:${two(u.second)}';
  }

  static String _ext(String path) {
    final n = path.split('/').last;
    final d = n.lastIndexOf('.');
    return d <= 0 ? '' : n.substring(d + 1).toLowerCase();
  }

  /// `name:` is 1 to 64 characters with no space (XPRS.md 7.7.1).
  static String _name(String path) {
    var n = path.split('/').last.replaceAll(RegExp(r'\s+'), '_');
    if (n.length > 64) n = n.substring(n.length - 64);
    return n.isEmpty ? 'file' : n;
  }

  Future<Uint8List?> _read(String item, int offset, int length) async {
    if (_stopped) return null;
    return CollectionReaderPool.instance.read(path, item, offset, length);
  }

  static String _idHex(String ref) {
    final b64 = ref.split('.').first;
    final pad = '=' * ((4 - b64.length % 4) % 4);
    return _hex(Uint8List.fromList(base64Url.decode('$b64$pad')));
  }

  /// Raw bytes of the collection file (its id's reads).
  Future<Uint8List?> _rawRange(int offset, int length) async {
    final raf = await File(path).open();
    try {
      final size = await raf.length();
      if (offset >= size) return Uint8List(0);
      await raf.setPosition(offset);
      return await raf.read(offset + length > size ? size - offset : length);
    } finally {
      await raf.close();
    }
  }

  static String _hex(Uint8List h) =>
      h.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  @override
  Uint8List? read(Uint8List fileHash) => null; // pieces only

  @override
  Future<Uint8List?> readRangeAsync(
      Uint8List fileHash, int offset, int length) async {
    final myId = id;
    if (myId != null && _hex(fileHash) == _idHex(myId)) return _rawRange(offset, length);
    final at = _bySha[_hex(fileHash)];
    if (at == null) return null;
    return _read(at.path, offset, length);
  }

  @override
  Future<PieceMask?> pieceMaskAsync(Uint8List fileHash, int pieceSize) async {
    final myId = id;
    if (myId != null && _hex(fileHash) == _idHex(myId)) {
      return PieceMask.full(await File(path).length(), pieceSize);
    }
    final at = _bySha[_hex(fileHash)];
    if (at == null) return null;
    return PieceMask.full(at.size, pieceSize);
  }

  Future<void> stop() async {
    _stopped = true;
    final myId = id;
    if (myId != null) {
      _byId.remove(myId);
      XprsFileServer.instance.drop(_idHex(myId));
    }
    await _onVersion?.cancel();
    RnsService.instance.removeFileSource(this);
    for (final sha in _bySha.keys) {
      XprsFileServer.instance.drop(sha);
    }
    _bySha.clear();
    CollectionReaderPool.instance.forget(path);
  }
}
