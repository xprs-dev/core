/*
 * xprs_gossip — who was heard where (docs/XPRS.md section 12.9.4).
 *
 * The layered callsign→whereabouts table every archiver keeps. Three layers,
 * consulted in this order and stored with different lifetimes, because
 * durability is what keeps the table small and the routing honest:
 *
 *   L1  declared     the callsign's own `t:mailbox hold:` -- lives in
 *                    XprsArchive.mailbox_decl (13.12); this file only READS
 *                    it, through the reverse query the archive now has.
 *   L2  visits       last K distinct archivers that heard the callsign
 *                    DIRECTLY on a short-range bearer. Never expires; the
 *                    ring evicts the oldest distinct archiver. Radio truth
 *                    only -- an internet-borne claim cannot write it.
 *   L3  sightings    freshest (gateway, bearer, ts) claims, at most G per
 *                    callsign, TTL'd. Freshest wins.
 *
 * Validity (12.9.4): every entry is credited to the SIGNER of the packet it
 * came from. Unsigned observations feed nothing here; a per-signer interval
 * meters ingestion; the whole table lives under a byte budget.
 *
 * Performance (docs/performance.md 4.2): the feeds run on the receive path
 * for every packet, so the cheap checks come first and everything here is
 * an indexed upsert on an already-parsed packet. No timers -- the TTL sweep
 * piggybacks on inserts, at most once a minute.
 */
import 'dart:async';


import '../../storage/store_db.dart';

import '../log_service.dart';
import 'xprs_packet.dart';

/// One reachability edge: [observer] hears [heard] directly, on [bearer].
///
/// The same rows [XprsGossip.whereIs] reads, turned the other way up. That
/// query answers "who can reach X" -- one hop, about one callsign, which is
/// all a carrier deciding where to deposit mail ever needs (12.9.4). A path
/// needs the whole adjacency at once, and this is it.
///
/// `direct` marks an edge this station witnessed itself rather than one it
/// was told about. 10.6.3 is blunt about the difference: a station "may list
/// callsigns it cannot hear, and nothing here detects that", so a claim is
/// worth less than a hearing and a reader that cannot tell them apart is
/// trusting the wrong one.
class GossipEdge {
  final String observer;
  final String heard;
  final String bearer;
  final int tsMs;
  final bool durable; // L2 (radio truth) rather than L3
  final bool direct; // we are the observer
  const GossipEdge(
    this.observer,
    this.heard,
    this.bearer,
    this.tsMs, {
    this.durable = false,
    this.direct = false,
  });

  Map<String, dynamic> json(int nowMs) => {
    'from': observer,
    'hears': heard,
    'link': bearer,
    'ageS': ((nowMs - tsMs) / 1000).round(),
    'layer': durable ? 'L2' : 'L3',
    'direct': direct,
  };
}

/// One place a callsign was seen, for routing.
///
/// [live] tells the two layers apart for a reader that routes: an L3 row is a
/// claim inside its TTL ("deliver NOW" in 12.9.4's words) and every such
/// gateway is worth a copy; an L2 row is where the callsign TENDS to surface,
/// and only the freshest of those is worth one, and only with no live claim.
class GossipSighting {
  final String callsign;
  final String gateway;
  final String bearer;
  final int tsMs;
  final bool live;
  const GossipSighting(this.callsign, this.gateway, this.bearer, this.tsMs,
      {this.live = true});
}

class XprsGossip {
  XprsGossip._();
  static final XprsGossip instance = XprsGossip._();

  /// Reference constants of 12.9.4. K and G are per-callsign caps; the TTL
  /// bounds L3; the byte budget bounds the whole table (an always-on archiver raises it).
  static const int visitRingK = 100;
  static const int liveCapG = 8;
  static const Duration liveTtl = Duration(hours: 24);
  static const int defaultMaxBytes = 5 * 1024 * 1024;

  /// Bearers that count as radio truth for L2 (12.9.4: short-range only —
  /// `rns`/internet never writes the durable layer).
  static const Set<String> kShortRange = {
    'ble',
    'lan',
    'espnow',
    'lora',
    'wifi',
    'vhf',
    'uhf',
    'hf',
  };

  ZxSqlDb? _db;

  /// The budget, counted as rows times [rowBytes] (what the rows hold, not
  /// what the file takes: zx compresses, and the file carries superseded
  /// pages until its next compaction).
  int maxBytes = defaultMaxBytes;
  static const int rowBytes = 96;

  /// Writes waiting for the next commit: the funnel notes several sightings
  /// a second, and one commit per write would cost a commit's bytes each.
  /// Committed when [flushRows] are waiting or [flushEvery] has passed (on
  /// the insert path), before every read, and at close. A crash loses at
  /// most those seconds of sightings.
  final List<(String, List<Object?>)> _pending = [];
  final Set<String> _pendingLive = {};
  int _lastFlushMs = 0;
  static const int flushRows = 50;
  static const int flushEvery = 10000;
  int accepted = 0, refusedUnsigned = 0, refusedQuota = 0;

  /// Per-signer ingestion meter (12.9.4: one observer's gossip at the rate
  /// its own adverts arrive). 30 s matches the fastest beacon cadence.
  final Map<String, int> _signerLastMs = {};
  final Map<String, int> _directLastMs = {};
  static const int _signerIntervalMs = 30000;
  int _lastSweepMs = 0;

  bool get ready => _db != null;

  void init(String path) {
    try {
      // Plain: written by the headless engine, which may run before the
      // profile is unlocked. Small pages: it commits small batches often.
      final db = openStoreDb(path, kind: StoreKind.plain, pageSize: 4096);
      db.execute(
        'CREATE TABLE IF NOT EXISTS gossip_visits('
        'callsign TEXT NOT NULL, gateway TEXT NOT NULL,'
        'bearer TEXT NOT NULL, first_ts INTEGER NOT NULL,'
        'last_ts INTEGER NOT NULL,'
        'PRIMARY KEY(callsign, gateway))',
      );
      db.execute(
        'CREATE INDEX IF NOT EXISTS idx_gv_call_last '
        'ON gossip_visits(callsign, last_ts)',
      );
      db.execute(
        'CREATE TABLE IF NOT EXISTS gossip_live('
        'callsign TEXT NOT NULL, gateway TEXT NOT NULL,'
        'bearer TEXT NOT NULL, ts INTEGER NOT NULL, signer TEXT NOT NULL,'
        'PRIMARY KEY(callsign, gateway))',
      );
      db.execute(
        'CREATE INDEX IF NOT EXISTS idx_gl_call_ts '
        'ON gossip_live(callsign, ts)',
      );
      // Pointers from other archivers' directories (12.9): which archiver
      // lists which callsign, and how fresh its last hearing was. Pointers
      // only, never the content behind them; bounded by [directoryMaxRows].
      db.execute(
        'CREATE TABLE IF NOT EXISTS directory_ptr('
        'callsign TEXT NOT NULL, archiver TEXT NOT NULL,'
        'last_ts INTEGER NOT NULL,'
        'PRIMARY KEY(callsign, archiver))',
      );
      db.execute(
        'CREATE INDEX IF NOT EXISTS idx_dp_last ON directory_ptr(last_ts)',
      );
      _db = db;
    } catch (e) {
      LogService.instance.add('Gossip: store failed to open: $e');
    }
  }

  void _write(String sql, List<Object?> params) => _pending.add((sql, params));

  /// Commits the waiting writes in one transaction.
  void flush() {
    final db = _db;
    if (db == null || _pending.isEmpty) return;
    final work = List.of(_pending);
    _pending.clear();
    _pendingLive.clear();
    _lastFlushMs = DateTime.now().millisecondsSinceEpoch;
    try {
      db.transaction(() {
        for (final (sql, params) in work) {
          db.execute(sql, params);
        }
      });
    } catch (e) {
      LogService.instance.add('Gossip: commit of ${work.length} writes failed: $e');
    }
  }

  void _maybeFlush(int now) {
    if (_pending.length >= flushRows || now - _lastFlushMs >= flushEvery) {
      flush();
    }
  }

  void close() {
    flush();
    _db?.dispose();
    _db = null;
    _ptrLast.clear();
    _ptrRows = null;
    // The meters belong to the table: a closed one forgets them, so a table
    // opened next (another profile's, or the bench's next station) starts
    // with nobody debounced or inside a quota window.
    _signerLastMs.clear();
    _directLastMs.clear();
    _askedAlwaysOnMs.clear();
    _lastSweepMs = 0;
  }

  /// This station heard [callsign] itself, with no `via:`. The one feed that
  /// needs no signature — our own radio is its own witness.
  ///
  /// [shortRange] overrides what the bearer word says about L2: a hearing
  /// that came through the station's HTTP API on bearer `lan` is radio truth
  /// only when the visitor is actually on the station's own network, and a
  /// visitor from across the internet writes the live layer alone. Null
  /// reads the bearer ([kShortRange]), which is every radio hearing.
  void noteDirect(
    String callsign,
    String selfCallsign, {
    required String bearer,
    int? nowMs,
    bool? shortRange,
  }) {
    final db = _db;
    if (db == null || callsign.isEmpty || selfCallsign.isEmpty) return;
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    // This sits on the funnel: every beacon from every neighbour lands here,
    // several a second on a busy bench, and each write below is two zx
    // statements on this isolate. The table's answer does not change by the
    // beacon — debounce identical sightings in RAM and pay the disk once a
    // minute per (callsign, bearer) (performance.md 4.2: no timers, the
    // check rides the insert).
    final dk = '$callsign|$selfCallsign|$bearer';
    final dl = _directLastMs[dk] ?? 0;
    if (now - dl < 60000) return;
    _directLastMs[dk] = now;
    if (_directLastMs.length > 512) {
      _directLastMs.remove(_directLastMs.keys.first);
    }
    _noteLive(db, callsign, selfCallsign, bearer, now, selfCallsign);
    if (shortRange ?? kShortRange.contains(bearer)) {
      _noteVisit(db, callsign, selfCallsign, bearer, now);
    }
    accepted++;
    _maybeFlush(now);
    _maybeSweep(db, now);
  }

  // ── directory pointers (12.9) ─────────────────────────────────────────────

  /// How many pointer rows the table keeps; the stalest leave first.
  static int directoryMaxRows = 50000;

  /// Another archiver's directory, as (callsign, last heard) pairs: keep a
  /// pointer per line saying [archiver] lists that callsign. One
  /// transaction per file; a listing larger than the cap is cut to its
  /// freshest lines before it is written, so the table is never the file.
  /// Per archiver, the newest stored time of each pointer it gave; and the
  /// table's row count once read (null: not known).
  final Map<String, Map<String, int>> _ptrLast = {};
  int? _ptrRows;

  void notePointers(String archiver, Iterable<(String, int)> entries) {
    final db = _db;
    final a = archiver.trim().toUpperCase();
    if (db == null || a.isEmpty) return;
    final rows = entries
        .map((e) => (e.$1.trim().toUpperCase(), e.$2))
        .where((e) => e.$1.isNotEmpty && e.$1 != a)
        .toList()
      ..sort((x, y) => y.$2.compareTo(x.$2));
    final keep = rows.length > directoryMaxRows
        ? rows.sublist(0, directoryMaxRows)
        : rows;
    // A directory read again is mostly what it said last time: write only
    // the pointers that moved. Every row upserted and the table re-sorted
    // for the cap on each read was 5% of TANK2's main isolate (8.35).
    final last = _ptrLast.putIfAbsent(a, () => {});
    final moved = [
      for (final (call, ts) in keep)
        if ((last[call] ?? -1) < ts) (call, ts)
    ];
    if (moved.isEmpty) return;
    final added = moved.where((e) => !last.containsKey(e.$1)).length;
    flush();
    try {
      db.transaction(() {
        // Many rows a statement: one each was 114 ms for fifty (TANK2).
        for (var i = 0; i < moved.length; i += 50) {
          final some = moved.skip(i).take(50).toList();
          db.execute(
            'INSERT INTO directory_ptr(callsign,archiver,last_ts) VALUES '
            '${List.filled(some.length, '(?,?,?)').join(',')} '
            'ON CONFLICT(callsign,archiver) DO UPDATE SET '
            'last_ts=MAX(last_ts, excluded.last_ts)',
            [for (final (call, ts) in some) ...[call, a, ts]],
          );
        }
        // The cap: stalest pointers leave, whoever wrote them (every row
        // past the cap-th freshest; an explicit big LIMIT, not
        // a LIMIT of -1). Only when rows were added and may pass it.
        _ptrRows ??= db
                .select('SELECT COUNT(*) c FROM directory_ptr LIMIT 1')
                .first['c'] as int? ??
            0;
        _ptrRows = _ptrRows! + added;
        if (_ptrRows! > directoryMaxRows) {
          db.execute(
            'DELETE FROM directory_ptr WHERE rowid IN '
            '(SELECT rowid FROM directory_ptr ORDER BY last_ts DESC '
            'LIMIT 9223372036854775807 OFFSET ?)',
            [directoryMaxRows],
          );
          _ptrRows = null; // counted again next time
          _ptrLast.clear(); // rows of any archiver may have left
        }
      });
      for (final (call, ts) in moved) {
        last[call] = ts;
      }
    } catch (e) {
      LogService.instance.add('Gossip: directory pointers failed: $e');
    }
  }

  /// The archivers whose directories list [callsign], freshest hearing
  /// first (12.9: the peers "whose directories list it" are what a 404's
  /// `m:try` names after the callsign's own holders).
  List<String> keepersOf(String callsign, {int max = 8}) {
    final db = _db;
    if (db == null) return const [];
    final call = callsign.trim().toUpperCase();
    if (call.isEmpty) return const [];
    return [
      for (final r in db.select(
        'SELECT archiver FROM directory_ptr WHERE callsign=? '
        'ORDER BY last_ts DESC LIMIT ?',
        [call, max],
      ))
        r['archiver'] as String,
    ];
  }

  /// Cheap pre-check for the ingest hot path: would a `hears:` claim from
  /// [observer] be admitted right now, or is it inside the per-signer quota
  /// window? One map lookup, no mutation. Call it BEFORE paying the
  /// signature verify — the verify is a curve operation on the calling
  /// isolate, a station beacons its observation every few seconds, and the
  /// quota admits one per interval anyway: verifying the ones the quota is
  /// about to refuse was pure main-isolate heat (performance.md 4.2).
  bool wouldAcceptHears(String observer, {int? nowMs}) {
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    return now - (_signerLastMs[observer] ?? 0) >= _signerIntervalMs;
  }

  /// A verified observation from [observer] whose `hears:` lists callsigns it
  /// hears directly on [link]. [verified] is the packet's signature verdict —
  /// an unsigned or unverifiable claim feeds nothing (12.9.4).
  void noteHears(
    String observer,
    List<String> hears, {
    required String link,
    required bool verified,
    int? nowMs,
  }) {
    final db = _db;
    if (db == null || observer.isEmpty || hears.isEmpty) return;
    if (!verified) {
      refusedUnsigned++;
      return;
    }
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final last = _signerLastMs[observer] ?? 0;
    if (now - last < _signerIntervalMs) {
      refusedQuota++;
      return;
    }
    _signerLastMs[observer] = now;
    if (_signerLastMs.length > 512) {
      _signerLastMs.remove(_signerLastMs.keys.first);
    }
    final radio = kShortRange.contains(link);
    for (final c in hears) {
      final call = c.trim().toUpperCase();
      if (call.isEmpty || call == observer) continue;
      _noteLive(db, call, observer, link, now, observer);
      if (radio) _noteVisit(db, call, observer, link, now);
    }
    accepted++;
    _maybeFlush(now);
    _maybeSweep(db, now);
  }

  /// A (callsign, gateway) pair the live layer did not have a moment ago --
  /// a station just reported hearing somebody for the first time, or again
  /// after the TTL. The one event a holder of that somebody's mail is waiting
  /// for (12.8.1: Part 3 of the return leg): the forwarder re-runs on it.
  /// Not fired for a refresh of a pair already held, which is nearly every
  /// beacon, so the callback is rare by construction.
  void Function(String callsign, String gateway)? onSighting;

  void _noteLive(
    ZxSqlDb db,
    String call,
    String gw,
    String bearer,
    int now,
    String by,
  ) {
    // One indexed point lookup on the primary key, before the upsert makes
    // the question unanswerable.
    final key = '$call|$gw';
    final fresh = !_pendingLive.contains(key) &&
        db.select(
          'SELECT 1 FROM gossip_live WHERE callsign=? AND gateway=? LIMIT 1',
          [call, gw],
        ).isEmpty;
    _pendingLive.add(key);
    _write(
      'INSERT INTO gossip_live(callsign,gateway,bearer,ts,signer) '
      'VALUES(?,?,?,?,?) ON CONFLICT(callsign,gateway) DO UPDATE SET '
      'bearer=excluded.bearer, ts=MAX(ts, excluded.ts), signer=excluded.signer',
      [call, gw, bearer, now, by],
    );
    // The per-callsign G cap: stalest beyond G go.
    _write(
      'DELETE FROM gossip_live WHERE callsign=? AND gateway NOT IN '
      '(SELECT gateway FROM gossip_live WHERE callsign=? '
      'ORDER BY ts DESC LIMIT ?)',
      [call, call, liveCapG],
    );
    if (fresh && onSighting != null) {
      try {
        onSighting!(call, gw);
      } catch (e) {
        LogService.instance.add('XPRS: gossip sighting hook failed: $e');
      }
    }
  }

  void _noteVisit(ZxSqlDb db, String call, String gw, String bearer, int now) {
    _write(
      'INSERT INTO gossip_visits(callsign,gateway,bearer,first_ts,last_ts) '
      'VALUES(?,?,?,?,?) ON CONFLICT(callsign,gateway) DO UPDATE SET '
      'bearer=excluded.bearer, last_ts=MAX(last_ts, excluded.last_ts)',
      [call, gw, bearer, now, now],
    );
    // The K ring: oldest DISTINCT archiver leaves when a new one arrives.
    _write(
      'DELETE FROM gossip_visits WHERE callsign=? AND gateway NOT IN '
      '(SELECT gateway FROM gossip_visits WHERE callsign=? '
      'ORDER BY last_ts DESC LIMIT ?)',
      [call, call, visitRingK],
    );
  }

  /// TTL for L3 and the byte budget, at most once a minute, on the insert
  /// path (no timers — performance.md 8.2).
  void _maybeSweep(ZxSqlDb db, int now) {
    if (now - _lastSweepMs < 60000) return;
    _lastSweepMs = now;
    flush();
    try {
      db.transaction(() {
        db.execute('DELETE FROM gossip_live WHERE ts < ?', [
          now - liveTtl.inMilliseconds,
        ]);
        final rows = (db
                // arch-ignore: no-unbounded-select one row: two COUNT(*) aggregates
                .select('SELECT (SELECT COUNT(*) FROM gossip_live) + '
                    '(SELECT COUNT(*) FROM gossip_visits) n')
                .first['n'] as int);
        if (rows * rowBytes > maxBytes) {
          // Over budget: L3 stalest-first goes before L2 loses anything
          // (12.9.4 — the visit history is the layer allowed to live forever).
          db.execute(
            'DELETE FROM gossip_live WHERE rowid IN '
            '(SELECT rowid FROM gossip_live ORDER BY ts ASC LIMIT 512)',
          );
        }
      });
    } catch (_) {}
  }

  /// The routing answer, freshest first: L3 sightings, then L2 visits.
  /// (L1 — the recipient's own declaration — outranks both and is read from
  /// XprsArchive.holdersFor, by the callers that route.)
  List<GossipSighting> whereIs(String callsign, {int max = 8, int? nowMs}) {
    flush();
    final db = _db;
    if (db == null) return const [];
    final call = callsign.trim().toUpperCase();
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final out = <GossipSighting>[];
    final seen = <String>{};
    // The TTL is applied on the read as well as in the sweep: the sweep rides
    // inserts, and a quiet table is exactly where a stale "deliver NOW" would
    // otherwise survive.
    for (final r in db.select(
      'SELECT gateway,bearer,ts FROM gossip_live WHERE callsign=? AND ts>=? '
      'ORDER BY ts DESC LIMIT ?',
      [call, now - liveTtl.inMilliseconds, max],
    )) {
      out.add(
        GossipSighting(
          call,
          r['gateway'],
          r['bearer'],
          (r['ts'] as num).toInt(),
        ),
      );
      seen.add(r['gateway'] as String);
    }
    for (final r in db.select(
      'SELECT gateway,bearer,last_ts FROM gossip_visits WHERE callsign=? '
      'ORDER BY last_ts DESC LIMIT ?',
      [call, max],
    )) {
      if (out.length >= max) break;
      if (seen.contains(r['gateway'] as String)) continue;
      out.add(
        GossipSighting(
          call,
          r['gateway'],
          r['bearer'],
          (r['last_ts'] as num).toInt(),
          live: false,
        ),
      );
    }
    return out;
  }

  /// Every edge the store holds, freshest first — the local topology as a
  /// graph rather than as a set of separate answers.
  ///
  /// L3 first because it is the live layer, then L2 for pairs L3 has expired;
  /// an (observer, heard) pair appears once. [selfCallsign] marks our own
  /// hearings as `direct`.
  ///
  /// Bounded by [max]: this is read by an API handler on the UI isolate, and
  /// an unbounded SELECT over a 5 MB table is exactly the kind of thing
  /// docs/performance.md exists to prevent.
  List<GossipEdge> edges({int max = 512, String? selfCallsign, int? nowMs}) {
    flush();
    final db = _db;
    if (db == null) return const [];
    final self = (selfCallsign ?? '').trim().toUpperCase();
    final out = <GossipEdge>[];
    final seen = <String>{};
    for (final r in db.select(
      'SELECT callsign,gateway,bearer,ts FROM gossip_live '
      'ORDER BY ts DESC LIMIT ?',
      [max],
    )) {
      final gw = r['gateway'] as String, call = r['callsign'] as String;
      if (!seen.add('$gw|$call')) continue;
      out.add(
        GossipEdge(
          gw,
          call,
          r['bearer'] as String,
          (r['ts'] as num).toInt(),
          direct: self.isNotEmpty && gw == self,
        ),
      );
    }
    for (final r in db.select(
      'SELECT callsign,gateway,bearer,last_ts FROM gossip_visits '
      'ORDER BY last_ts DESC LIMIT ?',
      [max],
    )) {
      if (out.length >= max) break;
      final gw = r['gateway'] as String, call = r['callsign'] as String;
      if (!seen.add('$gw|$call')) continue;
      out.add(
        GossipEdge(
          gw,
          call,
          r['bearer'] as String,
          (r['last_ts'] as num).toInt(),
          durable: true,
          direct: self.isNotEmpty && gw == self,
        ),
      );
    }
    return out;
  }

  /// Gateways worth naming in a 404's `m:try` (12.9): freshest few, never us.
  List<String> tryCandidates(
    String callsign, {
    required String selfBase,
    int max = 3,
  }) {
    return [
      for (final s in whereIs(callsign, max: max + 1))
        if (s.gateway != selfBase) s.gateway,
    ].take(max).toList();
  }

  /// The miss path of 12.9.4: gossip knows nothing of [call], so ask a
  /// configured always-on archiver -- over the directed lane, because the
  /// public hubs throttle everything else. Throttled per callsign; the
  /// answer flows back through the ordinary funnel and lands here.
  final Map<String, int> _askedAlwaysOnMs = {};
  int alwaysOnAsks = 0;

  void askAlwaysOn(
    String call, {
    required Future<void> Function(String wire) publish,
    required List<String> alwaysOnArchivers,
    required String selfBase,
    int? nowMs,
  }) {
    if (alwaysOnArchivers.isEmpty) return;
    final c = call.trim().toUpperCase();
    if (c.isEmpty || c == selfBase) return;
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    if (now - (_askedAlwaysOnMs[c] ?? 0) < 600000) return; // 12.10.1 cadence
    _askedAlwaysOnMs[c] = now;
    if (_askedAlwaysOnMs.length > 128) {
      _askedAlwaysOnMs.remove(_askedAlwaysOnMs.keys.first);
    }
    final t = DateTime.now().toUtc();
    String two(int n) => n.toString().padLeft(2, '0');
    final ts =
        '${t.year}-${two(t.month)}-${two(t.day)}_'
        '${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
    final since = t.subtract(const Duration(days: 7));
    final sinceS =
        '${since.year}-${two(since.month)}-${two(since.day)}_'
        '${two(since.hour)}:${two(since.minute)}:${two(since.second)}';
    for (final sa in alwaysOnArchivers) {
      final g = sa.trim().toUpperCase();
      if (g.isEmpty || g == selfBase) continue;
      // identity first in the kind list: the observation that answers the
      // question verifies against a key that may ride the same page.
      final wire = XprsPacket.of({
        't': 'command',
        'f': selfBase,
        'd': g,
        'ts': ts,
        'cmd': 'history',
        'kind': 'identity,observation',
        'only': c,
        'since': sinceS,
      }).encode();
      alwaysOnAsks++;
      unawaited(publish(wire));
      break; // one archiver per miss per period
    }
  }

  Map<String, dynamic> statusJson() {
    flush();
    final db = _db;
    return {
      'ready': ready,
      'visits': db == null
          ? 0
          : db.select('SELECT COUNT(*) c FROM gossip_visits LIMIT 1').first['c'],
      'live': db == null
          ? 0
          : db.select('SELECT COUNT(*) c FROM gossip_live LIMIT 1').first['c'],
      'pointers': db == null
          ? 0
          : db.select('SELECT COUNT(*) c FROM directory_ptr LIMIT 1').first['c'],
      'accepted': accepted,
      'refusedUnsigned': refusedUnsigned,
      'refusedQuota': refusedQuota,
      'alwaysOnAsks': alwaysOnAsks,
    };
  }

  /// Tests: a clean slate.
  void debugReset() {
    _pending.clear();
    _pendingLive.clear();
    _db?.execute('DELETE FROM gossip_visits');
    _db?.execute('DELETE FROM gossip_live');
    _db?.execute('DELETE FROM directory_ptr');
    _ptrLast.clear();
    _ptrRows = null;
    _signerLastMs.clear();
    _directLastMs.clear();
    _lastSweepMs = 0;
    onSighting = null;
    accepted = 0;
    refusedUnsigned = 0;
    refusedQuota = 0;
  }
}
