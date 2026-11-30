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
import 'dart:typed_data';

import 'package:zx/zx.dart' show ZxRangeReader;

import '../../platform/core_host.dart';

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
