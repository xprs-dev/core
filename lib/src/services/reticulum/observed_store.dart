/*
 * ObservedStore — a small, persistent on-disk cache of the Reticulum nodes this
 * device has observed (heard announce). Backs RnsService's in-memory registry so
 * "first seen by you" survives restarts, and so the amount of devices / how many
 * are xprs-related can be answered with a fast indexed query instead of only
 * the live (capped, swept) working set.
 *
 * Generic RNS infrastructure — carries no app-specific knowledge. The DB path is
 * chosen by the wiring layer (rns_autostart points it at the reticulum wapp's
 * per-profile data folder).
 */


import 'dart:async';

import '../../storage/store_db.dart';
import '../../storage/store_worker.dart';

import '../log_service.dart';
import '../../platform/fs.dart';

class ObservedStore {
  ObservedStore(this.path);
  final String path;
  ZxSqlDb? _db;

  bool get isOpen => _db != null;

  /// The store's own thread (store_worker.dart), when it runs: the batch
  /// write and the counts go there. Measured on the C61 (2026-11-23, the
  /// stall watch): 1.8 to 2.1 s of the main isolate every twenty seconds,
  /// the observed-node flush of a phone hearing the whole Reticulum network.
  StoreWorker? _worker;

  /// Start the thread. Until it answers, and where there is none (the web),
  /// the work is done here as before.
  Future<void> startWorker() async {
    if (_worker != null || _db == null) return;
    final w = await startStoreWorker(path, storeSecretFor(path), openForWorker,
        name: 'observed-store');
    if (_db == null) {
      w?.close();
      return;
    }
    _worker = w;
  }

  /// The worker's side: the same file, the same methods.
  static StoreWorkerTarget? openForWorker(String path, String? secret) {
    final st = ObservedStore(path);
    return st._open(secret: secret, worker: true) ? _ObservedTarget(st) : null;
  }

  /// Open (and create/migrate) the database. Returns true on success.
  bool open() => _open();

  bool _open({String? secret, bool worker = false}) {
    if (_db != null) return true;
    try {
      // The store opener creates the file but not parent dirs.
      final parent = fs.file(path).parent;
      if (!parent.existsSync()) parent.createSync(recursive: true);
      final db =
          worker ? openStoreDbWithSecret(path, secret) : openStoreDb(path);
      db.execute('''
        CREATE TABLE IF NOT EXISTS nodes(
          id         TEXT PRIMARY KEY,
          pubkey     TEXT,
          callsign   TEXT,
          services   TEXT,
          xprs       INTEGER NOT NULL DEFAULT 0,
          hops       INTEGER NOT NULL DEFAULT 0,
          via        TEXT,
          uptime     INTEGER NOT NULL DEFAULT 0,
          svc_xprs   INTEGER NOT NULL DEFAULT 0,
          first_seen INTEGER NOT NULL,
          last_seen  INTEGER NOT NULL
        );
      ''');
      // `svc_xprs` keeps the OLD question, "does this node announce one of
      // our service aspects", because the DHT warm start (topXprsPeers)
      // wants every node running our software, named or not. `xprs` answers
      // the person-facing question: is this a device we can NAME (it has a
      // callsign). One column asked both once, and the count a person saw
      // was the warm start's answer: 715 on a network of six.
      db.execute('CREATE INDEX IF NOT EXISTS idx_nodes_geo ON nodes(xprs);');
      db.execute('CREATE INDEX IF NOT EXISTS idx_nodes_last ON nodes(last_seen);');
      _db = db;
      return true;
    } catch (e) {
      LogService.instance.add('ObservedStore: open failed: $e');
      return false;
    }
  }

  /// The persisted first_seen for every known node id (so a node that drops out
  /// of the live registry and reappears keeps its true first-seen time).
  Map<String, int> loadFirstSeen() {
    final db = _db;
    if (db == null) return {};
    final out = <String, int>{};
    try {
      for (final r in db.select('SELECT id, first_seen FROM nodes')) {
        out[r['id'] as String] = r['first_seen'] as int;
      }
    } catch (e) {
      LogService.instance.add('ObservedStore: loadFirstSeen failed: $e');
    }
    return out;
  }

  /// Upsert a batch of node rows in one transaction. [rows] entries carry:
  /// id, pubkey, callsign, services (csv), xprs (0/1), hops, via,
  /// firstSeen, lastSeen. first_seen is preserved across updates.
  void upsertMany(Iterable<Map<String, Object?>> rows) {
    final w = _worker;
    if (w != null && w.alive) {
      w.post('upsert', rows.toList());
      return;
    }
    _upsertHere(rows);
  }

  void _upsertHere(Iterable<Map<String, Object?>> rows) {
    final db = _db;
    if (db == null) return;
    ZxSqlDbStatement? stmt;
    try {
      db.execute('BEGIN');
      stmt = db.prepare('''
        INSERT INTO nodes(id,pubkey,callsign,services,xprs,svc_xprs,hops,via,uptime,first_seen,last_seen)
        VALUES(?,?,?,?,?,?,?,?,?,?,?)
        ON CONFLICT(id) DO UPDATE SET
          pubkey=excluded.pubkey,
          callsign=COALESCE(NULLIF(excluded.callsign,''), nodes.callsign),
          services=excluded.services,
          -- ASSIGNED, not MAX(): a verdict that can only ever go up is not a
          -- verdict. A node that stops being nameable must stop being counted,
          -- and `MAX` is why the old count could never fall.
          xprs=excluded.xprs,
          svc_xprs=MAX(nodes.svc_xprs, excluded.svc_xprs),
          hops=excluded.hops,
          via=excluded.via,
          uptime=CASE WHEN excluded.uptime>0 THEN excluded.uptime ELSE nodes.uptime END,
          last_seen=excluded.last_seen
      ''');
      for (final r in rows) {
        stmt.execute([
          r['id'],
          r['pubkey'] ?? '',
          r['callsign'] ?? '',
          r['services'] ?? '',
          r['xprs'] ?? 0,
          r['svcXprs'] ?? r['xprs'] ?? 0,
          r['hops'] ?? 0,
          r['via'] ?? '',
          r['uptime'] ?? 0,
          r['firstSeen'] ?? 0,
          r['lastSeen'] ?? 0,
        ]);
      }
      db.execute('COMMIT');
    } catch (e) {
      try {
        db.execute('ROLLBACK');
      } catch (_) {}
      LogService.instance.add('ObservedStore: upsert failed: $e');
    } finally {
      stmt?.dispose();
    }
  }

  /// The best-known XPRS peers to warm-start discovery from: those running
  /// XPRS software with a usable public key, ranked by advertised uptime
  /// (stable nodes — likely archivers — first) then recency. Each row carries
  /// {id, pubkey, services, uptime, lastSeen}. Used on boot to seed the DHT
  /// routing table + relay directory and path-request/ping the steadiest peers
  /// first, instead of waiting minutes for live announces to converge.
  List<Map<String, Object?>> topXprsPeers({int limit = 64}) {
    final db = _db;
    if (db == null) return const [];
    try {
      final rows = db.select('''
        SELECT id, pubkey, services, uptime, last_seen
        FROM nodes
        -- `svc_xprs`, not `xprs`: the warm start wants every peer running our
        -- software, whether or not we can put a name to it. Naming is the
        -- person-facing question and belongs to the other column.
        WHERE svc_xprs=1 AND pubkey IS NOT NULL AND pubkey<>''
        ORDER BY uptime DESC, last_seen DESC
        LIMIT ?
      ''', [limit]);
      return [
        for (final r in rows)
          {
            'id': r['id'],
            'pubkey': r['pubkey'],
            'services': r['services'],
            'uptime': r['uptime'],
            'lastSeen': r['last_seen'],
          }
      ];
    } catch (e) {
      LogService.instance.add('ObservedStore: topXprsPeers failed: $e');
      return const [];
    }
  }

  /// The public key (hex) of node [id], or null. One keyed row.
  String? pubkeyOf(String id) {
    final db = _db;
    if (db == null || id.isEmpty) return null;
    try {
      final rows =
          db.select('SELECT pubkey FROM nodes WHERE id=? LIMIT 1', [id]);
      if (rows.isEmpty) return null;
      final p = rows.first['pubkey'] as String?;
      return p == null || p.isEmpty ? null : p;
    } catch (_) {
      return null;
    }
  }

  /// The nodes that can be NAMED (they announced a callsign), the ones
  /// heard last first, at most [limit]: who to ask at start, before any
  /// announce has arrived.
  List<Map<String, Object?>> namedPeers({int limit = 256}) {
    final db = _db;
    if (db == null) return const [];
    try {
      return [
        for (final r in db.select(
            "SELECT id, pubkey, callsign FROM nodes WHERE xprs=1 "
            "AND pubkey IS NOT NULL AND pubkey<>'' AND callsign IS NOT NULL "
            "AND callsign<>'' ORDER BY last_seen DESC LIMIT ?",
            [limit]))
          {'id': r['id'], 'pubkey': r['pubkey'], 'callsign': r['callsign']}
      ];
    } catch (e) {
      LogService.instance.add('ObservedStore: namedPeers failed: $e');
      return const [];
    }
  }

  /// The most recently-heard nodes (last_seen ≥ [sinceMs]), newest first, capped
  /// at [limit]. Used on boot to hydrate RnsService's live registry so the wapp's
  /// graph shows the last-known network immediately instead of starting blank;
  /// live announces then refresh it in the background. ZxRow shape mirrors
  /// [upsertMany]'s input so the caller can rebuild nodes without remapping.
  List<Map<String, Object?>> loadRecent(int sinceMs, {int limit = 4096}) {
    final db = _db;
    if (db == null) return const [];
    try {
      final rows = db.select('''
        SELECT id, pubkey, callsign, services, hops, via, uptime, first_seen, last_seen
        FROM nodes
        WHERE last_seen >= ?
        ORDER BY last_seen DESC
        LIMIT ?
      ''', [sinceMs, limit]);
      return [
        for (final r in rows)
          {
            'id': r['id'],
            'pubkey': r['pubkey'],
            'callsign': r['callsign'],
            'services': r['services'],
            'hops': r['hops'],
            'via': r['via'],
            'uptime': r['uptime'],
            'firstSeen': r['first_seen'],
            'lastSeen': r['last_seen'],
          }
      ];
    } catch (e) {
      LogService.instance.add('ObservedStore: loadRecent failed: $e');
      return const [];
    }
  }

  /// [op] answered on the store's thread when it runs, [here] otherwise:
  /// the reads made at every start went through every node ever heard
  /// (16,555 on TANK2), about 1.7 s of the main isolate in the seconds the
  /// launcher appears (2026-12-13, performance.md 8.41).
  Future<Object?> _soon(String op, Object? arg, Object? Function() here) async {
    final w = _worker;
    if (w != null && w.alive) return w.call(op, arg);
    return here();
  }

  /// [loadFirstSeen] on the store's thread.
  Future<Map<String, int>> loadFirstSeenSoon() async =>
      ((await _soon('firstSeen', null, loadFirstSeen)) as Map? ?? const {}).cast<String, int>();

  /// [namedPeers] on the store's thread.
  Future<List<Map<String, Object?>>> namedPeersSoon({int limit = 256}) async => [
        for (final r in (await _soon('namedPeers', limit, () => namedPeers(limit: limit))) as List? ?? const [])
          (r as Map).cast<String, Object?>(),
      ];

  /// [topXprsPeers] on the store's thread.
  Future<List<Map<String, Object?>>> topXprsPeersSoon({int limit = 64}) async => [
        for (final r in (await _soon('topXprsPeers', limit, () => topXprsPeers(limit: limit))) as List? ?? const [])
          (r as Map).cast<String, Object?>(),
      ];

  /// [stats], counted on the store's thread when it runs (three of its five
  /// counts read every row), here otherwise.
  Future<Map<String, dynamic>> statsSoon() async {
    final w = _worker;
    if (w != null && w.alive) {
      final r = await w.call('stats', null);
      if (r is Map) return r.cast<String, dynamic>();
    }
    return stats();
  }

  /// Summary counts over everything ever persisted: total nodes, how many are
  /// XPRS software, the earliest first-seen, and recent activity.
  Map<String, dynamic> stats() {
    final db = _db;
    if (db == null) {
      return {'total': 0, 'xprs': 0, 'unnamed': 0, 'oldest': 0, 'seen24h': 0};
    }
    try {
      int scalar(String sql, [List<Object?> p = const []]) {
        final r = db.select(sql, p);
        final v = r.isEmpty ? 0 : r.first['v'];
        return v is int ? v : 0;
      }

      final now = DateTime.now().millisecondsSinceEpoch;
      return {
        'total': scalar('SELECT count(*) AS v FROM nodes'),
        // Devices we can name. The count a person reads.
        'xprs': scalar('SELECT count(*) AS v FROM nodes WHERE xprs=1'),
        // Nodes running our software that we never could name — reported so
        // the strict rule stays auditable rather than silently discarding.
        'unnamed': scalar(
            "SELECT count(*) AS v FROM nodes WHERE svc_xprs=1 AND "
            "(callsign IS NULL OR callsign='')"),
        'oldest': scalar('SELECT COALESCE(min(first_seen),0) AS v FROM nodes'),
        'seen24h': scalar(
            'SELECT count(*) AS v FROM nodes WHERE last_seen > ?',
            [now - 86400000]),
      };
    } catch (e) {
      LogService.instance.add('ObservedStore: stats failed: $e');
      return {'total': 0, 'xprs': 0, 'unnamed': 0, 'oldest': 0, 'seen24h': 0};
    }
  }

  void close() {
    _worker?.close();
    _worker = null;
    try {
      _db?.dispose();
    } catch (_) {}
    _db = null;
  }
}

/// The observed store on its own thread: the batch write and the counts.
class _ObservedTarget implements StoreWorkerTarget {
  _ObservedTarget(this.st);
  final ObservedStore st;

  @override
  Object? handle(String op, Object? arg) {
    switch (op) {
      case 'upsert':
        st._upsertHere([
          for (final r in (arg as List? ?? const []))
            (r as Map).cast<String, Object?>(),
        ]);
        return null;
      case 'stats':
        return st.stats();
      case 'firstSeen':
        return st.loadFirstSeen();
      case 'namedPeers':
        return st.namedPeers(limit: arg as int? ?? 256);
      case 'topXprsPeers':
        return st.topXprsPeers(limit: arg as int? ?? 64);
    }
    return null;
  }

  @override
  void close() => st.close();
}
