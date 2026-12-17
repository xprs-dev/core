/*
 * A KV store written behind: writes are kept in memory and committed
 * together a short while after the first one, so a store written once per
 * heard packet costs one commit per burst instead of one per packet.
 *
 * A commit of a store is a new generation: its pages, its index and a seal,
 * on the caller's isolate. On a phone that was 100 to 200 ms per commit for
 * the file permissions and the outbox's "kept at" notes, each written for
 * every message (performance.md 8.44). Reads see the writes not yet
 * committed. What is lost to a kill is at most one window of writes, so
 * this is for bookkeeping a later copy can rebuild, never for custody
 * (MeshStore commits custody before returning).
 */
import 'dart:async';

import 'store_db.dart';

class KvWriteBehind {
  KvWriteBehind(this.kv, {this.window = const Duration(seconds: 2)});

  final ZxKvStore kv;

  /// How long after the first write of a burst the burst is committed.
  final Duration window;

  // Key -> value, or null for a deletion, not yet committed.
  final Map<String, String?> _pending = {};
  Timer? _timer;

  /// Commits made, and writes they carried (for a `perf:` line).
  int commits = 0, writes = 0;

  /// The value of [key], the uncommitted write first.
  String? getString(String key) =>
      _pending.containsKey(key) ? _pending[key] : kv.getString(key);

  /// Writes [value] at [key]; nothing when it is already the value.
  void putString(String key, String value) {
    if (getString(key) == value) return;
    _pending[key] = value;
    _arm();
  }

  void deleteString(String key) {
    if (!_pending.containsKey(key) && kv.getString(key) == null) return;
    _pending[key] = null;
    _arm();
  }

  /// The committed entries with the uncommitted writes over them, as
  /// (key, value) in no particular order.
  Iterable<(String, String)> entries() sync* {
    for (final e in kv.scan()) {
      final k = e.keyString;
      if (_pending.containsKey(k)) continue;
      yield (k, e.valueString);
    }
    for (final e in _pending.entries) {
      final v = e.value;
      if (v != null) yield (e.key, v);
    }
  }

  // A one-shot: armed by the first write of a burst, gone once committed.
  void _arm() {
    _timer ??= Timer(window, flush);
  }

  /// Commits what is pending now (on close, and when the window ends).
  void flush() {
    _timer?.cancel();
    _timer = null;
    if (_pending.isEmpty) return;
    final ops = Map.of(_pending);
    _pending.clear();
    try {
      kv.batch((b) {
        for (final e in ops.entries) {
          final v = e.value;
          v == null ? b.deleteString(e.key) : b.putString(e.key, v);
        }
      });
      commits++;
      writes += ops.length;
    } catch (_) {
      // A store that fails keeps nothing of this burst: bookkeeping only.
    }
  }
}
