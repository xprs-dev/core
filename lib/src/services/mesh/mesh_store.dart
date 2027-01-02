/*
 * mesh_store — the street-mesh store-and-forward archive (docs/mesh.md §6).
 *
 * Every custody node archives the 1:1 messages it carries. A zx store for
 * the same reason as media_archive.dart: atomic commits on an append-only
 * file, so a crash can't shred it.
 *
 *   mesh_store    — parked/carried messages, keyed by their am: receipt id
 *                   (or a content-hash pseudo-key 'c:<fnv>' when a frame has
 *                   no am). state 0 = in-transit (we still owe delivery),
 *                   state 1 = archive (custody handed over / e2e-acked).
 *   received_ams  — ids WE received recently; source of the beacon
 *                   have-digest bloom and the inbound duplicate check.
 *   bulk_handover — 7-day records of bulk files we passed downstream
 *                   (dup suppression after the .part is deleted).
 *
 * Quota: 7 days OR the message quota (default 100 MB), whichever first —
 * sweep drops expired rows, then archives oldest-first, then in-transit
 * lowest-urgency-oldest-first ([MeshUrgency]).
 */
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';


import '../../storage/store_db.dart';

import '../../storage/store_worker.dart';
import '../log_service.dart';
import '../xprs/xprs_mailbox.dart';
import '../xprs/xprs_vocab.dart';
import 'mesh_frame.dart';
import 'mesh_beacon.dart';
import 'mesh_bloom.dart';
import 'mesh_session.dart';
import 'mesh_table.dart';
import '../../platform/core_host.dart';
import '../../platform/fs.dart';

/// How much a carried message is worth keeping when the store is full.
///
/// The four levels are XPRS `urg:` (docs/XPRS.md §13.5), so a level stated on
/// the wire maps straight onto the eviction order with nothing to translate.
/// This replaced a two-level `prio 0/1` that meant the same thing at half the
/// resolution and could only ever be *inferred* by the carrier.
///
/// It is ordered lowest-first: [MeshStore.sweep] evicts `ORDER BY urg, ts`.
enum MeshUrgency {
  low,
  normal,
  high,
  urgent;

  /// Parse an XPRS `urg:` value.
  ///
  /// Delegates to [XprsUrgency] so the vocabulary is defined once. The store
  /// keeps its own enum because the column it writes is a storage concern and
  /// the eviction order is this file's business, but the *words* are the
  /// format's and are read by the codec.
  static MeshUrgency fromWire(String? v) => switch (XprsUrgency.fromWire(v)) {
        XprsUrgency.low => MeshUrgency.low,
        XprsUrgency.normal => MeshUrgency.normal,
        XprsUrgency.high => MeshUrgency.high,
        XprsUrgency.urgent => MeshUrgency.urgent,
      };

  /// The highest level this may be raised to. A sender states what it wants;
  /// the carrier decides what it is allowed to have.
  MeshUrgency cappedAt(MeshUrgency cap) => index <= cap.index ? this : cap;
}

class MeshStoreCounts {
  final int inTransit;
  final int archived;
  final int bytes;
  final int receivedAms;
  const MeshStoreCounts(this.inTransit, this.archived, this.bytes, this.receivedAms);
}

class MeshStore {
  MeshStore._();
  static final MeshStore instance = MeshStore._();

  ZxSqlDb? _db;
  int quotaBytes = 100 * 1024 * 1024;

  /// May our own mail [key] be handed to [peer], a station met over
  /// Bluetooth that is not its recipient? Set by the core (mesh_service):
  /// not twice to the same station, not past its hourly share of the
  /// bearer, not to one that has it on the LAN, and only what is worth
  /// carrying (XprsCopyLedger). Null hands it over, as before.
  bool Function(String key, Uint8List wire, String peer)? mayMule;

  /// Whether [peer] already took a copy of [key] (the copy ledger): asked of
  /// every relayed or carried row before it is offered again.
  bool Function(String key, String peer)? handedTo;

  /// Whether this device carries other people's mail at all.
  ///
  /// On by default: a mesh where nobody carries is a mesh that only works
  /// when both parties are awake and in range at the same moment, which is
  /// the situation store-and-forward exists to fix. The owner can still say
  /// no — it is their disk, their battery and their airtime — and then we
  /// keep our OWN outbound copies (that is not carrying, it is sending) but
  /// accept nothing on behalf of anyone else.
  bool carryForOthers = true;

  /// How much of one stranger this device will hold (2026-11-27). Carrying
  /// other people's mail is what makes a station left in a room useful, and
  /// a phone has room for a great deal of it; what it must not do is let one
  /// sender, or a crowd of callsigns made up on the spot, fill the store.
  /// Three limits, all decided here at the door, on mail that is not ours:
  ///
  /// - [perSenderMax]: rows held for one sender at once (in transit);
  /// - [perSenderPerHour]: rows taken from one sender in a clock hour;
  /// - [othersPerHour]: rows taken from everybody but us in a clock hour,
  ///   which is what bounds a thousand invented callsigns at once.
  ///
  /// A refusal is a "quota" answer to a custody offer (see [holds]), so the
  /// giver keeps its copy rather than the message belonging to nobody.
  int perSenderMax = 200;
  int perSenderPerHour = 60;
  int othersPerHour = 600;

  /// The hour the counts below belong to (seconds / 3600).
  int _hour = -1;
  final Map<String, int> _takenFrom = {};
  int _takenAll = 0;

  /// What the three limits turned away, for `/api/status` (performance.md
  /// 8.10: counters, not a log line per packet).
  int refusedSenderHeld = 0;
  int refusedSenderRate = 0;
  int refusedOthersRate = 0;
  static const int retentionS = 7 * 24 * 3600;
  // received_ams window feeding the bloom (~24 h keeps the filter sparse).
  static const int receivedWindowS = 24 * 3600;

  bool get ready => _db != null;

  /// Open (and migrate) the store. Safe to call again for a new path when the
  /// active profile changes.
  void init(String path) {
    // A store opened anew (another profile) starts its hour afresh.
    _hour = -1;
    _takenFrom.clear();
    _takenAll = 0;
    close();
    try {
      fs.directory(fs.file(path).parent.path).createSync(recursive: true);
      // Compacted by [sweep], never inside a commit: zx's own compaction
      // rewrites the whole file in the middle of whatever write crossed its
      // threshold, and here that is a custody commit on the isolate that
      // draws (performance.md 8.36).
      final db = openStoreDb(path, autoCompact: false);
      CoreHost.perfSources['meshStore'] = _drainCost;
      // relts/reln: when a release was last tried and how often (a release
      // is an ATTEMPT, 12.8.1: only a verified receipt ends custody, so the
      // row stays state 0 and these stop it re-airing at every beacon).
      // setk: the set a parked row belongs to (7.6 keys reassembly on
      // (f, ts), kept clear on sealed packets, so sealed parts of one
      // message release together). `target` is stored upper case: lookups
      // compare it directly, through the index.
      db.execute('''
        CREATE TABLE IF NOT EXISTS mesh_store(
          am TEXT PRIMARY KEY,
          target TEXT NOT NULL,
          sender TEXT NOT NULL,
          wire BLOB NOT NULL,
          ts INTEGER NOT NULL,
          size INTEGER NOT NULL,
          urg INTEGER NOT NULL DEFAULT 1,
          state INTEGER NOT NULL DEFAULT 0,
          relts INTEGER NOT NULL DEFAULT 0,
          reln INTEGER NOT NULL DEFAULT 0,
          setk TEXT NOT NULL DEFAULT '',
          live INTEGER NOT NULL DEFAULT 0
        )''');
      // live: 1 for what is handed over now or never (an ask, an answer, a
      // piece of a file), 0 for mail carried until it is delivered
      // (XprsMailbox.worthCarrying, performance.md 8.37). Files made before
      // it gain the column; their rows are sorted by [_purgeRoutine].
      try {
        db.select('SELECT live FROM mesh_store LIMIT 0');
      } catch (_) {
        db.execute('ALTER TABLE mesh_store ADD COLUMN live INTEGER DEFAULT 0');
      }
      db.execute(
          'CREATE INDEX IF NOT EXISTS idx_store_target ON mesh_store(target, state)');
      db.execute(
          'CREATE INDEX IF NOT EXISTS idx_store_setk ON mesh_store(setk)');
      // The per-sender limit's probe (_admitOthers) reads by sender.
      db.execute('CREATE INDEX IF NOT EXISTS idx_store_sender '
          'ON mesh_store(sender, state)');
      // What ages out, found without reading the whole store ([_sweepAway]).
      db.execute('CREATE INDEX IF NOT EXISTS idx_store_age '
          'ON mesh_store(state, ts)');
      db.execute('''
        CREATE TABLE IF NOT EXISTS received_ams(
          am TEXT PRIMARY KEY,
          ts INTEGER NOT NULL
        )''');
      // The sweep ages ids out and the have-bloom reads a day of them: both
      // by `ts`, a walk of every id without this.
      db.execute(
          'CREATE INDEX IF NOT EXISTS idx_received_ts ON received_ams(ts)');
      db.execute('''
        CREATE TABLE IF NOT EXISTS bulk_handover(
          sha TEXT NOT NULL,
          target TEXT NOT NULL,
          peer TEXT NOT NULL,
          ts INTEGER NOT NULL,
          PRIMARY KEY (sha, target)
        )''');
      // The core's persistent OUTGOING-packet queue. A directed LXMF send that
      // did not confirm on the first try — a 1:1 message, and crucially a
      // delivered/read RECEIPT — is written here so it survives a restart and
      // is retried (RnsService's ladder) until the target confirms delivery.
      // Distinct from `mesh_store` above, which holds OTHER people's mail we
      // carry; this holds OUR OWN packets awaiting their answer. Keyed by a
      // content hash of the packed bytes so one logical send is one row.
      db.execute('''
        CREATE TABLE IF NOT EXISTS tx_outbound(
          key TEXT PRIMARY KEY,
          dest TEXT NOT NULL,
          packed BLOB NOT NULL,
          title TEXT NOT NULL DEFAULT '',
          content TEXT NOT NULL DEFAULT '',
          tries INTEGER NOT NULL DEFAULT 0,
          at INTEGER NOT NULL
        )''');
      _received = {
        for (final r in db.select('SELECT am FROM received_ams')) r['am'] as String,
      };
      _db = db;
      _workerStarting = _startWorker(path, ++_workerGen);
    } catch (e) {
      _db = null;
      // Storage failure degrades to no custody, never to a crash.
      // ignore: avoid_print
      print('MeshStore: open failed: $e');
    }
  }

  void close() {
    _workerGen++; // a worker still starting is closed when it comes up
    _worker?.close();
    _worker = null;
    commitNow();
    _received = null;
    _bloom = null;
    _pending = _pendingWas = _counted = null;
    _countsSeen = null;
    _db?.dispose();
    _db = null;
  }

  static int _now() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

  // --- the store's own isolate ----------------------------------------------
  //
  // What a Bluetooth session hands over is read there, and the session waits
  // for it ([pendingForOffThread]): on the owner's Hotwav that read held the
  // isolate that draws 22 to 26 s of every minute (performance.md 8.37).

  StoreWorker? _worker;
  Future<void>? _workerStarting;

  /// Whether the store's own isolate is up, once it has started (or failed
  /// to). For tests and tools; nothing waits for it to work.
  Future<bool> whenWorkerUp() async {
    await _workerStarting;
    return _worker?.alive ?? false;
  }

  /// How long an ask, an answer or a file piece waits for its station: handed
  /// over now or never. Nobody is waiting for it after that, and carrying it
  /// spends a shared radio and a battery on nothing.
  static const Duration liveFor = Duration(minutes: 2);

  /// Which [init] a starting worker belongs to: a store closed or opened
  /// again meanwhile does not get it (a test's folder was being deleted
  /// while the last test's worker was still opening its file).
  int _workerGen = 0;

  Future<void> _startWorker(String path, int gen) async {
    final w = await startStoreWorker(path, storeSecretFor(path), _openForWorker,
        name: 'mesh-store');
    if (w == null) return;
    if (_db == null || gen != _workerGen) {
      w.close();
      return;
    }
    _worker = w;
    // Once a start: what earlier versions kept that is not mail goes.
    final got = await w.call('purge', null);
    if (got is Map && (got['dropped'] as int? ?? 0) > 0) {
      _pending = _pendingWas = null;
      LogService.instance.add('Mesh: dropped ${got['dropped']} held asks, '
          'answers and file pieces (not mail; ${got['kept']} kept)');
    }
    // The first number a beacon or a status gives is counted there as well.
    unawaited(countsLater());
  }

  static StoreWorkerTarget? _openForWorker(String path, String? secret) {
    try {
      return _MeshStoreTarget(
          openStoreDbWithSecret(path, secret, autoCompact: false));
    } catch (_) {
      return null;
    }
  }

  // --- one commit per burst ------------------------------------------------
  //
  // Every statement used to be its own commit: compress, encrypt and write a
  // new generation of the file, on the isolate that draws, several times for
  // each packet heard (a received id, a release counter, a retry counter).
  // On a Hotwav with 20,000 received ids and 500 parked messages that was
  // most of the 150 ms each heard packet cost (2026-12-09). Bookkeeping now
  // gathers into one transaction committed [commitWindow] after its first
  // write; reads on this connection see it at once. Taking custody of
  // somebody's message ([offer], [reArm]) still commits before returning: a
  // kill must not lose a message we said we hold. The retry queue ([txPut])
  // is gathered: the message's own copy is in its sender's store.
  //
  // Two seconds, not 200 ms: under steady traffic every window holds a write,
  // so the window IS the commit rate, and five commits a second were still
  // 12% of TANK2's main isolate (performance.md 8.35). A kill loses at most
  // two seconds of bookkeeping, which the next packets write again.

  static const Duration commitWindow = Duration(seconds: 2);

  // What this store costs the isolate that draws, said once a minute as
  // `perf: meshStore` (commit, sweep, compact, pendingFor: `<what>Ms`,
  // `<what>N`, `<what>Max`). The GATT callback held a Hotwav's main isolate
  // 250 to 690 ms at a time and nothing could say how much of it was this
  // store (2026-12-09).
  final Stopwatch _cost = Stopwatch()..start();
  final Map<String, int> _costUs = {}, _costN = {}, _costMax = {};

  void _costLap(String what, int since) {
    final d = _cost.elapsedMicroseconds - since;
    _costUs[what] = (_costUs[what] ?? 0) + d;
    _costN[what] = (_costN[what] ?? 0) + 1;
    if (d > (_costMax[what] ?? 0)) _costMax[what] = d;
  }

  Map<String, int> _drainCost() {
    final out = <String, int>{
      for (final w in _costUs.keys) ...{
        '${w}Ms': _costUs[w]! ~/ 1000,
        '${w}N': _costN[w] ?? 0,
        '${w}Max': (_costMax[w] ?? 0) ~/ 1000,
      },
    };
    _costUs.clear();
    _costN.clear();
    _costMax.clear();
    return out;
  }
  Timer? _commitTimer;

  /// Bookkeeping commits fired, and statements they carried, for /api/status.
  int commits = 0, gathered = 0;

  /// Join (or open) the gathered transaction before a bookkeeping write.
  /// [adds]: the write only parks rows, so a count a second old may stand
  /// ([pendingCount]); a write that releases or drops rows makes it exact.
  void _gather(ZxSqlDb db, {bool adds = false}) {
    _forget(adds);
    gathered++;
    if (db.inTransaction) return;
    db.execute('BEGIN IMMEDIATE');
    _commitTimer = Timer(commitWindow, commitNow);
  }

  /// Commit what was gathered: at the window's end, before a write that must
  /// last, and at close.
  void commitNow() {
    _commitTimer?.cancel();
    _commitTimer = null;
    final db = _db;
    if (db == null || !db.inTransaction) return;
    final at = _cost.elapsedMicroseconds;
    try {
      db.execute('COMMIT');
      commits++;
      _costLap('commit', at);
    } catch (e) {
      // ignore: avoid_print
      print('MeshStore: commit failed: $e');
      try {
        db.execute('ROLLBACK');
      } catch (_) {}
    }
  }

  /// A write that must be on disk before the caller goes on: the gathered
  /// ones go with it, in the same commit.
  void _durable(ZxSqlDb db, void Function() write,
      {bool commit = true, bool adds = false}) {
    _forget(adds);
    if (!db.inTransaction) {
      // Outside a transaction the statement is a commit of its own.
      final at = _cost.elapsedMicroseconds;
      write();
      _costLap('commit', at);
      return;
    }
    write();
    if (commit) commitNow();
  }

  /// [pendingCount], kept until the next write to the store. It was a COUNT
  /// over the table for every beacon, status read and low-urgency offer.
  int? _pending;

  /// Writes so far: a count that was asked for before one is not exact.
  int _changes = 0;

  void _forget(bool adds) {
    _changes++;
    _pending = null;
    if (!adds) _pendingWas = null;
  }

  /// Content pseudo-key for frames without an am token.
  static String contentKey(Uint8List wire) {
    var h = 0x811c9dc5;
    for (final x in wire) {
      h ^= x;
      h = (h * 0x01000193) & 0xFFFFFFFF;
    }
    return 'c:${h.toRadixString(16)}';
  }

  /// Park a 1:1 frame for custody. [am] may be '' (content-keyed). Returns
  /// true when newly stored (false = dup / already archived / no store).
  /// A custody MSG frame must fit one ATT write (509B minus 17B header).
  static const int maxWire = 480;

  bool offer({
    required String target,
    required String sender,
    required Uint8List wire,
    String am = '',
    MeshUrgency urg = MeshUrgency.normal,
    bool inTransit = true,
    bool ours = false,
    /// The set this row belongs to when the message was split (7.6's `(f,
    /// ts)`, through xprsSetKey). One receipt for any member releases them
    /// all -- see [purgeAm].
    String setKey = '',
    /// On disk before returning: custody a sender was told we took. False
    /// for a frame only overheard, which joins the gathered commit.
    bool durable = true,
    /// Handed over now or never: an ask, an answer, a file piece
    /// ([liveFor]). Never carried for later, never handed to a carrier.
    bool live = false,
  }) {
    final db = _db;
    if (db == null || wire.length > maxWire) return false;
    // Somebody else's mail, and the owner has switched carrying off.
    if (!carryForOthers && !ours) return false;
    final key = am.isNotEmpty ? am : contentKey(wire);
    // A frame whose am we've already seen delivered is not worth carrying.
    if (am.isNotEmpty && wasReceived(am)) return false;
    // A stranger's mail is carried, but never at the cost of our own: past this
    // many rows in transit we stop accepting the lowest level. Anything the
    // carrier itself cares about is above [MeshUrgency.low] and still gets in,
    // and the sweep sheds the bottom first — see [sweep].
    if (urg == MeshUrgency.low && _full()) return false;
    if (storeExists(db, 'SELECT 1 FROM mesh_store WHERE am = ?', [key])) {
      return false;
    }
    final from = sender.toUpperCase();
    if (!ours && !_admitOthers(db, from)) return false;
    if (!durable) _gather(db, adds: true);
    _addedSince++;
    _durable(db, adds: true, () => db.execute(
      'INSERT INTO mesh_store(am,target,sender,wire,ts,size,urg,state,setk,live) '
      'VALUES(?,?,?,?,?,?,?,?,?,?)',
      [
        key,
        target.toUpperCase(),
        from,
        wire,
        _now(),
        wire.length,
        urg.index,
        inTransit ? 0 : 1,
        setKey,
        live ? 1 : 0,
      ],
    ), commit: durable);
    return true;
  }

  /// The three limits on somebody else's mail ([perSenderMax] and the two
  /// hourly ones). Counted only when a row is actually taken, so a duplicate
  /// or a refusal costs the sender nothing and the map holds at most
  /// [othersPerHour] callsigns.
  bool _admitOthers(ZxSqlDb db, String from) {
    final hour = _now() ~/ 3600;
    if (hour != _hour) {
      _hour = hour;
      _takenFrom.clear();
      _takenAll = 0;
    }
    if (_takenAll >= othersPerHour) {
      refusedOthersRate++;
      return false;
    }
    final taken = _takenFrom[from] ?? 0;
    if (taken >= perSenderPerHour) {
      refusedSenderRate++;
      return false;
    }
    // The [perSenderMax]th row exists: one keyed probe, not a COUNT.
    if (perSenderMax <= 0 ||
        storeExists(
            db,
            'SELECT 1 FROM mesh_store WHERE sender = ? AND state = 0 '
            'LIMIT 1 OFFSET ?',
            [from, perSenderMax - 1])) {
      refusedSenderHeld++;
      return false;
    }
    _takenFrom[from] = taken + 1;
    _takenAll++;
    return true;
  }

  // ── The outgoing-packet queue (tx_outbound) ─────────────────────────────
  //
  // The persistent half of RnsService's LXMF retry ladder: the in-memory list
  // is the working set, these rows are its durable backing so a restart does
  // not lose an undelivered receipt. All writes are single-row; the pump reads
  // the whole table once, at startup.

  /// Persist (or refresh) one queued outgoing packet.
  void txPut(String key, String dest, Uint8List packed, String title,
      String content, int tries, int at) {
    final db = _db;
    if (db == null || key.isEmpty) return;
    // Gathered: the retry queue is a second chance, not the message's only
    // copy (the sender's own store keeps it), and a receipt lost to a kill
    // inside the window is answered again when the copy comes back
    // (MeshCourier._reacknowledge). Each send committed alone was 3.6% of
    // TANK2's main isolate.
    _gather(db);
    db.execute(
      'INSERT OR REPLACE INTO tx_outbound(key,dest,packed,title,content,tries,at) '
      'VALUES(?,?,?,?,?,?,?)',
      [key, dest, packed, title, content, tries, at],
    );
  }

  /// Advance a queued packet's ladder position (its try count and next-due).
  void txAdvance(String key, int tries, int at) {
    final db = _db;
    if (db == null || key.isEmpty) return;
    _gather(db);
    db.execute(
        'UPDATE tx_outbound SET tries=?, at=? WHERE key=?', [tries, at, key]);
  }

  /// Drop a queued packet — delivered, given up, or unparseable.
  void txDrop(String key) {
    final db = _db;
    if (db == null || key.isEmpty) return;
    _gather(db);
    db.execute('DELETE FROM tx_outbound WHERE key=?', [key]);
  }

  /// Load the whole queue at startup, as the working-set entry maps
  /// RnsService keeps (its field is `try`, singular, to match the in-memory
  /// list it rebuilds).
  List<Map<String, Object?>> txLoad() {
    final db = _db;
    if (db == null) return const [];
    final rows = db.select(
        'SELECT key,dest,packed,title,content,tries,at FROM tx_outbound');
    return [
      for (final r in rows)
        <String, Object?>{
          'key': r.columnAt(0) as String,
          'dest': r.columnAt(1) as String,
          'packed': r.columnAt(2) as Uint8List,
          'title': r.columnAt(3) as String,
          'content': r.columnAt(4) as String,
          'try': r.columnAt(5) as int,
          'at': r.columnAt(6) as int,
        }
    ];
  }

  /// Whether any row — in transit or archived — holds [key]. The custody
  /// answer for an offer the store refused turns on this: a key we KNOW may
  /// be answered "duplicate" (the giver archives), a key we merely refused
  /// must be answered "quota" (the giver keeps custody), or refused mail
  /// belongs to nobody.
  bool holds(String key) {
    final db = _db;
    if (db == null || key.isEmpty) return false;
    return storeExists(db, 'SELECT 1 FROM mesh_store WHERE am = ?', [key]);
  }

  /// End-to-end receipt / peer have-bloom hit: the target has [am] — drop
  /// every copy. Returns rows purged.
  int purgeAm(String am) {
    final db = _db;
    if (db == null || am.isEmpty) return 0;
    _gather(db);
    // The whole SET, not the one part. A split message is delivered or not at
    // all (7.6: a partial message is never displayed), so a receipt for any
    // member of a set says the reader has the message and every part of it can
    // go. Without this a sealed set was never released by anything, because
    // the receipt names an identifier no holder of sealed parts can compute.
    return db.transaction(() {
      final setk = db.select(
          "SELECT setk FROM mesh_store WHERE am = ? AND setk <> ''", [am]);
      db.execute('DELETE FROM mesh_store WHERE am = ?', [am]);
      var gone = db.updatedRows;
      if (setk.isNotEmpty) {
        db.execute('DELETE FROM mesh_store WHERE setk = ?',
            [setk.first['setk'] as String]);
        gone += db.updatedRows;
      }
      return gone;
    });
  }

  /// Custody handed to a peer (MSG_ACK / duplicate) — archive our copy.
  /// Rows in transit for OTHER people that this device will carry.
  ///
  /// A custodian holds mail for anyone — that is the whole point of a street
  /// mesh — but a device that never meets those targets would otherwise fill its
  /// disk with mail it can never deliver. Past this many, a stranger's frame is
  /// refused at the door; the user's own mail is never refused.
  static const int inTransitMax = 4000; // ~1.9 MB of wire at maxWire

  /// Is the store at its limit? Counted only when it may be near: rows come in
  /// through [offer] and [reArm] alone, so what was counted once plus what came
  /// since is never too low. It was a COUNT for each overheard frame.
  bool _full() {
    final was = _counted;
    if (was != null && was + _addedSince < inTransitMax * 9 ~/ 10) return false;
    // The count may be a second old: a burst since then counts as well.
    return countPending() + _addedSince >= inTransitMax;
  }

  int? _counted;
  int _addedSince = 0;

  /// Rows still owed delivery, for a number that is shown or aired: what the
  /// store's own thread counted last, and what was taken in since. Counted here
  /// it read the whole store for each beacon and status (79 to 122 ms, TANK2,
  /// app performance.md 8.69). Who decides by it asks [owesMail].
  int pendingCount() {
    final w = _worker;
    if (_db == null) return 0;
    // Nothing counted yet: a beacon that said 0 would keep who waits away.
    if (w == null || !w.alive || _counted == null) return countPending();
    if (DateTime.now().millisecondsSinceEpoch - _pendingAt >= 1000) {
      unawaited(countsLater());
    }
    return _pending ?? (_pendingWas ?? _counted ?? 0) + _addedSince;
  }

  /// Is anything still owed delivery? Never "no" from an old number: when
  /// nothing is known to wait, the store is asked.
  bool get owesMail {
    if (_db == null) return false;
    final exact = _pending;
    if (exact != null) return exact > 0;
    return (_pendingWas ?? 0) + _addedSince > 0 || countPending() > 0;
  }

  /// Take an archived row back into transit.
  ///
  /// A row we handed to somebody else is archived, not deleted — it is the
  /// receipt that we no longer owe delivery. But a peer may hand the same
  /// message BACK to us (its own route pointed at us), and answering "duplicate"
  /// then made the other side archive its copy too: two archived rows, nobody
  /// carrying it, and the message quietly gone. Re-arming is the honest answer:
  /// we accepted custody again, so we owe delivery again.
  ///
  /// Returns false when there is no such row, or when it is still in transit
  /// (we already owe it — that IS a duplicate).
  bool reArm(String key) {
    final db = _db;
    if (db == null) return false;
    final rows =
        db.select('SELECT state FROM mesh_store WHERE am = ?', [key]);
    if (rows.isEmpty) return false;
    if ((rows.first['state'] as int? ?? 0) == 0) return false;
    _addedSince++;
    _durable(db, () => db.execute('UPDATE mesh_store SET state = 0, ts = ? WHERE am = ?',
        [_now(), key]));
    return true;
  }

  void markArchived(String key) {
    final db = _db;
    if (db == null) return;
    _gather(db);
    db.execute('UPDATE mesh_store SET state = 1 WHERE am = ?', [key]);
  }

  /// Rows to release to [target] right now, newest first, **carried mail
  /// before our own**, skipping anything whose release backoff has not expired.
  ///
  /// This replaces a `pendingFor(..., max: 4)` that inherited
  /// `ORDER BY ts LIMIT 256` — the four OLDEST rows in the whole store. On a
  /// station holding 1,739 rows of its own stale outbound, the third-party
  /// message it had actually taken custody of sat behind all of them and was
  /// never selected. Bench: the recipient's archive held zero copies of it. It
  /// was carried for two hours and never delivered.
  ///
  /// Carried before own for the same reason `heldJson` orders that way: our own
  /// outbound has the LXMF retry ladder behind it, a stranger's mail has this
  /// store and nothing else.
  ///
  /// Every name that makes a row OURS: the one we air, plus the ones we no
  /// longer air but still answer to (XPRS.md 6.4.1, an operator who has set
  /// their licensed callsign). Bare, uppercase, de-duplicated.
  ///
  /// Rows this store wrote before a rename carry the old name in `sender`, so
  /// "is this mine" has to ask about all of them or our own older mail sorts
  /// and reads as a stranger's.
  static List<String> _selfNames(String self, Set<String> alsoSelf) {
    final out = <String>{};
    for (final n in [self, ...alsoSelf]) {
      final u = n.trim().toUpperCase();
      if (u.isNotEmpty) out.add(u);
    }
    return out.toList();
  }

  /// `sender IN (?,?)`, or a constant false when we have no name yet.
  ///
  /// `IN ()` is not valid SQL, and an empty name list used to be an `= ''`
  /// that matched nothing, so the false branch has to keep that meaning.
  /// It is `0 = 1` and not `0`: in an `ORDER BY` term zx's SQL
  /// reads a bare integer as an ORDINAL COLUMN
  /// REFERENCE, so `ORDER BY (0)` is not "sort by false", it is
  /// "1st ORDER BY term out of range" and the statement does not even
  /// prepare.
  static String _mineSql(List<String> names) => names.isEmpty
      ? '0 = 1'
      : 'sender IN (${List.filled(names.length, '?').join(',')})';

  /// [budget] bounds the batch in BYTES rather than rows, because that is what
  /// the bearer actually spends (§31.1).
  List<MeshPendingMsg> releasableFor(String target,
      {int budget = 900,
      String selfCallsign = '',
      Set<String> alsoSelf = const {},
      int? nowMs}) {
    final db = _db;
    if (db == null) return const [];
    final t = target.trim().toUpperCase();
    if (t.isEmpty) return const [];
    final names = _selfNames(selfCallsign, alsoSelf);
    final now = nowMs ?? _now();
    final rows = db.select(
        'SELECT am,target,sender,wire,ts,size,relts,reln FROM mesh_store '
        'WHERE state = 0 AND target = ? '
        'ORDER BY (${_mineSql(names)}) ASC, ts DESC LIMIT 64',
        [t, ...names]);
    final out = <MeshPendingMsg>[];
    var spent = 0;
    for (final r in rows) {
      final relts = r['relts'] as int? ?? 0;
      final reln = r['reln'] as int? ?? 0;
      final own = names.contains((r['sender'] as String? ?? '').toUpperCase());
      if (relts > 0 && now - relts < releaseBackoffS(reln, own: own)) continue;
      final size = r['size'] as int? ?? 0;
      if (out.isNotEmpty && spent + size > budget) break;
      spent += size;
      final key = r['am'] as String;
      out.add(MeshPendingMsg(
        am: key.startsWith('c:') ? '' : key,
        key: key,
        wire: Uint8List.fromList(r['wire'] as List<int>),
        ts: r['ts'] as int,
      ));
    }
    return out;
  }

  /// Every XPRS wire still held for [target], newest first, with no backoff
  /// and no byte budget: the forwarder's question when somebody new reports
  /// hearing [target] (12.8.1). The release ladder paces RE-AIRING on a
  /// radio; a copy to a gateway that has never had one is not a re-air, and
  /// the forwarder keeps its own once-per-gateway memory.
  List<String> heldWiresFor(String target, {int max = 64}) {
    final db = _db;
    if (db == null) return const [];
    final t = target.trim().toUpperCase();
    if (t.isEmpty) return const [];
    return [
      for (final r in db.select(
          'SELECT wire FROM mesh_store WHERE state = 0 AND target = ? '
          'ORDER BY ts DESC LIMIT ?',
          [t, max]))
        utf8.decode(r['wire'] as List<int>, allowMalformed: true),
    ].where((w) => w.startsWith('t:')).toList();
  }

  /// Every callsign this station is holding mail for, the one with the oldest
  /// waiting packet first.
  ///
  /// The release path of 12.8.1 is driven by HEARING a station, which is the
  /// right trigger on a radio: the packet from X is the evidence a path to X
  /// exists. An always-on archiver on the internet mostly never hears its
  /// recipients speak — it simply gains a path to them — so it needs the other
  /// question, "who am I holding for", to ask whether that path exists now.
  /// Without it an internet mailbox holds mail forever while the recipient is
  /// online three hops away.
  List<String> heldTargets({int max = 64}) {
    final db = _db;
    return db == null ? const [] : _heldOf(db, max);
  }

  /// [heldTargets] as the store's own thread last read them, for a status that
  /// is looked at again and again: each look read every held message whole
  /// (77 ms, TANK2, app performance.md 8.69).
  List<String> heldSeen({int max = 8}) {
    final w = _worker;
    if (w == null || !w.alive) return heldTargets(max: max);
    unawaited(countsLater());
    return _heldSeen.take(max).toList();
  }

  List<String> _heldSeen = const [];

  static List<String> _heldOf(ZxSqlDb db, int max) => [
      for (final r in db.select(
          'SELECT target, MIN(ts) t FROM mesh_store WHERE state = 0 '
          'GROUP BY target ORDER BY t ASC LIMIT ?',
          [max]))
        (r['target'] as String).toUpperCase(),
    ];

  /// How long before a released-but-unreceipted row may be released again.
  ///
  /// A release is an ATTEMPT (§12.8.1); only a receipt ends custody. Without a
  /// backoff the recipient's beacon — every thirty seconds on a live bearer —
  /// would re-air the same mail every time it landed. §31.1: *a retry is not a
  /// new packet*, it costs the same airtime as saying it the first time.
  ///
  /// Mail of ours stays at ten minutes. Somebody else's that was handed over
  /// five times without a receipt waits two hours: its reader has it and the
  /// receipt was lost, or cannot be reached this way, and letters two weeks
  /// old went out again six times an hour, each as several encrypted packets
  /// (performance.md 8.62). A reader who was away and is back does not wait
  /// for that ([releaseAfresh]).
  static int releaseBackoffS(int attempts, {bool own = false}) =>
      switch (attempts) {
        0 => 0,
        1 => 30,
        2 => 120,
        _ => own || attempts < strangerTries ? 600 : 2 * 3600,
      };
  static const int strangerTries = 5;

  /// [target] is back (XprsMonitor.onBack, a socket of its own): what is held
  /// for it is handed over as if for the first time.
  void releaseAfresh(String target) {
    final db = _db;
    final t = target.trim().toUpperCase();
    if (db == null || t.isEmpty) return;
    if (db.select(
        'SELECT 1 FROM mesh_store WHERE target = ? AND state = 0 '
        'AND reln > 0 LIMIT 1',
        [t]).isEmpty) {
      return;
    }
    _gather(db);
    db.execute(
        'UPDATE mesh_store SET relts = 0, reln = 0 '
        'WHERE target = ? AND state = 0',
        [t]);
  }

  /// Record a release ATTEMPT against [key]. Not a delivery.
  void noteReleased(String key, {int? nowMs}) {
    final db = _db;
    if (db == null) return;
    _gather(db);
    db.execute(
        'UPDATE mesh_store SET relts = ?, reln = reln + 1 WHERE am = ?',
        [nowMs ?? _now(), key]);
  }

  /// In-transit messages this session should hand to [peer]: frames FOR the
  /// peer itself, frames whose route's next hop is the peer, and — mule
  /// custody — frames WE originated whose target is nowhere in the mesh
  /// horizon (the peer carries them; custody/TTL/receipts cover a mule
  /// that never meets the target).
  List<MeshPendingMsg> pendingFor(String peer, MeshTable? table,
      {int max = 32, String selfCallsign = ''}) {
    final db = _db;
    if (db == null) return const [];
    final at = _cost.elapsedMicroseconds;
    try {
      return choose(
          pendingCandidates(db,
              peer: peer,
              self: selfCallsign,
              max: max,
              nowS: _now(),
              routed: table != null,
              neighbours: _neighboursOf(table),
              routeVia: _routesOf(table)),
          peer: peer,
          max: max);
    } finally {
      _costLap('pendingFor', at);
    }
  }

  /// [pendingFor] read on the store's own isolate: the session waits for it
  /// without the isolate that draws reading a row (performance.md 8.37).
  /// Inline where there is no worker (the web, tests).
  Future<List<MeshPendingMsg>> pendingForOffThread(
      String peer, MeshTable? table,
      {int max = 32, String selfCallsign = ''}) async {
    final w = _worker;
    if (w == null || !w.alive) {
      return pendingFor(peer, table, max: max, selfCallsign: selfCallsign);
    }
    final got = await w.call('pending', {
      'peer': peer,
      'self': selfCallsign,
      'max': max,
      'nowS': _now(),
      'routed': table != null,
      'neighbours': _neighboursOf(table).toList(),
      'routeVia': _routesOf(table),
    });
    if (got is! List) {
      return pendingFor(peer, table, max: max, selfCallsign: selfCallsign);
    }
    return choose(
        [for (final c in got) MeshCandidate.fromMap(c as Map)],
        peer: peer,
        max: max);
  }

  /// Which of [peers] this station has something for now, worked out on the
  /// store's own isolate (the scheduler asked [pendingFor] for every peer in
  /// reach at every tick and every sighting, on the isolate that draws).
  Future<Set<String>> peersWithPending(Iterable<String> peers, MeshTable? table,
      {String selfCallsign = ''}) async {
    final list = [for (final p in peers) p.toUpperCase()];
    if (list.isEmpty || _db == null) return {};
    final w = _worker;
    final Map got;
    if (w != null && w.alive) {
      final r = await w.call('pendingPeers', {
        'peers': list,
        'self': selfCallsign,
        'nowS': _now(),
        'routed': table != null,
        'neighbours': _neighboursOf(table).toList(),
        'routeVia': _routesOf(table),
      });
      if (r is! Map) return {};
      got = r;
    } else {
      got = {
        for (final p in list)
          p: [
            for (final c in pendingCandidates(_db!,
                peer: p,
                self: selfCallsign,
                max: 4,
                nowS: _now(),
                routed: table != null,
                neighbours: _neighboursOf(table),
                routeVia: _routesOf(table)))
              c.toMap(),
          ],
      };
    }
    return {
      for (final e in got.entries)
        if (choose([
          for (final c in e.value as List) MeshCandidate.fromMap(c as Map)
        ], peer: e.key as String, max: 1)
            .isNotEmpty)
          e.key as String,
    };
  }

  static Set<String> _neighboursOf(MeshTable? table) => {
        if (table != null)
          for (final n in table.neighbors.keys) n.toUpperCase(),
      };

  /// Route hash -> next hop, as data the worker can take.
  static Map<String, String> _routesOf(MeshTable? table) => {
        if (table != null)
          for (final e in table.routes.entries)
            e.key: e.value.viaCallsign.toUpperCase(),
      };

  /// What may be handed to [peer], read from the store alone: rows for the
  /// peer itself, rows whose route's next hop is the peer, and our own mail
  /// for somebody out of reach (every station met carries it, once each).
  /// No packet is parsed: whether a row is mail to carry or a live ask was
  /// decided when it was stored (`live`). Runs on either isolate.
  static List<MeshCandidate> pendingCandidates(ZxSqlDb db,
      {required String peer,
      required String self,
      required int max,
      required int nowS,
      required bool routed,
      required Set<String> neighbours,
      required Map<String, String> routeVia}) {
    final p = peer.toUpperCase();
    final me = self.toUpperCase();
    final out = <MeshCandidate>[];
    // FOR THE PEER ITSELF, by target in SQL. Urgent first (an answer the
    // peer is waiting for), carried before our own, newest first, rowid to
    // break ties (store-and-forward.md 5.5; the history of this order is in
    // git). A live row (an ask, an answer, a file piece) only while it is
    // fresh: past [liveFor] nobody is waiting for it.
    for (final r in db.select(
        'SELECT am,target,sender,wire,ts FROM mesh_store '
        'WHERE state = 0 AND target = ? AND (COALESCE(live, 0) = 0 OR ts >= ?) '
        'ORDER BY urg DESC, (sender = ?) ASC, ts DESC, rowid DESC LIMIT ?',
        [p, nowS - liveFor.inSeconds, me, max * 2])) {
      out.add(MeshCandidate(
          key: r['am'] as String,
          target: r['target'] as String,
          own: (r['sender'] as String) == me,
          ts: r['ts'] as int,
          wire: Uint8List.fromList(r['wire'] as List<int>),
          direct: true));
    }
    if (!routed) return out;
    // Relayed and carried: only mail (`live = 0`), never an ask.
    final routeOf = <String, String?>{};
    for (final r in db.select(
        'SELECT am,target,sender,ts FROM mesh_store '
        'WHERE state = 0 AND COALESCE(live, 0) = 0 AND target <> ? '
        'ORDER BY ts LIMIT 256',
        [p])) {
      final target = r['target'] as String;
      final own = me.isNotEmpty && (r['sender'] as String) == me;
      final targetIsNeighbour = neighbours.contains(target.toUpperCase());
      // Direct beats relayed: a neighbour we hear is not handed to somebody
      // else (a relay's route pointed back at us and the copy went round).
      final via = routeOf.putIfAbsent(
          target, () => routeVia[meshHashHex(meshHash(target))]);
      final bool give;
      if (via != null) {
        give = !targetIsNeighbour && via == p;
      } else {
        give = own && !targetIsNeighbour;
      }
      if (!give) continue;
      final w = db.select(
          'SELECT wire FROM mesh_store WHERE am = ? LIMIT 1', [r['am']]);
      if (w.isEmpty) continue;
      out.add(MeshCandidate(
          key: r['am'] as String,
          target: target,
          own: own,
          ts: r['ts'] as int,
          wire: Uint8List.fromList(w.first['wire'] as List<int>),
          direct: false));
      if (out.length >= max * 2) break;
    }
    return out;
  }

  /// The candidates this station may hand to [peer] now, on the isolate that
  /// keeps the copy ledger: never the same copy to the same station twice,
  /// whichever way it was chosen (a row filed under a person and addressed
  /// to their device went to them 455 times in five minutes, 2026-12-09),
  /// and our own mail to a carrier only as the ledger allows. Lookups only.
  List<MeshPendingMsg> choose(List<MeshCandidate> cands,
      {required String peer, required int max}) {
    final p = peer.toUpperCase();
    final out = <MeshPendingMsg>[];
    final seen = <String>{};
    for (final c in cands) {
      if (!seen.add(c.key)) continue;
      if (handedTo?.call(c.key, p) ?? false) continue;
      if (!c.direct && c.own && !(mayMule?.call(c.key, c.wire, p) ?? true)) {
        continue;
      }
      out.add(MeshPendingMsg(
          am: c.key.startsWith('c:') ? '' : c.key,
          key: c.key,
          wire: c.wire,
          ts: c.ts,
          target: c.target));
      if (out.length >= max) break;
    }
    return out;
  }

  /// Do we hold a 1:1 WE wrote that is addressed to [target] itself? One
  /// indexed row, asked as a yes/no (docs/performance.md 8.7).
  bool ownPendingTo(String target,
      {required String selfCallsign, Set<String> alsoSelf = const {}}) {
    final db = _db;
    final t = target.trim().toUpperCase();
    final names = _selfNames(selfCallsign, alsoSelf);
    if (db == null || t.isEmpty || names.isEmpty) return false;
    return storeExists(
        db,
        'SELECT 1 FROM mesh_store WHERE state = 0 AND target = ? '
        'AND ${_mineSql(names)}',
        [t, ...names]);
  }

  /// Distinct targets of in-transit frames WE originated (custodian path).
  List<String> ownPendingTargets(String selfCallsign,
      {Set<String> alsoSelf = const {}}) {
    final db = _db;
    final names = _selfNames(selfCallsign, alsoSelf);
    if (db == null || names.isEmpty) return const [];
    final rows = db.select(
        'SELECT DISTINCT target FROM mesh_store WHERE state = 0 '
        'AND ${_mineSql(names)}',
        names);
    return [for (final r in rows) r['target'] as String];
  }

  /// Is this handle still in transit — i.e. do we still owe its delivery?
  bool isPending(String am) {
    final db = _db;
    if (db == null || am.isEmpty) return false;
    return storeExists(
        db, 'SELECT 1 FROM mesh_store WHERE am = ? AND state = 0', [am]);
  }

  /// Count of frames we still owe delivery for, read here.
  int countPending() {
    final db = _db;
    if (db == null) return 0;
    // A number for a beacon trailer, a status line and the low-urgency
    // limit: a second old is exact enough, and a write per overheard frame
    // made it a COUNT per frame (3.3% of TANK2's main isolate).
    final now = DateTime.now().millisecondsSinceEpoch;
    final known = _pending ?? _pendingWas;
    if (known != null && now - _pendingAt < 1000) return known;
    final n = (db
            .select('SELECT COUNT(*) c FROM mesh_store WHERE state = 0')
            .first['c'] as int?) ??
        0;
    _pending = _pendingWas = _counted = n;
    _pendingAt = now;
    _addedSince = 0;
    return n;
  }

  int? _pendingWas;
  int _pendingAt = 0;

  // --- received side ---------------------------------------------------------

  /// Record an am WE received (feeds the have-bloom + duplicate check).
  void recordReceivedAm(String am) {
    final db = _db;
    if (am.isEmpty || db == null) return;
    _gather(db);
    if (_received?.add(am) ?? true) _bloom = null;
    _receivedSince?.add(am);
    db.execute(
        'INSERT OR REPLACE INTO received_ams(am, ts) VALUES(?, ?)',
        [am, _now()]);
  }

  bool wasReceived(String am) {
    final db = _db;
    if (db == null || am.isEmpty) return false;
    final known = _received;
    if (known != null) return known.contains(am);
    return storeExists(db, 'SELECT 1 FROM received_ams WHERE am = ?', [am]);
  }

  /// Every received id, in memory: asked for every frame overheard and every
  /// delivery (3.3% of TANK2's main isolate as one indexed read each). Read
  /// once at [init]; a sweep that ages rows out ages them here too. Tens of
  /// thousands of short strings, a few MB at the very most.
  Set<String>? _received;

  /// The beacon have-digest: bloom over ams received in the last ~24 h.
  ///
  /// Built once and kept until an id is recorded or aged out, or for
  /// [_bloomFor]: every session's gossip asked for it, and each time it read
  /// a day of ids (tens of thousands on a busy carrier) to say the same thing.
  Uint8List buildHaveBloom() {
    final db = _db;
    if (db == null) return Uint8List(0);
    final now = _now();
    final held = _bloom;
    if (held != null && now - _bloomAt < _bloomFor) return held;
    final rows = db.select(
        'SELECT am FROM received_ams WHERE ts > ?', [now - receivedWindowS]);
    final b = rows.isEmpty
        ? Uint8List(0)
        : meshBloomBuild(rows.map((r) => r['am'] as String));
    _bloom = b;
    _bloomAt = now;
    return b;
  }

  Uint8List? _bloom;
  int _bloomAt = 0;
  static const int _bloomFor = 600;

  /// A neighbor's beacon bloom landed: purge every parked message the bloom
  /// claims its owner already has... only when that neighbor IS the target
  /// (a bloom is a statement about its owner, not the street). Returns purged.
  int applyPeerBloom(String owner, Uint8List bloom) {
    final db = _db;
    if (db == null || bloom.length < kMeshBloomBytes) return 0;
    final rows = db.select(
        'SELECT am FROM mesh_store WHERE target = ?', [owner.toUpperCase()]);
    var purged = 0;
    for (final r in rows) {
      final key = r['am'] as String;
      if (key.startsWith('c:')) continue;
      if (meshBloomHas(bloom, key)) {
        _gather(db);
        db.execute('DELETE FROM mesh_store WHERE am = ?', [key]);
        purged++;
      }
    }
    return purged;
  }

  // --- bulk handover records ---------------------------------------------------

  void recordBulkHandover(String shaHex, String target, String peer) {
    final db = _db;
    if (db == null) return;
    _gather(db);
    db.execute(
        'INSERT OR REPLACE INTO bulk_handover(sha,target,peer,ts) VALUES(?,?,?,?)',
        [shaHex, target.toUpperCase(), peer.toUpperCase(), _now()]);
  }

  /// Forget a handover record.
  ///
  /// A handover is normally final — it is what stops a file being pushed at a
  /// peer twice. But a peer that ASKS for the file again is telling us it does
  /// not have it, and that outranks our record of having sent it.
  void clearBulkHandover(String shaHex, String target) {
    final db = _db;
    if (db == null) return;
    _gather(db);
    db.execute('DELETE FROM bulk_handover WHERE sha = ? AND target = ?',
        [shaHex, target.toUpperCase()]);
  }

  bool bulkHandedOver(String shaHex, String target) {
    final db = _db;
    if (db == null) return false;
    return db.select(
        'SELECT 1 FROM bulk_handover WHERE sha = ? AND target = ?',
        [shaHex, target.toUpperCase()]).isNotEmpty;
  }

  // --- housekeeping --------------------------------------------------------------

  /// How many undelivered frames this device will hold at once. A custody
  /// store is a pocket, not a warehouse: the bench reached 7,070 parked rows
  /// after a test marathon, every beacon then advertised mail:7070, and each
  /// neighbour dialled forever to fetch mail that was never for it -- a
  /// permanent connect/goodbye storm that chopped the link under real
  /// traffic. TTL and byte-quota both passed; a row-count cap is what was
  /// missing. Oldest, least-urgent rows shed first, same order as the quota.
  static const int pendingRowsMax = 500;

  /// 7-day TTL + quota eviction (archives first, then oldest in-transit).
  void sweep() {
    final db = _db;
    if (db == null) return;
    // One commit for the whole sweep (each statement alone would be one).
    final at = _cost.elapsedMicroseconds;
    _forget(false);
    commitNow();
    db.transaction(() {
      for (final step in _sweepSteps(db)) {
        step();
      }
    });
    _costLap('sweep', at);
    _compactNow(db);
  }

  // Here, between commits, and not inside one (see [init]).
  // The whole file is written anew: 121 ms of the isolate that draws (TANK2,
  // app performance.md 8.69). Somebody looking at the app does not wait for
  // that; the sweep comes every minute, also with the screen off. Only a file
  // grown far beyond its data is not left for later.
  void _compactNow(ZxSqlDb db) {
    final c = _cost.elapsedMicroseconds;
    final later = CoreHost.anyoneLooking();
    if (db.maybeCompact(factor: later ? 4 : 2, minGrowth: (later ? 32 : 4) << 20)) {
      _costLap('compact', c);
    }
  }

  /// [sweep], a step in each turn of the event loop: in one it held the thread
  /// that draws for 178 ms (TANK2, app performance.md 8.69). Each step stands
  /// by itself, so one that is left out is done by the next sweep.
  Future<void> sweepSliced() async {
    final db = _db;
    if (db == null) return;
    _forget(false);
    commitNow();
    // How much there is, is added up on the thread of the store; the rows go
    // here only when it is too much.
    final over = (await countsLater()).bytes > quotaBytes;
    if (!identical(db, _db)) return;
    if (await _sweepAway(db)) {
      if (!identical(db, _db)) return;
      if (over) db.transaction(() => _sweepBytes(db));
      _compactNow(db);
      return;
    }
    if (!identical(db, _db)) return;
    for (final step in _sweepSteps(db, bytes: over)) {
      await Future<void>.delayed(Duration.zero);
      if (!identical(db, _db)) return; // closed, or another profile
      commitNow();
      final at = _cost.elapsedMicroseconds;
      db.transaction(step);
      _costLap('sweep', at);
    }
    await Future<void>.delayed(Duration.zero);
    if (identical(db, _db)) _compactNow(db);
  }

  /// What aged out, found and deleted by the thread of the store: one of the
  /// steps alone held the thread that draws for 100 ms (TANK2, app
  /// performance.md 8.69). False where there is no such thread.
  Future<bool> _sweepAway(ZxSqlDb db) async {
    final w = _worker;
    if (w == null || !w.alive) return false;
    final since = _receivedSince = <String>{};
    final got = await w.call('sweep', _now());
    _receivedSince = null;
    if (got is! Map) return false;
    if (!identical(db, _db)) return true;
    final gone = (got['ids'] as List).cast<String>();
    if (gone.isNotEmpty) {
      // One received again meanwhile is not gone.
      _received?.removeAll(gone.where((am) => !since.contains(am)));
      _bloom = null;
    }
    if (got['rows'] as int > 0) {
      _forget(false);
      await countsLater(); // the number beacons show
    }
    return true;
  }

  /// Received while the thread of the store ages the ids out.
  Set<String>? _receivedSince;

  List<void Function()> _sweepSteps(ZxSqlDb db, {bool bytes = true}) => [
        () => _sweepOld(db),
        () => _sweepLive(db),
        () => _sweepMany(db),
        () => _sweepIds(db),
        if (bytes) () => _sweepBytes(db),
      ];

  void _sweepOld(ZxSqlDb db) {
    final now = _now();
    db.execute('DELETE FROM mesh_store WHERE ts < ?', [now - retentionS]);
  }

  void _sweepLive(ZxSqlDb db) {
    final now = _now();
    db.execute(
        'DELETE FROM mesh_store WHERE state = 0 AND COALESCE(live, 0) = 1 '
        'AND ts < ?',
        [now - liveFor.inSeconds]);
  }

  void _sweepMany(ZxSqlDb db) {
    _forget(false);
    // Counted: the number that is shown may be from before they came.
    final waiting = db.select('SELECT COUNT(*) c FROM mesh_store WHERE state = 0')
        .first['c'] as int;
    if (waiting <= pendingRowsMax) return;
    db.execute(
        'DELETE FROM mesh_store WHERE state = 0 AND am NOT IN ('
        'SELECT am FROM mesh_store WHERE state = 0 '
        'ORDER BY urg DESC, ts DESC LIMIT ?)',
        [pendingRowsMax]);
  }

  void _sweepIds(ZxSqlDb db) {
    final now = _now();
    // Aged out of the table and of the set in memory alike: the set used to
    // be read again whole (every id, tens of thousands on a busy carrier)
    // whenever one went.
    final old = now - receivedWindowS * 2;
    final gone = [
      for (final r
          in db.select('SELECT am FROM received_ams WHERE ts < ?', [old]))
        r['am'] as String,
    ];
    if (gone.isNotEmpty) {
      db.execute('DELETE FROM received_ams WHERE ts < ?', [old]);
      _received?.removeAll(gone);
      _bloom = null;
    }
    db.execute('DELETE FROM bulk_handover WHERE ts < ?', [now - retentionS]);
  }

  void _sweepBytes(ZxSqlDb db) {
    var total = (db.select('SELECT COALESCE(SUM(size),0) s FROM mesh_store')
        .first['s'] as int);
    if (total <= quotaBytes) return;
    for (final phase in ['state = 1', 'state = 0']) {
      while (total > quotaBytes) {
        final r = db.select(
            'SELECT am, size FROM mesh_store WHERE $phase '
            'ORDER BY urg, ts LIMIT 1');
        if (r.isEmpty) break;
        db.execute('DELETE FROM mesh_store WHERE am = ?', [r.first['am']]);
        total -= r.first['size'] as int;
      }
    }
  }

  /// The messages this device is holding for other people, newest first.
  ///
  /// Read-only and generic: the row as stored, with the wire decoded to text
  /// when it is text (XPRS is), so a viewer can show what is being carried
  /// rather than only how much. [limit] bounds a screenful.
  /// What this device is holding, **mail for other people first**.
  ///
  /// Ordering is the whole point of this call. It used to be `ORDER BY ts DESC`
  /// with a caller-side `.take(20)`, and on a station holding 1,739 of its own
  /// outbound rows the third-party mail — the only kind nothing else retries,
  /// and the only evidence that this station carries at all — never appeared.
  /// The instrument built to observe carrying could not observe it.
  ///
  /// `sender != selfCallsign` is the test: our own outbound has the LXMF retry
  /// ladder behind it, a stranger's mail has this store and nothing else.
  List<Map<String, dynamic>> heldJson(
      {int limit = 200,
      String? selfCallsign,
      Set<String> alsoSelf = const {}}) {
    final db = _db;
    if (db == null) return const [];
    final names = _selfNames(selfCallsign ?? '', alsoSelf);
    final rows = names.isEmpty
        ? db.select(
            'SELECT am, target, sender, wire, ts, size, urg, state, relts, reln '
            'FROM mesh_store ORDER BY ts DESC LIMIT ?', [limit])
        : db.select(
            'SELECT am, target, sender, wire, ts, size, urg, state, relts, reln '
            'FROM mesh_store '
            'ORDER BY (${_mineSql(names)}) ASC, ts DESC LIMIT ?',
            [...names, limit]);
    final out = <Map<String, dynamic>>[];
    for (final r in rows) {
      final blob = r['wire'];
      var text = '';
      if (blob is Uint8List) {
        // Printable-ASCII only: a binary frame is summarised by its size
        // rather than rendered as mojibake. 0x1F counts as text — it is the
        // field separator of the compact frame, so a frame full of them is
        // structured text, and it reads as a space.
        final printable = blob.every((b) =>
            b == 9 || b == 10 || b == 13 || b == 31 || (b >= 32 && b < 127));
        if (printable) {
          text = utf8.decode(
              Uint8List.fromList(blob.map((b) => b == 31 ? 32 : b).toList()),
              allowMalformed: true);
        }
      }
      out.add({
        'am': r['am'] as String? ?? '',
        'target': r['target'] as String? ?? '',
        'sender': r['sender'] as String? ?? '',
        'ts': r['ts'] as int? ?? 0,
        'size': r['size'] as int? ?? 0,
        'urg': r['urg'] as int? ?? 1,
        // 0 = still to hand on, 1 = delivered and kept for the archive window.
        'state': r['state'] as int? ?? 0,
        // Release ATTEMPTS, not deliveries — only a receipt ends custody.
        'relts': r['relts'] as int? ?? 0,
        'reln': r['reln'] as int? ?? 0,
        'wire': text,
      });
    }
    return out;
  }

  /// [counts] for a screen or a status: what was counted last, and counted
  /// again on the store's own thread for the next look. Here it read both
  /// tables whole (90 ms, TANK2, app performance.md 8.69).
  MeshStoreCounts countsSeen() {
    final w = _worker;
    if (w == null || !w.alive) return counts();
    unawaited(countsLater());
    return _countsSeen ?? const MeshStoreCounts(0, 0, 0, 0);
  }

  MeshStoreCounts? _countsSeen;
  Future<MeshStoreCounts>? _counting;

  /// [counts], read on the store's own thread where there is one.
  Future<MeshStoreCounts> countsLater() => _counting ??= () async {
        await Future<void>.delayed(Duration.zero);
        try {
          await _workerStarting;
          final w = _worker;
          if (w == null || !w.alive) return _countsSeen = counts();
          final changes = _changes, added = _addedSince, at = _pendingAt;
          // What is not committed yet is not in the count of the other thread.
          final all = !(_db?.inTransaction ?? true);
          final got = await w.call('counts', null);
          if (got is! Map) return _countsSeen ?? const MeshStoreCounts(0, 0, 0, 0);
          final c = (got['n'] as List).cast<int>();
          _heldSeen = (got['held'] as List).cast<String>();
          // Counted here meanwhile: that one is newer.
          if (all && _worker == w && at == _pendingAt) {
            _pendingWas = _counted = c[0];
            _addedSince = _addedSince > added ? _addedSince - added : 0;
            _pendingAt = DateTime.now().millisecondsSinceEpoch;
            if (_changes == changes) _pending = c[0];
          }
          return _countsSeen = MeshStoreCounts(c[0], c[1], c[2], c[3]);
        } finally {
          _counting = null;
        }
      }();

  MeshStoreCounts counts() {
    final db = _db;
    return db == null ? const MeshStoreCounts(0, 0, 0, 0) : _countsOf(db);
  }

  static MeshStoreCounts _countsOf(ZxSqlDb db) {
    final t = db.select(
        'SELECT COALESCE(SUM(CASE WHEN state=0 THEN 1 ELSE 0 END),0) i, '
        'COALESCE(SUM(CASE WHEN state=1 THEN 1 ELSE 0 END),0) a, '
        'COALESCE(SUM(size),0) s FROM mesh_store').first;
    final r = db.select('SELECT COUNT(*) c FROM received_ams WHERE ts > 0').first;
    return MeshStoreCounts(
        t['i'] as int, t['a'] as int, t['s'] as int, r['c'] as int);
  }
}

/// One row [MeshStore.pendingCandidates] found for a peer, as data that
/// crosses between isolates.
class MeshCandidate {
  MeshCandidate(
      {required this.key,
      required this.target,
      required this.own,
      required this.ts,
      required this.wire,
      required this.direct});

  final String key;
  final String target;
  final bool own;
  final int ts;
  final Uint8List wire;

  /// Addressed to the peer itself, rather than handed to it to pass on.
  final bool direct;

  Map<String, Object> toMap() => {
        'key': key,
        'target': target,
        'own': own,
        'ts': ts,
        'wire': wire,
        'direct': direct,
      };

  factory MeshCandidate.fromMap(Map m) => MeshCandidate(
      key: m['key'] as String,
      target: m['target'] as String,
      own: m['own'] as bool,
      ts: m['ts'] as int,
      wire: m['wire'] as Uint8List,
      direct: m['direct'] as bool);
}

/// The mesh store on its own isolate (store_worker.dart).
class _MeshStoreTarget implements StoreWorkerTarget {
  _MeshStoreTarget(this.db);
  final ZxSqlDb db;

  @override
  Object? handle(String op, Object? arg) {
    switch (op) {
      case 'pending':
        final a = arg as Map;
        return [
          for (final c in MeshStore.pendingCandidates(db,
              peer: a['peer'] as String,
              self: a['self'] as String,
              max: a['max'] as int,
              nowS: a['nowS'] as int,
              routed: a['routed'] as bool,
              neighbours: {...(a['neighbours'] as List).cast<String>()},
              routeVia: (a['routeVia'] as Map).cast<String, String>()))
            c.toMap(),
        ];
      case 'pendingPeers':
        final a = arg as Map;
        final neighbours = {...(a['neighbours'] as List).cast<String>()};
        final routeVia = (a['routeVia'] as Map).cast<String, String>();
        return {
          for (final p in (a['peers'] as List).cast<String>())
            p: [
              for (final c in MeshStore.pendingCandidates(db,
                  peer: p,
                  self: a['self'] as String,
                  max: 4,
                  nowS: a['nowS'] as int,
                  routed: a['routed'] as bool,
                  neighbours: neighbours,
                  routeVia: routeVia))
                c.toMap(),
            ],
        };
      case 'counts':
        final c = MeshStore._countsOf(db);
        return {
          'n': [c.inTransit, c.archived, c.bytes, c.receivedAms],
          'held': MeshStore._heldOf(db, 64),
        };
      case 'purge':
        return _purgeRoutine();
      case 'sweep':
        return _sweep(arg as int);
    }
    return null;
  }

  /// The steps of [MeshStore.sweep] that go by age and by number. Found by
  /// reading, which waits for nobody, and deleted by key, fifty a commit, so
  /// that the isolate that draws never waits long for the file. Each delete
  /// says its condition again: the row may have been renewed since it was read.
  Map<String, Object> _sweep(int now) {
    List<String> find(String sql, List<Object?> args) =>
        [for (final r in db.select(sql, args)) r['am'] as String];
    var rows = 0;
    void drop(List<String> ams, String table, String where, List<Object?> args) {
      for (var i = 0; i < ams.length; i += 50) {
        db.transaction(() {
          for (final am in ams.skip(i).take(50)) {
            db.execute('DELETE FROM $table WHERE am = ? AND $where', [am, ...args]);
          }
        });
      }
    }

    void held(String where, List<Object?> args) {
      final ams = find('SELECT am FROM mesh_store WHERE $where', args);
      drop(ams, 'mesh_store', where, args);
      rows += ams.length;
    }

    for (final state in const [0, 1]) {
      held('state = ? AND ts < ?', [state, now - MeshStore.retentionS]);
    }
    held('state = 0 AND COALESCE(live, 0) = 1 AND ts < ?',
        [now - MeshStore.liveFor.inSeconds]);
    final waiting = db.select('SELECT COUNT(*) c FROM mesh_store WHERE state = 0')
        .first['c'] as int;
    if (waiting > MeshStore.pendingRowsMax) {
      final ams = find(
          'SELECT am FROM mesh_store WHERE state = 0 '
          'ORDER BY urg DESC, ts DESC LIMIT ? OFFSET ?',
          [waiting, MeshStore.pendingRowsMax]);
      drop(ams, 'mesh_store', 'state = 0', const []);
      rows += ams.length;
    }
    final old = now - MeshStore.receivedWindowS * 2;
    final ids = find('SELECT am FROM received_ams WHERE ts < ?', [old]);
    drop(ids, 'received_ams', 'ts < ?', [old]);
    final given = now - MeshStore.retentionS;
    if (storeExists(db, 'SELECT 1 FROM bulk_handover WHERE ts < ? LIMIT 1', [given])) {
      db.execute('DELETE FROM bulk_handover WHERE ts < ?', [given]);
    }
    return {'rows': rows, 'ids': ids};
  }

  /// Drop the held rows that are not mail: earlier versions parked every
  /// addressed packet, so a carrier held strangers' history asks, archive
  /// answers and file pieces by the hundred and handed them on (8.37). A
  /// hundred rows a commit, so the isolate that draws never waits long for
  /// the file.
  Map<String, int> _purgeRoutine() {
    var dropped = 0, kept = 0;
    final gone = <String>[];
    for (final r in db.select(
        'SELECT am, wire FROM mesh_store '
        'WHERE state = 0 AND COALESCE(live, 0) = 0')) {
      final f = MeshFrame.parse(Uint8List.fromList(r['wire'] as List<int>));
      final pk = f?.packet;
      if (f != null && f.isXprs && pk != null &&
          !XprsMailbox.worthCarrying(pk)) {
        gone.add(r['am'] as String);
      } else {
        kept++;
      }
    }
    for (var i = 0; i < gone.length; i += 100) {
      final part = gone.sublist(i, i + 100 > gone.length ? gone.length : i + 100);
      db.transaction(() {
        for (final am in part) {
          db.execute('DELETE FROM mesh_store WHERE am = ?', [am]);
        }
      });
      dropped += part.length;
    }
    return {'dropped': dropped, 'kept': kept};
  }

  @override
  void close() => db.dispose();
}
