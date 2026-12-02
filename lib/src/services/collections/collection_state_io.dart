/*
 * The collections' own small state on this device: what was made here,
 * the jobs in hand, submissions waiting, moderators, follows. One zx store
 * per profile folder (`collections.zx`, architecture.md "Storage: zx
 * stores"): encrypted with the profile like every store, one handle per
 * process (the main isolate is its only writer), a value per key.
 *
 * The large part, the files listed by reference, is the job worker's own
 * store (collection_job_io.dart); nothing here grows with a folder's size.
 */
import 'dart:convert';
import 'dart:io';


import '../../storage/store_db.dart';
import '../log_service.dart';

class CollectionState {
  CollectionState._(this.dir);

  static final Map<String, CollectionState> _open = {};

  /// The state of the collections in [dir] (one handle per folder).
  static CollectionState at(String dir) => _open[dir] ??= CollectionState._(dir);

  final String dir;
  ZxSqlDb? _db;

  ZxSqlDb get _store {
    final open = _db;
    if (open != null) return open;
    final db = openStoreDb('$dir/collections.zx', pageSize: 4096);
    db.execute('CREATE TABLE IF NOT EXISTS state (k TEXT PRIMARY KEY, v TEXT)');
    return _db = db;
  }

  /// The value under [k] (JSON), or null.
  Object? get(String k) {
    final r = _store.select('SELECT v FROM state WHERE k = ? LIMIT 1', [k]);
    if (r.isEmpty) return null;
    try {
      return jsonDecode(r.first['v'] as String);
    } catch (_) {
      return null;
    }
  }

  void put(String k, Object? v) =>
      _store.execute('INSERT OR REPLACE INTO state (k, v) VALUES (?, ?)', [k, jsonEncode(v)]);

  /// Opens the store, its folder made first.
  Future<void> open() async {
    await Directory(dir).create(recursive: true);
    _store;
  }

  /// [k], or what the JSON file at [legacy] held (the state before this
  /// store), moved in once and the file removed.
  Future<Object?> getOrImport(String k, String legacy) async {
    final have = get(k);
    if (have != null) return have;
    final f = File(legacy);
    if (!await f.exists()) return null;
    try {
      final v = jsonDecode(await f.readAsString());
      put(k, v);
      await f.delete();
      return v;
    } catch (e) {
      LogService.instance.add('collections: $legacy not imported: $e');
      return null;
    }
  }

  /// Closes every handle (a test's tear-down, a profile switch).
  static void closeAll() {
    for (final s in _open.values) {
      try {
        s._db?.dispose();
      } catch (_) {}
    }
    _open.clear();
  }
}
