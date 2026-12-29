/*
 * CollectionReaderPool: the range readers of every collection in this
 * process, a few open at a time (plan-collections-impl.md §3.3).
 *
 * A station may serve hundreds of collections. Each open ZxRangeReader is an
 * isolate holding an archive's Index, so they cannot all stay open:
 *
 * - at most [maxOpen] readers at once; opening one more closes the one
 *   used least recently (never one with a read in flight);
 * - a reader with no read for [idleClose] is closed. One one-shot timer
 *   covers the pool, armed only while something is open (performance.md
 *   §8.31 shape 7);
 * - after a new version of a collection, [reload] makes its reader (if
 *   open) see it; a closed one opens on the newest version anyway.
 *
 * Counters: the `perf: collections` line (CoreHost.perfSources).
 */
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:zx/zx.dart' show ZxRangeReader;

import '../../platform/core_host.dart';
import 'collection_book_io.dart';

class _Open {
  _Open(this.reader);
  final Future<ZxRangeReader> reader;
  int lastUse = DateTime.now().millisecondsSinceEpoch;
  int inFlight = 0;
}

class CollectionReaderPool {
  CollectionReaderPool._();
  static final CollectionReaderPool instance = CollectionReaderPool._();

  /// Readers open at once, in the whole process.
  int maxOpen = 8;

  /// A reader with no read for this long is closed.
  Duration idleClose = const Duration(minutes: 10);

  final Map<String, _Open> _open = {};
  Timer? _idle;
  final Map<String, int> _perf = {'reads': 0, 'bytes': 0, 'opens': 0, 'closes': 0};
  bool _perfOn = false;

  /// How many readers are open now.
  int get openCount => _open.length;

  /// [length] bytes of [item] in the collection at [path] from [offset].
  Future<Uint8List?> read(String path, String item, int offset, int length) async {
    if (!_perfOn) {
      _perfOn = true;
      CoreHost.perfSources['collections'] = () {
        final c = Map<String, int>.of(_perf)..['open'] = _open.length;
        _perf.updateAll((_, _) => 0);
        return c;
      };
    }
    var o = _open[path];
    if (o == null) {
      _makeRoom();
      _perf['opens'] = _perf['opens']! + 1;
      o = _open[path] = _Open(ZxRangeReader.open(path));
      _armIdle();
    }
    o.inFlight++;
    o.lastUse = DateTime.now().millisecondsSinceEpoch;
    try {
      final b = await (await o.reader).read(item, offset, length);
      _perf['reads'] = _perf['reads']! + 1;
      _perf['bytes'] = _perf['bytes']! + (b?.length ?? 0);
      return b;
    } catch (_) {
      // A reader that failed (the file moved, a damaged tail) is dropped;
      // the next read opens it again.
      _close(path);
      rethrow;
    } finally {
      o.inFlight--;
    }
  }

  /// The collection at [path] has a new version: an open reader sees it.
  Future<void> reload(String path) async {
    final o = _open[path];
    if (o == null) return;
    try {
      await (await o.reader).reload();
    } catch (_) {
      _close(path);
    }
  }

  /// Closes the reader of [path], if open (the collection is no longer
  /// served).
  void forget(String path) => _close(path);

  void _makeRoom() {
    while (_open.length >= maxOpen) {
      String? lru;
      var at = 1 << 62;
      _open.forEach((p, o) {
        if (o.inFlight == 0 && o.lastUse < at) {
          at = o.lastUse;
          lru = p;
        }
      });
      if (lru == null) return; // every one is reading: one more for now
      _close(lru!);
    }
  }

  void _close(String path) {
    final o = _open.remove(path);
    if (o == null) return;
    _perf['closes'] = _perf['closes']! + 1;
    unawaited(o.reader.then((r) => r.close(), onError: (_) {}));
    if (_open.isEmpty) {
      _idle?.cancel();
      _idle = null;
    }
  }

  void _armIdle() {
    if (_idle != null || _open.isEmpty) return;
    _idle = Timer(idleClose, _sweep);
  }

  void _sweep() {
    _idle = null;
    final cut = DateTime.now().millisecondsSinceEpoch - idleClose.inMilliseconds;
    for (final p in _open.keys.toList()) {
      final o = _open[p]!;
      if (o.inFlight == 0 && o.lastUse <= cut) _close(p);
    }
    _armIdle();
  }

  /// Closes every reader (a test, a host stopping).
  Future<void> closeAll() async {
    for (final p in _open.keys.toList()) {
      _close(p);
    }
  }
}

/*
 * CollectionBookPool: the open catalogs (XprsCollectionBook, each with its
 * database worker isolate) of the collections this process asks about
 * (performance.md §8.5: a long-lived worker, never an isolate per
 * request). A browse, a search, a holder's answer about a file all reuse
 * the open book:
 *
 * - at most [maxOpen] books at once; one more closes the one used least
 *   recently (never one in use);
 * - a book unused for [idleClose] is closed, by one one-shot timer armed
 *   only while a book is open (§8.31 shape 7);
 * - a new version of a collection (XprsCollectionBook.versions, also from
 *   another book in this process) makes its open book read it again.
 *
 * Counters join the `perf: collections` line as books=, bookOpens=,
 * bookCloses=, bookUses=.
 */
class _Book {
  _Book(this.book);
  final Future<XprsCollectionBook> book;
  int lastUse = DateTime.now().millisecondsSinceEpoch;
  int inUse = 0;
}

class CollectionBookPool {
  CollectionBookPool._();
  static final CollectionBookPool instance = CollectionBookPool._();

  /// Books open at once, in the whole process.
  int maxOpen = 4;

  /// A book with no use for this long is closed.
  Duration idleClose = const Duration(minutes: 10);

  final Map<String, _Book> _open = {};
  Timer? _idle;
  StreamSubscription<({String path, int generation})>? _versions;
  final Map<String, int> _perf = {'bookOpens': 0, 'bookCloses': 0, 'bookUses': 0};

  /// How many books are open now.
  int get openCount => _open.length;

  /// Runs [fn] on the open book of the collection at [path] (opened if
  /// needed).
  Future<T> use<T>(String path, Future<T> Function(XprsCollectionBook b) fn) async {
    final abs = File(path).absolute.path;
    _hook();
    var o = _open[abs];
    if (o == null) {
      _makeRoom();
      _perf['bookOpens'] = _perf['bookOpens']! + 1;
      o = _open[abs] = _Book(XprsCollectionBook.open(abs));
      _armIdle();
    }
    o.inUse++;
    o.lastUse = DateTime.now().millisecondsSinceEpoch;
    _perf['bookUses'] = _perf['bookUses']! + 1;
    try {
      final XprsCollectionBook b;
      try {
        b = await o.book;
      } catch (_) {
        // A book that failed to open is dropped, whatever the reason was; the
        // next use opens it again. Kept, a list looked at a moment before it
        // arrived was "not there" for as long as the app ran (2026-12-29: zx
        // has an exception of its own for a missing file).
        if (identical(_open[abs], o)) _close(abs);
        rethrow;
      }
      return await fn(b);
    } catch (e) {
      if (e is FileSystemException || e is FormatException) _close(abs);
      rethrow;
    } finally {
      o.inUse--;
    }
  }

  /// Closes the book of [path], if open (the collection is gone).
  void forget(String path) => _close(File(path).absolute.path);

  void _hook() {
    if (_versions != null) return;
    CoreHost.perfSources['collectionBooks'] = () {
      final c = Map<String, int>.of(_perf)..['books'] = _open.length;
      _perf.updateAll((_, _) => 0);
      return c;
    };
    _versions = XprsCollectionBook.versions.listen((v) {
      final o = _open[v.path];
      if (o == null) return;
      unawaited(o.book.then((b) async {
        // The book that wrote it already reads it; another one looks again.
        if (b.generation != v.generation) await b.reload(tell: false);
      }, onError: (_) => _close(v.path)));
    });
  }

  void _makeRoom() {
    while (_open.length >= maxOpen) {
      String? lru;
      var at = 1 << 62;
      _open.forEach((p, o) {
        if (o.inUse == 0 && o.lastUse < at) {
          at = o.lastUse;
          lru = p;
        }
      });
      if (lru == null) return; // every one is in use: one more for now
      _close(lru!);
    }
  }

  void _close(String path) {
    final o = _open.remove(path);
    if (o == null) return;
    _perf['bookCloses'] = _perf['bookCloses']! + 1;
    unawaited(o.book.then((b) => b.close(), onError: (_) {}));
    if (_open.isEmpty) {
      _idle?.cancel();
      _idle = null;
    }
  }

  void _armIdle() {
    if (_idle != null || _open.isEmpty) return;
    _idle = Timer(idleClose, _sweep);
  }

  void _sweep() {
    _idle = null;
    final cut = DateTime.now().millisecondsSinceEpoch - idleClose.inMilliseconds;
    for (final p in _open.keys.toList()) {
      final o = _open[p]!;
      if (o.inUse == 0 && o.lastUse <= cut) _close(p);
    }
    _armIdle();
  }

  /// Closes every book (a test, a host stopping).
  Future<void> closeAll() async {
    final all = [for (final o in _open.values) o.book];
    _open.clear();
    _idle?.cancel();
    _idle = null;
    for (final b in all) {
      try {
        await (await b).close();
      } catch (_) {}
    }
  }
}
