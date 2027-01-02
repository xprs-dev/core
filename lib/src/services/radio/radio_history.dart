/*
 * radio_history -- what the radios here heard and sent, kept on this device.
 *
 * The lines of the traffic page (RadioService._note), for [days] days, in a store of
 * the profile: encrypted with it, since the words of private messages are among them.
 * They are shown on the page of the radio and nowhere else (owner, 2 January 2027):
 * nothing here is a packet, and nothing reads it but that page.
 *
 * Written and read on a thread of its own (StoreWorker). Lines are gathered for
 * [gather] and written together; a page that is asked for has them written first.
 */
import 'dart:async';
import 'dart:convert';

import '../../storage/store_db.dart';
import '../../storage/store_worker.dart';
import '../log_service.dart';

class RadioHistory {
  static const int days = 30, pageSize = 25, pageMost = 150;

  /// Pictures are kept by number and not by age ([beyond]): this is their `kind`.
  static const String pictures = 'Weather pictures';

  /// More than this is a radio that hears noise: the oldest go.
  static const int most = 100000;
  static const Duration gather = Duration(seconds: 20);

  StoreWorker? _worker;
  Timer? _timer;
  final List<List<Object?>> _waiting = [];

  bool get keeps => _worker?.alive ?? false;

  /// The number of the newest line kept, 0 when there is none or no store.
  Future<int> open(String path) async {
    try {
      _worker = await startStoreWorker(path, storeSecretFor(path), _Lines.open, name: 'radio-history');
    } catch (e) {
      LogService.instance.add('radio: history not kept: $e');
    }
    return (await _worker?.call('last', null)) as int? ?? 0;
  }

  /// Keep [line] of [radio], under its number `n`.
  void add(String radio, Map<String, Object> line) {
    if (!keeps) return;
    _waiting.add([line['n'], radio, line['kind'], line['dir'], line['at'], jsonEncode(line)]);
    _timer ??= Timer(gather, _write);
  }

  void _write() {
    _timer?.cancel();
    _timer = null;
    if (_waiting.isEmpty) return;
    _worker?.post('put', List.of(_waiting));
    _waiting.clear();
  }

  /// The newest lines of [radio] before number [before] (0: the newest of all), of one
  /// protocol and one direction or of all ('').
  Future<({List<Map<String, Object?>> lines, bool more})> page(String radio,
      {String kind = '', String dir = '', int before = 0, int most = pageSize}) async {
    _write();
    final got = (await _worker?.call('page', [radio, kind, dir, before, most + 1])) as List? ?? const [];
    return (
      lines: [for (final l in got.take(most)) (jsonDecode('$l') as Map).cast<String, Object?>()],
      more: got.length > most,
    );
  }

  /// The lines of [kind] of [radio] beyond the newest [keep] are deleted, and given
  /// back: what belongs to them is somewhere else.
  Future<List<Map<String, Object?>>> beyond(String radio, String kind, int keep) async {
    _write();
    final got = (await _worker?.call('beyond', [radio, kind, keep])) as List? ?? const [];
    return [for (final l in got) (jsonDecode('$l') as Map).cast<String, Object?>()];
  }

  /// One line, by its number; null when it is not there any more.
  Future<Map<String, Object?>?> line(int n) async {
    _write();
    final got = await _worker?.call('line', n);
    return got == null ? null : (jsonDecode('$got') as Map).cast<String, Object?>();
  }

  void drop(int n) {
    _waiting.removeWhere((l) => l[0] == n);
    _worker?.post('drop', n);
  }

  /// Everything of [radio] is deleted.
  void clear(String radio) {
    _waiting.removeWhere((l) => l[1] == radio);
    _worker?.post('clear', radio);
  }

  void close() {
    _write();
    _worker?.close();
    _worker = null;
  }
}

/// The store, in the worker.
class _Lines implements StoreWorkerTarget {
  _Lines(this.db) {
    db.execute('CREATE TABLE IF NOT EXISTS line (n INTEGER PRIMARY KEY, radio TEXT NOT NULL, '
        "kind TEXT NOT NULL, dir TEXT NOT NULL, at INTEGER NOT NULL, body TEXT NOT NULL)");
    for (final (name, on) in const [
      ('line_radio', 'radio, n'),
      ('line_kind', 'radio, kind, n'),
      ('line_dir', 'radio, dir, n'),
      ('line_both', 'radio, kind, dir, n'),
      ('line_at', 'at'),
    ]) {
      db.execute('CREATE INDEX IF NOT EXISTS $name ON line ($on)');
    }
    _prune();
  }
  final ZxSqlDb db;
  int _pruned = 0;

  static StoreWorkerTarget? open(String path, String? secret) =>
      _Lines(openStoreDbWithSecret(path, secret, pageSize: 4096));

  int get _last => (db.select('SELECT n FROM line ORDER BY n DESC LIMIT 1').firstOrNull?['n'] as int?) ?? 0;

  void _prune() {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if ((now - _pruned).abs() < 86400) return;
    _pruned = now;
    db
      ..execute('DELETE FROM line WHERE at < ? AND kind <> ?', [now - RadioHistory.days * 86400, RadioHistory.pictures])
      ..execute('DELETE FROM line WHERE n <= ? AND kind <> ?', [_last - RadioHistory.most, RadioHistory.pictures]);
  }

  @override
  Object? handle(String op, Object? arg) {
    switch (op) {
      case 'last':
        return _last;
      case 'put':
        db.transaction(() {
          for (final l in arg as List) {
            db.execute('INSERT OR REPLACE INTO line (n, radio, kind, dir, at, body) VALUES (?, ?, ?, ?, ?, ?)',
                (l as List).cast<Object?>());
          }
        });
        _prune();
      case 'page':
        final [radio, kind, dir, before, limit] = arg as List;
        return [
          for (final r in db.select(
              'SELECT body FROM line WHERE radio = ?'
              "${kind == '' ? '' : ' AND kind = ?'}${dir == '' ? '' : ' AND dir = ?'} AND n < ? "
              'ORDER BY n DESC LIMIT ?',
              [radio, if (kind != '') kind, if (dir != '') dir, before == 0 ? 1 << 53 : before, limit]))
            r['body'],
        ];
      case 'line':
        return db.select('SELECT body FROM line WHERE n = ? LIMIT 1', [arg]).firstOrNull?['body'];
      case 'drop':
        db.execute('DELETE FROM line WHERE n = ?', [arg]);
      case 'beyond':
        final [radio, kind, keep] = arg as List;
        // The oldest one that stays; everything before it goes.
        final stays = keep == 0
            ? const <Object?>[]
            : [
                for (final l in db.select('SELECT n FROM line WHERE radio = ? AND kind = ? AND n < ? ORDER BY n DESC LIMIT ?',
                    [radio, kind, 1 << 53, keep]))
                  l['n'],
              ];
        final old = db.select('SELECT n, body FROM line WHERE radio = ? AND kind = ? AND n < ? ORDER BY n DESC LIMIT 100',
            [radio, kind, keep == 0 ? 1 << 53 : stays.length < (keep as int) ? 0 : stays.last]).toList();
        db.transaction(() {
          for (final l in old) {
            db.execute('DELETE FROM line WHERE n = ?', [l['n']]);
          }
        });
        return [for (final l in old) l['body']];
      case 'clear':
        db.execute('DELETE FROM line WHERE radio = ?', [arg]);
    }
    return null;
  }

  @override
  void close() => db.dispose();
}
