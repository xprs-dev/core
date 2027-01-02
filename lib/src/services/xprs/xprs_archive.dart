/*
 * xprs_archive — the spool of what this station has heard.
 *
 * docs/XPRS.md section 31.3 leaves retention to the station, section 24 names
 * the role (`serve:archive` "keeps a spool of what it has heard, and re-airs
 * it on cmd:history"), and until now no station kept one: the monitor's ring
 * forgets after 200 packets and a restart forgets everything. This is the
 * missing disk. Bounded — the caps are ours to pick and to change — and on by
 * default, because a spool nobody keeps is a network nobody can catch up on.
 *
 * Duplicates collapse on the derived identifier (section 25.2.1), so hearing
 * the same packet from three digipeaters costs one row. The wire is stored
 * exactly as heard — a replay re-airs original packets, unchanged — except
 * that a copy with fewer `via:` hops replaces one with more, because the
 * zero-hop copy is the closest thing to what the author transmitted.
 *
 * The hot path writes nothing: admit() appends to RAM and returns. Every
 * 20 s what was admitted is handed to the archive's own thread
 * (xprs_archive_writer.dart), which checks the signatures, writes the rows
 * and prunes, against the same file; this isolate reads it. Where there is
 * no such thread (the web, tests that do not ask for one) the same write
 * runs here, in slices.
 *
 * Also holds the `t:mailbox` declarations (section 13.12) that decide which
 * Reticulum-borne traffic may enter at all — see XprsIngest for the rule.
 */
import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';


import '../../storage/store_db.dart';
import '../../storage/store_worker.dart';
import 'package:reticulum/reticulum.dart';
import '../log_service.dart';
import '../receive/core_state.dart';
import 'xprs_id.dart';
import 'xprs_hosting.dart';
import 'xprs_archive_policy.dart';
import 'xprs_archiver_access.dart';
import 'xprs_archive_writer.dart';
import 'xprs_directory.dart' show XprsDirectoryEntry, kXprsServiceFragments;
import 'xprs_group_chain.dart' show xprsIsFounding;
import 'xprs_origin.dart';
import 'xprs_packet.dart';
import 'xprs_parts.dart';
import 'xprs_presence.dart';
import 'xprs_sealed_command.dart';
import 'xprs_sig.dart';
import 'xprs_vocab.dart';
import '../../profile/device_identity.dart';
import '../../platform/fs.dart';

/// Packet types that are never spooled.
///
/// `ping`/`pong` — section 12.1: a stale one answers a question nobody is
/// still asking. `receipt`/`result` — control traffic whose whole value is
/// consumed the moment it is heard; store-and-forward never carries them and
/// a history page re-airing day-old receipts wastes the page. `command` IS
/// kept: section 12.1 calls a command to a sleeping station mail.
// `kXprsNeverArchived` now lives with the rest of the admission rule, in
// xprs_archive_policy.dart, and is re-exported here for its existing readers.
export 'xprs_archive_policy.dart' show kXprsNeverArchived;

class _Pending {
  _Pending(this.p, this.bearer, this.rssi, this.own, this.nowMs, this.tier);
  final XprsPacket p;
  final String bearer;
  final int rssi;
  final bool own;
  final int nowMs;

  /// Which shelf the admission rule put it on (xprs_archive_policy.dart).
  /// Stored with the row, because retention reads it: mine and the people I
  /// follow are exempt from the caps, strangers are what the quota bounds.
  final Tier tier;
}

class XprsArchive {
  XprsArchive._();
  static final XprsArchive instance = XprsArchive._();

  ZxSqlDb? _db;
  bool get ready => _db != null;

  /// True while the rows are written on the archive's own thread.
  bool get writesOffThread => _writer?.alive ?? false;

  /// The index by type is in the file and type-filtered asks use it.
  bool get typeIndexReady => _typeIndex;

  /// The indexes by callsign and type are in the file.
  bool get callTypeIndexReady => _callTypeIndex;

  /// Who each observation hears is listed ([_heardBy]).
  bool get heardByReady => _heardBy;

  /// How this connection would run [sql] (tests: is an index used here, after
  /// another isolate made it).
  String debugPlan(String sql, [List<Object?> args = const []]) => [
        for (final r in _db?.select('EXPLAIN QUERY PLAN $sql', args) ?? const [])
          '${r['detail']}',
      ].join('; ');

  /// The stored packet whose §5 identifier is [id], or null when the spool
  /// holds none. This is how the core answers a read receipt for a message too
  /// old to be in [XprsReceipt]'s live pocket: the packet is resolved from the
  /// core's own persistent spool -- the sender and addressing composeRead needs
  /// -- rather than a wapp handing those fields across the door. Cheap: `id` is
  /// the packets table's primary key.
  XprsPacket? packetById(String id) {
    final w = wireById(id);
    return w == null ? null : XprsPacket.parse(w);
  }

  /// The raw wire of a received packet by its §5 id, or null. Used by the §9.2.1
  /// unlock path, which must restore bars across the ORIGINAL wire (a re-parse
  /// loses the exact bytes), so it needs the string, not the parsed packet.
  String? wireById(String id) {
    final key = id.trim().toLowerCase();
    if (key.isEmpty) return null;
    final db = _db;
    if (db == null) return null;
    try {
      final rows =
          db.select('SELECT wire FROM packets WHERE id = ? LIMIT 1', [key]);
      if (rows.isEmpty) return null;
      return rows.first.columnAt(0) as String;
    } catch (_) {
      return null;
    }
  }

  /// Whether a packet is held, looked up on the reading thread.
  Future<bool> holdsLater(String id) async {
    if (!readsOffThread) return wireById(id) != null;
    final gen = _gen;
    final w = await _readerWorker();
    if (gen != _gen) return false; // closed meanwhile
    final got = await w?.call('holds', id);
    if (got is bool) return got;
    return gen == _gen && wireById(id) != null;
  }

  /// Caps. Prefs-backed by the owner (MeshService reads them at init and on
  /// change); the defaults are a judgement, not a specification (§31.3).
  int maxBytes = 500 * 1024 * 1024;

  /// XPRS.md 10.9.3: a byte ceiling per `X5` group, and within it the oldest
  /// goes first, so one loud group cannot crowd every quiet one out of the
  /// spool. A fourth axis on 12.11, not a change to its three. The group's
  /// acts and its identity are its record and never go (a roster without
  /// its grants is no roster, 10.4), nor does what this station itself said.
  int maxGroupBytes = 8 * 1024 * 1024;
  int groupPruned = 0;
  int maxAgeDays = 365;

  /// The signer's x-only key for a callsign, or null when not held. Injected
  /// (RnsService.pubkeyForCallsign in production) so tests need no node.
  Uint8List? Function(String baseCallsign)? keyResolver;

  /// The base callsigns of the people this operator follows.
  ///
  /// The middle tier of XPRS.md 12, and the reason a pocket phone keeps
  /// anything at all beyond its own words. Rebuilt by RnsService whenever the
  /// follow list changes — never derived per packet, which would put a bech32
  /// encode in the receive funnel.
  ///
  /// This replaces `protectedCallsigns`, a hook that was declared, plumbed
  /// into the eviction SQL, and never written by anybody.
  Set<String> followed = const {};

  /// The subset of [followed] followed BY CALLSIGN (a device, XPRS.md 11.7.1),
  /// whose observations are kept and capped per station. Pushed by RnsService
  /// with [followed]; the receive funnel does one lookup.
  Set<String> followedStations = const {};

  /// The packet types a wapp follows (XprsIngest.followKind). A stranger's
  /// presence of one of these is kept only as its newest
  /// [followedKindPresenceMax] per station and type. Pushed by XprsIngest
  /// with its policy.
  Set<String> followedKinds = const {};

  /// Open groups (7.3) this station follows, by name: a message or reaction
  /// addressed to one is a room's talk, kept and served like the rooms by
  /// range (XprsIngest), and fetched by XprsCatchup.
  Set<String> followedGroups = const {};

  /// Counters for /api and for honest logs.
  int admitted = 0, dropped = 0, forged = 0;

  /// Packets that met another under the same identifier (two authors, or
  /// two seconds): the better shelf, then the newer, kept it.
  int idCollisions = 0;

  /// Told, at flush, what each packet's signature turned out to be — including
  /// the forged ones this drops. Set by the owner so the air view can badge a
  /// station without doing the curve work a second time.
  void Function(String callsign, XprsSigState state)? onVerdict;

  final List<_Pending> _pending = [];

  /// The posts of which a part was taken in lately (author and time), so that
  /// what the parts make is kept where they were, and only there.
  final Set<String> _partsOf = {};
  static const int _partsOfMost = 256;
  static String _postOf(XprsPacket p) => '${_base(p['f'] ?? '')}|${p['ts'] ?? ''}';

  /// Whether a part of [whole] was kept here. A station that keeps no rooms let
  /// the parts go by, and kept and served the message they make (2026-12-29).
  bool keepsPartsOf(XprsPacket whole) => _partsOf.contains(_postOf(whole));

  /// What was admitted and is not written yet, newest last (bounded): for a
  /// reader that must find a packet of the last seconds, which [query] does
  /// not see until the next flush.
  Iterable<XprsPacket> get unwritten => _pending.map((e) => e.p);

  /// Write on the archive's own thread instead of this isolate. Set by the
  /// host before [init] (MeshService); tests leave it off and write inline.
  bool offThreadWrites = false;
  XprsArchiveWriterPort? _writer;

  /// This instance IS the writer thread's archive (see [openWriter]).
  bool _isWriter = false;

  /// Writes other than rows, for the writer thread's next batch (see [_op]):
  /// a declaration, a visitor, a shelf change, a group forgotten.
  final List<List<Object?>> _ops = [];

  /// Visitors' "last seen", newest per callsign: sent with the next batch,
  /// never on their own (one per page request would be a stream).
  final Map<String, int> _touched = {};

  /// Keys the queued operations need (a declaration's author).
  final Map<String, Uint8List> _opKeys = {};

  /// Writes go to the thread rather than to the file from here.
  bool get _queues => !_isWriter && (_writer?.alive ?? false);

  /// The batch now with the writer thread, still findable by [pendingWire].
  List<_Pending> _handed = const [];
  Future<void>? _handing;

  /// `idx_pk_type(type, pts)` is in the file. It is built ONCE in the
  /// archive's life, by the writer thread (a spool of observations takes
  /// seconds), and stays in the file: a later start only looks it up. Until
  /// it exists a type-filtered ask is answered as before.
  bool _typeIndex = false;

  /// Set on the writer thread when it built the index, for [_apply].
  bool _typeIndexBuilt = false;

  /// `idx_pk_ft(fromc, type, pts)` and `idx_pk_tt(toc, type, pts)` are in the
  /// file: one callsign's rows of a type, as an index range. Built once by
  /// the writer thread, like [_typeIndex]; until then such an ask walks the
  /// callsign's whole range, as before.
  bool _callTypeIndex = false;
  bool _callTypeIndexBuilt = false;

  /// `heard_by` holds every observation in the file: who each one hears, so
  /// "the sightings held of X" (12.9.4) is an index range and not a read of
  /// every observation for X in its wire. Filled ONCE by the writer thread
  /// ([_fillHeardBy]) and kept by every flush after; its index is created
  /// last, so the index being there says the table is whole.
  bool _heardBy = false;
  bool _heardByBuilt = false;

  /// `room_of` lists every talk row sent to nobody ([kXprsTalk], `toc = ''`)
  /// under the chat room it belongs to (9.11: local, regional, global), so
  /// "the newest messages of Local" is an index range. The room is a word in
  /// the wire's header and was in no index: an ask for a room that holds
  /// little read every undirected message in the window to find it (TANK2,
  /// 2026-12-23: 383 to 806 ms for an empty Local room, at every start, on
  /// the thread that draws; performance.md 8.51). Filled ONCE by the writer
  /// thread ([_fillRoomOf]) and kept by every flush after; its index is
  /// created last, so the index being there says the table is whole. Until
  /// then a room ask is answered as before.
  bool _roomList = false;
  bool _roomListBuilt = false;

  /// The rooms are listed ([_roomList]).
  bool get roomListReady => _roomList;

  /// Room asks answered from the list, for tests and `/api` checks.
  int roomOfAsks = 0;

  static const String _roomOfSql = 'CREATE TABLE IF NOT EXISTS room_of('
      'id TEXT PRIMARY KEY, room TEXT NOT NULL, type TEXT NOT NULL, '
      'pts INTEGER NOT NULL)';

  /// REPLACE: an identifier taken over by another packet (the id collision
  /// rule of the flush) is that packet's line.
  static const String _roomOfSet =
      'INSERT OR REPLACE INTO room_of(id,room,type,pts) VALUES(?,?,?,?)';

  static const String _roomOfIndexSql =
      'CREATE INDEX IF NOT EXISTS idx_room_of ON room_of(room, type, pts)';

  static const List<String> _roomNames = ['local', 'regional', 'global'];

  // ── What reached this station long after it was written ─────────────────
  //
  // Somebody writes with no way out and the words get here hours later. An
  // asker's `since:` is when it last asked, and by the date of writing the
  // packet is older than that: it was named to nobody, ever (one public
  // packet in ten on n5, 2026-12-28). So a packet of a conversation that
  // comes more than [lateAfter] after its `ts:` is also listed by when it
  // came, for the answer to add (XPRS.md 11.2.1, XprsHistoryServer).
  static const Duration lateAfter = Duration(minutes: 1);

  /// The list is kept this long: an ask reaches back a month at most.
  static const Duration lateKept = Duration(days: 35);

  static const Set<String> lateKinds = {...kXprsTalk, 'moderate'};

  static const String _lateSql = 'CREATE TABLE IF NOT EXISTS late('
      'id TEXT PRIMARY KEY, type TEXT NOT NULL, at INTEGER NOT NULL, '
      'pts INTEGER NOT NULL)';
  static const String _lateIndexSql =
      'CREATE INDEX IF NOT EXISTS idx_late_at ON late(at, id)';
  static const String _lateSet =
      'INSERT OR REPLACE INTO late(id,type,at,pts) VALUES(?,?,?,?)';

  /// The rows of [types] written before [beforeMs] that came from [fromMs]
  /// on, in the order they came: at most [limit]. [afterId]: where an
  /// earlier answer stopped, among those of the same moment. An index range
  /// on when they came, then each row by its key.
  List<({int at, String id, Map<String, dynamic> row})> cameLate({
    required int fromMs,
    required int beforeMs,
    required Iterable<String> types,
    String afterId = '',
    int writtenSinceMs = 0,
    int limit = 25,
  }) {
    final db = _db;
    final kinds = {...types}.intersection(lateKinds);
    if (db == null || kinds.isEmpty || limit < 1) return const [];
    final out = <({int at, String id, Map<String, dynamic> row})>[];
    final row = db.prepare('${_rowCols}WHERE id = ?');
    try {
      var at = fromMs, id = afterId;
      // To the end of the list if it must be ([lateKept] bounds it): an
      // answer cut short here would leave the rest untold.
      while (out.length < limit) {
        final lines = db.select(
            'SELECT id,type,at,pts FROM late INDEXED BY idx_late_at '
            'WHERE at >= ? ORDER BY at, id LIMIT ?',
            [at, 256]);
        var moved = false;
        for (final l in lines) {
          final lAt = (l['at'] as num).toInt(), lId = '${l['id']}';
          if (lAt == at && id.isNotEmpty && lId.compareTo(id) <= 0) continue;
          at = lAt;
          id = lId;
          moved = true;
          final pts = (l['pts'] as num).toInt();
          if (pts >= beforeMs || pts < writtenSinceMs) continue;
          if (!kinds.contains(l['type'])) continue;
          // Gone since, or another packet under the same six characters.
          final r = row.select([lId]).firstOrNull;
          if (r == null || (r['pts'] as num).toInt() != pts) continue;
          out.add((at: lAt, id: lId, row: _rowOf(r)));
          if (out.length >= limit) break;
        }
        if (!moved || lines.length < 256) break;
      }
    } finally {
      row.dispose();
    }
    return out;
  }

  /// [cameLate], read by the reading thread where there is one: the walk and
  /// the packet of each row held a phone for 120 ms (TANK2, app
  /// performance.md 8.69).
  Future<List<({int at, String id, Map<String, dynamic> row})>> cameLateLater({
    required int fromMs,
    required int beforeMs,
    required Iterable<String> types,
    String afterId = '',
    int writtenSinceMs = 0,
    int limit = 25,
  }) async {
    if (_db != null && readsOffThread) {
      final gen = _gen;
      final w = await _readerWorker();
      if (gen != _gen) return const []; // closed meanwhile
      final got = await w?.call(
          'late', [fromMs, beforeMs, types.toList(), afterId, writtenSinceMs, limit]);
      if (gen != _gen) return const [];
      if (got is List) {
        return [
          for (final l in got.cast<List>())
            (at: l[0] as int, id: l[1] as String, row: (l[2] as Map).cast<String, dynamic>())
        ];
      }
      if (w != null && !w.alive) _reader = null;
    }
    return cameLate(
        fromMs: fromMs,
        beforeMs: beforeMs,
        types: types,
        afterId: afterId,
        writtenSinceMs: writtenSinceMs,
        limit: limit);
  }

  /// Bumped by every [init] and [close]: a reply from the thread of a store
  /// that has since been closed is not applied to the next one.
  int _gen = 0;

  /// What the writer thread did, for the minute's perf line.
  static int writerBatches = 0, writerRows = 0, writerMs = 0, writerSlowest = 0;

  /// The counters since the last call, then zero (TaskMonitorService).
  static Map<String, int> drainWriterStats() {
    if (writerBatches == 0) return const {};
    final out = {
      'batches': writerBatches,
      'rows': writerRows,
      'ms': writerMs,
      'slowest': writerSlowest,
    };
    writerBatches = writerRows = writerMs = writerSlowest = 0;
    return out;
  }

  /// A type-filtered ask is one index range per type up to this many types:
  /// every readable kind at once (ten, the page's "everything" ask) is still
  /// ten short ranges, where the fallback is a walk of the undirected rows.
  static const int _typeRangesMax = 12;

  static const String _typeIndexSql =
      'CREATE INDEX IF NOT EXISTS idx_pk_type ON packets(type, pts)';

  static const List<String> _callTypeIndexSql = [
    'CREATE INDEX IF NOT EXISTS idx_pk_ft ON packets(fromc, type, pts)',
    'CREATE INDEX IF NOT EXISTS idx_pk_tt ON packets(toc, type, pts)',
  ];

  static const String _heardBySet =
      'INSERT INTO heard_by(callc,byc,pts,id) VALUES(?,?,?,?)';

  static const String _heardBySql =
      'CREATE TABLE IF NOT EXISTS heard_by('
      'callc TEXT NOT NULL, byc TEXT NOT NULL, pts INTEGER NOT NULL, '
      'id TEXT NOT NULL)';

  static const int _pendingMax = 512;
  static const int _flushEarlyAt = 64;
  static const int _flushNowAt = 192;
  Timer? _flushTimer;

  /// The shortest gap between two timed writes: a busy room is written at
  /// most this often, so a burst is one commit, not one per row.
  static const Duration _writeBehind = Duration(seconds: 20);

  /// How long the first row of a quiet spell waits before it is written:
  /// long enough to gather a burst into one commit, short enough that a
  /// reader asking the archive (the web chat's history) sees the line in
  /// seconds. A first row always waiting the full [_writeBehind] made a
  /// line said at another station readable 13 to 22 s later.
  static const Duration _firstWriteAfter = Duration(seconds: 2);

  /// When the last timed write ran (ms since epoch), for the gap above.
  int _lastTimedWriteMs = 0;

  /// Write-behind, armed by the first row queued and by nothing else: this
  /// was a twenty-second clock that ran for as long as the store was open,
  /// 4,320 wake-ups a day to find an empty queue on a quiet phone
  /// (performance.md 8.31, shape 5). One shot: it fires [_firstWriteAfter]
  /// after the row, but never sooner than [_writeBehind] after the last
  /// timed write; it arms itself again only while rows are still waiting
  /// (a batch was out with the writer thread when it fired).
  void _armFlush() {
    if (_flushTimer != null || _db == null) return;
    final sinceLast =
        DateTime.now().millisecondsSinceEpoch - _lastTimedWriteMs;
    var wait = _writeBehind - Duration(milliseconds: sinceLast);
    if (wait < _firstWriteAfter) wait = _firstWriteAfter;
    _flushTimer = Timer(wait, () async {
      _flushTimer = null;
      _lastTimedWriteMs = DateTime.now().millisecondsSinceEpoch;
      await flushInSlices();
      if (_pending.isNotEmpty) _armFlush();
    });
  }
  bool _prunedThisSession = false;
  int _flushesSinceCap = 0;
  int _capAtMs = 0;

  /// The least time between two byte-cap passes ([_prune]). Twenty flushes
  /// were meant to be about seven minutes; on a busy public archive the
  /// writer thread flushes every second or two, and the pass (every group
  /// row read for its size, then the cap) read the 1.3 GB spool about
  /// every thirty seconds: 10 MB/s of reads, the whole file held in the
  /// page cache (hub1, 2026-12-21). Tests set it to zero.
  Duration capEvery = const Duration(minutes: 10);

  /// Open (and migrate) the spool. Safe to call again on profile switch.
  /// Rises at every [init], so what a reader kept of the last file is
  /// known to be of another one (xprsKnownArchivers).
  int opened = 0;

  void init(String path) {
    _path = path;
    close();
    opened++;
    try {
      fs.directory(fs.file(path).parent.path).createSync(recursive: true);
      // Compacted by _flush's maybeCompact, not mid-write: it can be big.
      final db = openStoreDb(path, autoCompact: false, pageCacheBytes: 8 << 20);
      db.execute('''
        CREATE TABLE IF NOT EXISTS packets(
          id     TEXT PRIMARY KEY,
          ts     INTEGER NOT NULL,
          pts    INTEGER NOT NULL,
          type   TEXT NOT NULL,
          fromc  TEXT NOT NULL,
          toc    TEXT NOT NULL DEFAULT '',
          bearer TEXT NOT NULL,
          rssi   INTEGER NOT NULL DEFAULT 0,
          mine   INTEGER NOT NULL DEFAULT 0,
          own    INTEGER NOT NULL DEFAULT 0,
          sig    INTEGER NOT NULL DEFAULT 3,
          viac   INTEGER NOT NULL DEFAULT 0,
          heard  INTEGER NOT NULL DEFAULT 1,
          last   INTEGER NOT NULL,
          tier   INTEGER NOT NULL DEFAULT 2,
          wire   TEXT NOT NULL
        )''');
      // tier: the shelf a row sits on — 0 mine, 1 followed, 2 stranger.
      db.execute('CREATE INDEX IF NOT EXISTS idx_pk_tier ON packets(tier, pts)');
      db.execute('CREATE INDEX IF NOT EXISTS idx_pk_pts ON packets(pts)');
      db.execute(
          'CREATE INDEX IF NOT EXISTS idx_pk_from ON packets(fromc, pts)');
      db.execute('CREATE INDEX IF NOT EXISTS idx_pk_to ON packets(toc, pts)');
      // By type: a lookup, never a build, here. Without a writer thread (the
      // web, tests) the store is small and it is built now, once.
      _typeIndex = db
          .select("SELECT 1 FROM zx_schema WHERE name = 'idx_pk_type'")
          .isNotEmpty;
      if (!_typeIndex && !offThreadWrites) {
        db.execute(_typeIndexSql);
        _typeIndex = true;
      }
      _callTypeIndex = [
        for (final n in const ['idx_pk_ft', 'idx_pk_tt'])
          storeExists(db, 'SELECT 1 FROM zx_schema WHERE name = ?', [n])
      ].every((there) => there);
      if (!_callTypeIndex && !offThreadWrites) {
        _callTypeIndexSql.forEach(db.execute);
        _callTypeIndex = true;
      }
      db.execute(_heardBySql);
      _heardBy = storeExists(
          db, "SELECT 1 FROM zx_schema WHERE name = 'idx_heard_by'");
      if (!_heardBy && !offThreadWrites) {
        _fillHeardBy(db);
        _heardBy = true;
      }
      db.execute(_lateSql);
      db.execute(_lateIndexSql);
      db.execute(_roomOfSql);
      _roomList = storeExists(
          db, "SELECT 1 FROM zx_schema WHERE name = 'idx_room_of'");
      if (!_roomList && !offThreadWrites) {
        _fillRoomOf(db);
        _roomList = true;
      }
      db.execute('''
        CREATE TABLE IF NOT EXISTS mailbox_decl(
          id    TEXT PRIMARY KEY,
          fromc TEXT NOT NULL,
          pos   INTEGER NOT NULL DEFAULT 0,
          since INTEGER,
          until INTEGER,
          ts    INTEGER NOT NULL,
          wire  TEXT NOT NULL
        )''');
      db.execute(
          'CREATE INDEX IF NOT EXISTS idx_decl_from ON mailbox_decl(fromc)');
      // Visitors this station serves through its web page (12.7, 12.8.3):
      // callsigns that proved their key on `/api/session` and were offered
      // this station as their mailbox. The station is their holder until they
      // declare one (13.12): their mail is shelved protected, delivered
      // through the page, and counted in `room:`.
      db.execute('''
        CREATE TABLE IF NOT EXISTS served_visitors(
          call  TEXT PRIMARY KEY,
          since INTEGER NOT NULL,
          last  INTEGER NOT NULL
        )''');
      _served
        ..clear()
        ..addAll([
          for (final r in db.select('SELECT call FROM served_visitors'))
            r['call'] as String,
        ]);
      // XPRS.md 7.8.2: what a verified withdrawal destroyed. Identifiers only,
      // no text, so a replayed original or edit is refused instead of bringing
      // the words back.
      // Counters kept with the rows (performance.md: no scan to count): per
      // (type, undirected, tier), how many rows and how many wire bytes.
      // Every insert and delete of `packets` moves them in the same
      // transaction, through RETURNING. countOf, countsByTier and the byte
      // cap read them.
      db.execute('''
        CREATE TABLE IF NOT EXISTS counts(
          k TEXT PRIMARY KEY,
          n INTEGER NOT NULL,
          b INTEGER NOT NULL
        )''');
      // The newest packet time per author, for the directory (12.9): kept at
      // flush, read in callsign order (a GROUP BY over the spool was a scan).
      db.execute('''
        CREATE TABLE IF NOT EXISTS newest(
          fromc TEXT PRIMARY KEY,
          pts   INTEGER NOT NULL
        )''');
      db.execute('CREATE INDEX IF NOT EXISTS idx_newest_pts ON newest(pts)');
      // Who said anything since a time ([activeSince]): the newest packet
      // per author that is not a `t:identity`, a range on pts. An install
      // announces its identity every thirty minutes by itself (XPRS.md 18.1),
      // so that packet says a program runs somewhere, not that anybody did
      // anything: with it counted, a phone called 146 callsigns active in a
      // day that had sent nothing else (2027-01-01).
      db.execute('''
        CREATE TABLE IF NOT EXISTS said(
          fromc TEXT PRIMARY KEY,
          pts   INTEGER NOT NULL
        )''');
      db.execute('CREATE INDEX IF NOT EXISTS idx_said_pts ON said(pts)');
      // The authors a gateway brought in from another network, where the
      // callsign does not say so itself (an APRS station: XPRS.md 9.11.5),
      // with the network and the time of the newest packet carried: what
      // [activeSince] names the network of an author from. A row per such
      // author, kept at flush and read by its key.
      db.execute('''
        CREATE TABLE IF NOT EXISTS carried(
          fromc TEXT PRIMARY KEY,
          net   TEXT NOT NULL,
          pts   INTEGER NOT NULL,
          sim   INTEGER NOT NULL
        )''');
      // Which station brought an author of another network in: the first
      // of the `via:` of a packet a gateway translated is that gateway
      // (XPRS.md 9.11.5). A row per author and gateway with the newest time,
      // so a node two gateways hear has two: what the graph hangs a node of a
      // radio network from ([broughtBy]).
      db.execute('''
        CREATE TABLE IF NOT EXISTS brought(
          fromc TEXT NOT NULL,
          byc   TEXT NOT NULL,
          pts   INTEGER NOT NULL,
          PRIMARY KEY (fromc, byc)
        )''');
      db.execute('CREATE INDEX IF NOT EXISTS idx_brought_pts ON brought(pts)');
      // Who has a name here: one row per callsign with a VERIFIED t:identity,
      // its newest nick and when it last announced itself. What Search asks
      // (names); kept at flush beside the identities themselves, so finding a
      // person or a group by name never scans the spool. `k` is the callsign
      // and the nick folded for matching (see [nameKey]).
      final namesNew = db
          .select("SELECT 1 FROM zx_schema WHERE type = 'table' "
              "AND name = 'names'")
          .isEmpty;
      db.execute('''
        CREATE TABLE IF NOT EXISTS names(
          call TEXT PRIMARY KEY,
          nick TEXT NOT NULL DEFAULT '',
          ts   INTEGER NOT NULL,
          k    TEXT NOT NULL
        )''');
      db.execute('CREATE INDEX IF NOT EXISTS idx_names_ts ON names(ts)');
      if (namesNew) _backfillNames(db);
      db.execute('''
        CREATE TABLE IF NOT EXISTS withdrawn(
          id    TEXT NOT NULL,
          fromc TEXT NOT NULL,
          ts    INTEGER NOT NULL,
          PRIMARY KEY(id, fromc)
        )''');
      // One-off repairs already done to this store, by name ([_repairVia]).
      db.execute('CREATE TABLE IF NOT EXISTS fixes(k TEXT PRIMARY KEY)');
      _db = db;
      _loadCounts(db);
      _prunedThisSession = false;
      _flushTimer?.cancel();
      _flushTimer = null;
      // Once at open, for the session's housekeeping (a flush with nothing
      // pending prunes), a full [_writeBehind] out so it stays off the
      // start-up path; after that only a queued row arms it.
      _lastTimedWriteMs = DateTime.now().millisecondsSinceEpoch;
      _armFlush();
      final gen = ++_gen;
      if (offThreadWrites && !_isWriter) {
        // The schema exists now; the thread only writes rows into it.
        unawaited(startArchiveWriter(path, storeSecretFor(path)).then((w) {
          if (gen != _gen || _db == null) {
            w?.close();
            return;
          }
          _writer = w;
          if (w != null) {
            LogService.instance.add('XPRS archive: writes on its own thread');
            // Once in the file's life: the thread builds it, this isolate
            // goes on drawing.
            if (!_typeIndex) _op(const ['typeIndex']);
            if (!_callTypeIndex) _op(const ['callTypeIndex']);
            if (!_heardBy) _op(const ['heardBy']);
            if (!_roomList) _op(const ['roomOf']);
          }
        }));
      }
    } catch (e) {
      _db = null;
      // A broken disk degrades to no archive, never to a crash.
      LogService.instance.add('XPRS archive: open failed: $e');
    }
  }

  // ── counters ─────────────────────────────────────────────────────────────

  /// key "type|u|tier" (u 1: undirected) -> [rows, wire bytes]: what the
  /// `counts` table said when last read.
  final Map<String, List<int>> _counts = {};

  /// What this isolate moved since, written as an addition. Two isolates
  /// write the table (the writer thread the rows, this one a group forgotten
  /// or a shelf changed), so neither may write the number it remembers.
  final Map<String, List<int>> _countsDelta = {};

  /// Saved since the writer last told ([_apply])?
  bool _countsSaved = false;

  // What the writer thread reports back with each batch.
  List<Object> _notes = [];
  Map<String, List<String>?> _gone = {};

  /// More rows of one kind than this in one go: the kept answers that could
  /// hold them are read again instead.
  static const int _goneMax = 2000;

  void _wentAway(String type, String toc, String id) {
    final k = '$type|$toc';
    final ids = _gone.containsKey(k) ? _gone[k] : _gone[k] = <String>[];
    if (ids == null) return;
    ids.add(id);
    if (ids.length > _goneMax) _gone[k] = null;
  }
  Map<String, int> _heldDelta = {};
  bool _namesChanged = false;

  static String _ck(String type, String toc, int tier) =>
      '$type|${toc.isEmpty ? 1 : 0}|$tier';

  void _bump(String type, String toc, int tier, int rows, int bytes) {
    // A room's kept message count follows what is filed and what goes: a
    // lookup in a map that is empty until some page has asked.
    if (_isWriter && type == 'message') {
      _heldDelta[toc] = (_heldDelta[toc] ?? 0) + rows;
    } else if (_held.isNotEmpty && type == 'message') {
      final h = _held[toc];
      if (h != null) _held[toc] = h + rows < 0 ? 0 : h + rows;
    }
    final k = _ck(type, toc, tier);
    final c = _counts.putIfAbsent(k, () => [0, 0]);
    c[0] += rows;
    c[1] += bytes;
    final d = _countsDelta.putIfAbsent(k, () => [0, 0]);
    d[0] += rows;
    d[1] += bytes;
  }

  void _readCounts(ZxSqlDb db) {
    _counts.clear();
    for (final r in db.select('SELECT k, n, b FROM counts')) {
      _counts[r['k'] as String] = [r['n'] as int, r['b'] as int];
    }
  }

  void _loadCounts(ZxSqlDb db) {
    _countsDelta.clear();
    _readCounts(db);
    if (_counts.isEmpty &&
        storeExists(db, 'SELECT 1 FROM packets')) {
      // A spool without counters: count it once.
      for (final r in db.select(
          "SELECT type, toc = '' u, tier, COUNT(*) n, SUM(length(wire)) b "
          'FROM packets GROUP BY type, toc = \'\', tier')) {
        final k = '${r['type']}|${r['u']}|${r['tier']}';
        // The table is empty: the addition is the whole number.
        _countsDelta[k] = [r['n'] as int, (r['b'] as num?)?.toInt() ?? 0];
      }
      db.transaction(() => _saveCounts(db));
    }
  }

  /// Inside the caller's transaction: add what moved, then read the table
  /// back, so the numbers include what the other isolate wrote.
  void _saveCounts(ZxSqlDb db) {
    if (_countsDelta.isEmpty) return;
    _countsSaved = true;
    for (final e in _countsDelta.entries) {
      if (e.value[0] == 0 && e.value[1] == 0) continue;
      db.execute(
          'INSERT INTO counts(k, n, b) VALUES(?, ?, ?) '
          'ON CONFLICT(k) DO UPDATE SET n = n + excluded.n, b = b + excluded.b',
          [e.key, e.value[0], e.value[1]]);
    }
    _countsDelta.clear();
    db.execute('DELETE FROM counts WHERE n <= 0');
    _readCounts(db);
  }

  /// Deletes `packets` rows ([sql] is a DELETE without RETURNING), moving
  /// the counters by what went. Returns the rows deleted.
  int _delete(ZxSqlDb db, String sql, [List<Object?> params = const []]) {
    final gone = db.select('$sql RETURNING type, toc, tier, length(wire) b, id', params);
    for (final r in gone) {
      // A kept room that could hold this row is found again by a scan. The
      // housekeeping that runs with every flush removes presence rows,
      // which are in no room, and must not cost every room its answer.
      if (_isWriter) {
        _wentAway('${r['type']}', '${r['toc']}', '${r['id']}');
      } else {
        _dropRooms(r['type'], r['toc'], {'${r['id']}'});
      }
      _bump(r['type'] as String, r['toc'] as String, r['tier'] as int, -1,
          -((r['b'] as num?)?.toInt() ?? 0));
    }
    return gone.length;
  }

  /// The wire bytes the spool holds (what the byte cap measures).
  int get dataBytes => _counts.values.fold(0, (a, c) => a + c[1]);

  void _closeReader() {
    _db?.dispose();
    _db = null;
  }

  /// How many records the spool holds (the `count:` of 13.0.1).
  int get dataCount => _counts.values.fold(0, (a, c) => a + c[0]);

  void close() {
    _handLater?.cancel();
    _handLater = null;
    _corrections = null;
    // What is still here is written here: a profile switch or an exit.
    flush();
    _gen++;
    _writer?.close();
    _writer = null;
    unawaited(_reader?.then((w) => w?.close()));
    _reader = null;
    final ops = [..._ops, for (final e in _touched.entries) ['touch', e.key, e.value]];
    _ops.clear();
    _touched.clear();
    for (final op in ops) {
      _runOp(op);
    }
    _opKeys.clear();
    _handed = const [];
    _handing = null;
    _flushTimer?.cancel();
    _flushTimer = null;
    _db?.dispose();
    _db = null;
    _rooms.clear();
    _warming.clear();
    _held.clear();
    _served.clear();
    _standing = null;
    _declaredAt.clear();
  }

  /// The person, with any device suffix removed: `X1ABCD-1` -> `X1ABCD`
  /// (spec section 3.1). One definition, shared, so the person/device
  /// split cannot drift between the archive, the ingest and the server.
  static String _base(String c) => NostrCrypto.bareCallsign(c);

  /// Record a heard packet. O(1): RAM append, nothing else — this sits on the
  /// radio receive path. [own] marks our own publication at transmit time.
  /// Test seam: every packet this archive accepted, in order. The retention
  /// policy lives in XprsIngest and the only honest way to test it is to watch
  /// what actually arrives here.
  void Function(XprsPacket p)? debugOnAdmit;

  void admit(
    XprsPacket p, {
    required String bearer,
    int rssi = 0,
    bool own = false,
    int? nowMs,
    /// Which shelf, when the caller has already decided (the ingest funnel
    /// always has). Omitted, our own traffic is ours and anything else is a
    /// stranger's — the safe reading for a direct caller.
    Tier? tier,
  }) {
    debugOnAdmit?.call(p);
    if (_db == null) return;
    if (kXprsNeverArchived.contains(p.type) || xprsIsSealedCommand(p)) return;
    if ((p['f'] ?? '').trim().isEmpty) return;
    if (p.has('edit')) {
      _corrections = null;
      _edits++;
    }
    if (p.has('n')) {
      _partsOf.add(_postOf(p));
      if (_partsOf.length > _partsOfMost) _partsOf.remove(_partsOf.first);
    }
    // While the thread has a batch (the once-only index build is seconds),
    // more is held rather than dropped.
    if (_pending.length >= (_handing != null ? _pendingMax * 8 : _pendingMax)) {
      _pending.removeAt(0);
      dropped++;
    }
    _pending.add(_Pending(p, bearer, rssi, own,
        nowMs ?? DateTime.now().millisecondsSinceEpoch,
        tier ?? (own ? Tier.self : Tier.stranger)));
    _armFlush();
    // In slices too: a full queue on a busy channel is exactly when one
    // long write hurts most. But a burst admitted in one turn of the event
    // loop (a replay, an import) gives the slices no turn to run in, and
    // the queue would overflow and drop: past [_flushNowAt] it is written
    // at once, whole, as it always was. Losing packets is worse than a
    // pause.
    if (_writer != null) {
      // The thread takes everything at once, so a burst is never written
      // here: past [_flushEarlyAt] it is handed over without waiting for
      // the timer.
      if (_pending.length >= _flushEarlyAt) unawaited(flushInSlices());
      return;
    }
    if (_pending.length >= _flushNowAt) {
      flush();
    } else if (_pending.length >= _flushEarlyAt) {
      unawaited(flushInSlices());
    }
  }

  /// Write the pending batch, verify signatures, prune. Public so tests and
  /// close() can force it; otherwise the 20 s timer calls it.
  /// A row that is now ACTUALLY in the table: the sender's base callsign and
  /// the packet's `ts:`.
  ///
  /// Fired here rather than at [admit], which only queues. The catch-up sweep
  /// advances a watermark on this, and firing it at admit time advanced it past
  /// packets the flush then dropped — a forged signature is discarded a few
  /// lines below — so the sweep believed it held history it had never stored,
  /// and stopped asking for it.
  void Function(String fromBase, int? tsMs)? onStored;

  /// A packet filed for the first time (not a copy heard again), with its
  /// section 5 identifier and signature verdict, after the transaction that
  /// wrote it. What a groups index counts (12.9.7).
  void Function(XprsPacket p, String id, XprsSigState sig)? onFiled;

  /// After the [onFiled] calls of one flush: a listener batches its writes.
  void Function()? onFiledDone;

  /// The periodic write, a few packets at a time with the event loop given
  /// a turn between them.
  ///
  /// It used to be one [flush] of everything heard in twenty seconds: forty
  /// to a hundred packets in one transaction on the isolate that also draws
  /// the screen and reads the touches. Measured, 2026-11-22: 0.4 to 1.8 s
  /// for sixty rows on a Raspberry Pi 4, and on a phone the log went silent
  /// for two to five seconds at :10, :30 and :50 of every minute, the menu
  /// that was tapped then did not open, and Android offered to close the
  /// app (performance.md 8.1, 8.7). The same rows now go in slices of
  /// [flushSlice]; what a caller needs written NOW still calls [flush].
  ///
  /// The size of a slice follows what the last one cost: every slice is a
  /// commit, and a commit is a generation appended to the file (see "Stores
  /// on zx"), so a machine that writes sixty rows in a tenth of a second is
  /// not made to commit ten times.
  static const int flushSlice = 6;
  static const int flushSliceMax = 48;
  int _sliceRows = flushSlice;
  bool _slicing = false;

  /// Slices written by the periodic flush, for the diagnostic line.
  static int slices = 0;

  Future<void> flushInSlices() async {
    final w = _writer;
    if (w != null) {
      if (w.alive) return _handOver();
      _writerGone('ended');
    }
    if (_slicing) return;
    _slicing = true;
    try {
      if (_pending.isEmpty) {
        flush();
        return;
      }
      final sw = Stopwatch();
      while (_db != null && _pending.isNotEmpty) {
        // The signatures of this slice, checked on the crypto worker first:
        // on a phone a first check is tens of milliseconds of pure-Dart
        // curve arithmetic each, and that, more than the rows, was the
        // freeze. What the worker sheds is checked inline, as before.
        final n = _sliceRows < _pending.length ? _sliceRows : _pending.length;
        await Future.wait([
          for (final e in _pending.take(n))
            if (e.p.has('sig'))
              xprsWarmVerdict(e.p, keyResolver?.call(_base(e.p['f'] ?? ''))),
        ]);
        if (_db == null) break;
        sw
          ..reset()
          ..start();
        final rows = _pending.length;
        _laps = <String>[];
        flush(max: _sliceRows);
        slices++;
        final ms = sw.elapsedMilliseconds;
        // A slice that is felt names where it went (performance.md 8.26:
        // "so the next one names itself"). Silent otherwise.
        if (ms >= 250) {
          LogService.instance.add('perf: archive flush took ${ms}ms '
              '(rows=${rows - _pending.length} ${_laps!.join(' ')})');
        }
        _laps = null;
        if (ms < 50 && _sliceRows < flushSliceMax) {
          _sliceRows *= 2;
        } else if (ms > 120 && _sliceRows > 3) {
          _sliceRows = (_sliceRows ~/ 2).clamp(3, flushSliceMax);
        }
        await Future<void>.delayed(const Duration(milliseconds: 40));
      }
    } finally {
      _slicing = false;
    }
  }

  /// The steps of one [flush], timed only while [flushInSlices] asks.
  List<String>? _laps;

  void flush({int? nowMs, int? max}) {
    final laps = _laps;
    final lapSw = laps == null ? null : (Stopwatch()..start());
    void lap(String what) {
      if (laps == null || lapSw == null) return;
      final ms = lapSw.elapsedMilliseconds;
      if (ms >= 50) laps.add('$what=${ms}ms');
      lapSw.reset();
    }

    final db = _db;
    // Housekeeping belongs to whoever writes the rows: the writer thread
    // runs it once a batch ([writeBatch]); this isolate only when there is
    // no such thread.
    final prunesHere = !_isWriter && !(_writer?.alive ?? false);
    if (db == null || _pending.isEmpty) {
      if (db != null && prunesHere) _prune(db, nowMs: nowMs);
      return;
    }
    final take = max != null && max > 0 && max < _pending.length;
    final batch = take ? _pending.sublist(0, max) : List.of(_pending);
    // Collected during the write and fired after the transaction, so a hook
    // that throws cannot leave the batch half-committed.
    final stored = <MapEntry<String, int?>>[];
    final filed = <(XprsPacket, String, XprsSigState)>[];
    /// Senders whose identity rows need collapsing after this batch.
    final identities = <String>{};
    /// Stations followed by callsign whose presence rows need capping.
    final capped = <String>{};
    // (station, type) of strangers' presence kept for a followed kind.
    final kindCapped = <(String, String)>{};
    if (take) {
      _pending.removeRange(0, batch.length);
    } else {
      _pending.clear();
    }
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final newest = <String, int>{};
    final said = <String, int>{};
    final carried = <String, ({String net, int pts, bool sim})>{};
    final brought = <(String, String), int>{};
    try {
      db.execute('BEGIN');
      lap('begin'); // the wait for the writer lock, when somebody holds it
      final oldTier = db.prepare('SELECT tier FROM packets WHERE id = ?');
      final sameId =
          db.prepare('SELECT fromc, pts, tier FROM packets WHERE id = ?');
      final ins = db.prepare('''
        INSERT INTO packets(id,ts,pts,type,fromc,toc,bearer,rssi,mine,own,
                            sig,viac,heard,last,tier,wire)
        VALUES(?,?,?,?,?,?,?,?,?,?,?,?,1,?,?,?)
        ON CONFLICT(id) DO UPDATE SET
          heard = heard + 1,
          last  = excluded.last,
          rssi  = excluded.rssi,
          mine  = MAX(mine, excluded.mine),
          own   = MAX(own, excluded.own),
          wire  = CASE WHEN excluded.viac < viac
                       THEN excluded.wire ELSE wire END,
          -- The best shelf wins: hearing a stranger's copy of a followed
          -- station's packet must never demote the row we already keep.
          tier  = MIN(tier, excluded.tier),
          viac  = MIN(viac, excluded.viac)
        RETURNING heard, tier, length(wire) b''');
      final tomb = db.prepare(
          'INSERT OR IGNORE INTO withdrawn(id,fromc,ts) VALUES(?,?,?)');
      final hears = db.prepare(_heardBySet);
      final rooms = db.prepare(_roomOfSet);
      final late_ = db.prepare(_lateSet);
      // Where the rows' time goes, kept only while a slice is being timed:
      // the check of the signature, the withdrawn lookups, the row itself,
      // and the one row that cost the most (its type, never its words).
      final rowSw = laps == null ? null : (Stopwatch()..start());
      var usSig = 0, usGone = 0, usRow = 0, usWorst = 0, usMark = 0;
      var worstType = '';
      int rowLap() {
        if (rowSw == null) return 0;
        final now = rowSw.elapsedMicroseconds;
        final d = now - usMark;
        usMark = now;
        return d;
      }

      try {
        for (final e in batch) {
          final p = e.p;
          final usStart = rowSw?.elapsedMicroseconds ?? 0;
          rowLap();
          // Signature state, off the hot path. A forged packet is somebody
          // else's words under a callsign, and a spool that replays it later
          // repeats the lie — dropped, same policy as the courier.
          var sig = XprsSigState.unsigned;
          if (p.has('sig')) {
            // A part carries the signature of the whole it belongs to (9.1.1:
            // "a partial set proves nothing"): it is neither verified nor
            // forged until whoever reads the set joins it, so the archive
            // keeps it as unverified rather than dropping the last part of
            // every long post as a forgery.
            sig = p.has('n')
                ? XprsSigState.unverified
                : xprsVerify(p, keyResolver?.call(_base(p['f'] ?? '')));
          }
          // Report before acting on it: a forged packet is dropped from the
          // spool, and if the verdict went with it nothing would ever be able
          // to say that a callsign had been used to sign something it could
          // not have signed.
          try {
            onVerdict?.call(_base(p['f'] ?? ''), sig);
          } catch (_) {
            // A view that throws must not cost the spool its flush.
          }
          usSig += rowLap();
          if (sig == XprsSigState.forged) {
            forged++;
            continue;
          }
          final fromc = _base(p['f'] ?? '');
          final toc = _base(p['d'] ?? '');
          // A verified withdrawal destroys the text it names (7.8.2); the
          // withdrawal itself is stored like any packet below.
          if (sig == XprsSigState.verified) {
            _purgeWithdrawn(db, tomb, p, fromc, e.nowMs);
          }
          // The words of something already withdrawn do not come back.
          if (_isWithdrawn(db, p, fromc)) continue;
          usGone += rowLap();
          stored.add(MapEntry(fromc, xprsParseTs(p['ts'])));
          final id = xprsIdentifier(p);
          // Six characters of hash name a packet among one author's (5),
          // not among every row of a large archive: on n5 (1.3 GB) a group
          // rename met somebody's old `cmd:history` under the same id, the
          // upsert kept the old row, and the rename was gone after a
          // restart (2026-12-22). Another author or another second under
          // the same id is another packet: the better shelf keeps the id,
          // then the newer.
          final pts = xprsParseTs(p['ts']) ?? e.nowMs;
          final had = sameId.select([id]).firstOrNull;
          if (had != null &&
              (had['fromc'] != fromc || (had['pts'] as num).toInt() != pts)) {
            idCollisions++;
            final hadTier = (had['tier'] as num).toInt();
            if (hadTier < e.tier.index ||
                (hadTier == e.tier.index && (had['pts'] as num).toInt() > pts)) {
              continue;
            }
            _delete(db, 'DELETE FROM packets WHERE id = ?', [id]);
          }
          final toWire = (p['d'] ?? '').trim().isEmpty ? '' : toc;
          // A higher shelf may lift an existing row (tier = MIN): know where
          // it stood, so its count moves. Only a mine or followed copy can.
          final before = e.tier.index < 2
              ? (oldTier.select([id]).firstOrNull?['tier'] as int?)
              : null;
          final res = ins.select([
            id,
            e.nowMs,
            xprsParseTs(p['ts']) ?? e.nowMs,
            p.type,
            fromc,
            toWire,
            e.bearer,
            e.rssi,
            (!e.own && toc.isNotEmpty && toc == _selfBase) ? 1 : 0,
            e.own ? 1 : 0,
            sig.index,
            xprsVia(p).length,
            e.nowMs,
            e.tier.index,
            p.encode(),
          ]).first;
          final tierNow = res['tier'] as int;
          final bytes = (res['b'] as num).toInt();
          if (res['heard'] == 1 && p.type == 'observation') {
            final pts = xprsParseTs(p['ts']) ?? e.nowMs;
            for (final c in _heardIn(p)) {
              hears.execute([c, fromc, pts, id]);
            }
          }
          // The room of a talk row sent to nobody, kept as it is filed.
          if (res['heard'] == 1 &&
              toWire.isEmpty &&
              kXprsTalk.contains(p.type)) {
            rooms.execute([id, _roomOf(p), p.type, pts]);
          }
          if (res['heard'] == 1 &&
              e.nowMs - pts > lateAfter.inMilliseconds &&
              lateKinds.contains(p.type)) {
            late_.execute([id, p.type, e.nowMs, pts]);
          }
          if (_isWriter) {
            _notes
              ..add(p.type)
              ..add(_roomOf(p))
              ..add(id)
              ..add(toWire);
          } else {
            _roomsNote(p.type, _roomOf(p), id, toWire);
          }
          if (res['heard'] == 1) {
            _bump(p.type, toWire, tierNow, 1, bytes);
            if (onFiled != null) filed.add((p, id, sig));
          } else if (before != null && before != tierNow) {
            _bump(p.type, toWire, before, -1, -bytes);
            _bump(p.type, toWire, tierNow, 1, bytes);
          }
          if (fromc.isNotEmpty) {
            final t = xprsParseTs(p['ts']) ?? e.nowMs;
            if ((newest[fromc] ?? -1) < t) newest[fromc] = t;
            if (p.type != 'identity' && (said[fromc] ?? -1) < t) {
              said[fromc] = t;
            }
            // Brought in by a gateway under a callsign that does not name
            // its network: remembered, so that a count can tell an APRS
            // station from an XPRS one.
            final named = xprsNetworkOf(fromc);
            var foreign = named != null && named != 'email';
            if (named == null) {
              final o = XprsOrigin.of(p);
              if (o.isForeign && (carried[fromc]?.pts ?? -1) < t) {
                carried[fromc] = (net: o.network, pts: t, sim: o.simulated);
              }
              foreign = o.isForeign;
            }
            // The gateway that brought them in, for the graph.
            if (foreign) {
              final by = _gatewayOf(p);
              if (by != null && (brought[(fromc, by)] ?? -1) < t) {
                brought[(fromc, by)] = t;
              }
            }
          }
          admitted++;
          if (p.type == 'identity') identities.add(fromc);
          if (e.tier == Tier.followed &&
              xprsIsPresenceType(p.type) &&
              followedStations.contains(fromc)) {
            capped.add(fromc);
          }
          if (e.tier == Tier.stranger &&
              fromc.isNotEmpty &&
              xprsIsPresenceType(p.type) &&
              (followedKinds.contains(p.type) ||
                  xprsIsArchiverObservation(p))) {
            kindCapped.add((fromc, p.type));
          }
          usRow += rowLap();
          if (rowSw != null) {
            final cost = rowSw.elapsedMicroseconds - usStart;
            if (cost > usWorst) {
              usWorst = cost;
              worstType = p.type;
            }
          }
        }
      } finally {
        ins.dispose();
        tomb.dispose();
        hears.dispose();
        rooms.dispose();
        late_.dispose();
        oldTier.dispose();
        sameId.dispose();
      }
      if (laps != null && lapSw != null && lapSw.elapsedMilliseconds >= 50) {
        laps.add('write=${lapSw.elapsedMilliseconds}ms'
            '[sig=${usSig ~/ 1000} gone=${usGone ~/ 1000} row=${usRow ~/ 1000} '
            'worst=$worstType:${usWorst ~/ 1000}]');
        lapSw.reset();
      } else {
        lap('write');
      }
      for (final c in identities) {
        _collapseIdentities(db, c);
        _refreshName(db, c);
      }
      for (final c in capped) {
        _capFollowedPresence(db, c);
      }
      for (final (c, t) in kindCapped) {
        if (t == 'service') {
          _collapseServices(db, c);
        } else {
          _capKindPresence(db, c, t);
        }
      }
      newest.forEach((c, t) => db.execute(
          'INSERT INTO newest(fromc, pts) VALUES(?, ?) '
          'ON CONFLICT(fromc) DO UPDATE SET pts = MAX(pts, excluded.pts)',
          [c, t]));
      said.forEach((c, t) => db.execute(
          'INSERT INTO said(fromc, pts) VALUES(?, ?) '
          'ON CONFLICT(fromc) DO UPDATE SET pts = MAX(pts, excluded.pts)',
          [c, t]));
      carried.forEach((c, o) => db.execute(
          'INSERT INTO carried(fromc, net, pts, sim) VALUES(?, ?, ?, ?) '
          'ON CONFLICT(fromc) DO UPDATE SET net = excluded.net, '
          'pts = excluded.pts, sim = excluded.sim WHERE excluded.pts >= pts',
          [c, o.net, o.pts, o.sim ? 1 : 0]));
      if (brought.isNotEmpty) {
        brought.forEach((k, t) => db.execute(_broughtSet, [k.$1, k.$2, t]));
        // A gateway that stopped hearing a node is no way to it: a week.
        db.execute('DELETE FROM brought WHERE pts < ?', [now - 7 * 86400000]);
      }
      lap('tidy');
      _saveCounts(db);
      db.execute('COMMIT');
      lap('commit');
      if (identities.isNotEmpty) {
        if (_isWriter) {
          _namesChanged = true;
        } else {
          CoreState.instance.changed(CoreState.names);
        }
      }
    } catch (e) {
      try {
        db.execute('ROLLBACK');
      } catch (_) {}
      // The rolled-back rows moved the counters in memory: read them back.
      _loadCounts(db);
      LogService.instance.add('XPRS archive: flush failed: $e');
    }
    if (prunesHere) _prune(db, nowMs: now);
    lap('prune');
    // The archive's counters moved, and its dashboard is somebody's screen.
    // Once per flush rather than once per row: a backlog drain writes hundreds
    // in one transaction, and the reader re-reads the whole status anyway.
    if (stored.isNotEmpty) CoreState.instance.changed(CoreState.archive);

    // Only now, and only for rows the transaction actually wrote.
    final hook = onFiled;
    if (hook != null) {
      for (final f in filed) {
        try {
          hook(f.$1, f.$2, f.$3);
        } catch (_) {
          // A count that throws must not cost the spool its flush.
        }
      }
      if (filed.isNotEmpty) {
        try {
          onFiledDone?.call();
        } catch (_) {}
      }
    }
    lap('filed');
    final notify = onStored;
    if (notify != null) {
      for (final e in stored) {
        try {
          notify(e.key, e.value);
        } catch (_) {
          // A watermark that throws must not cost the spool its flush.
        }
      }
    }
    lap('stored');
  }

  // ── The writer thread ────────────────────────────────────────────────────

  /// Hand what was admitted to the writer thread, and apply what it did.
  /// One batch at a time: a second call while one is out waits for it.
  Future<void> _handOver() {
    final running = _handing;
    if (running != null) return running;
    final f = _handOverNow().whenComplete(() => _handing = null);
    _handing = f;
    return f;
  }

  static bool _derived(String f) =>
      f.length >= 2 &&
      (f.codeUnitAt(0) | 0x20) == 0x78 /* x */ &&
      f.codeUnitAt(1) >= 0x31 &&
      f.codeUnitAt(1) <= 0x35;

  Future<void> _handOverNow() async {
    final w = _writer;
    if (w == null || _db == null) return;
    final gen = _gen;
    final batch = List.of(_pending);
    _pending.clear();
    _handed = batch;
    final ops = <List<Object?>>[
      ..._ops,
      for (final e in _touched.entries) ['touch', e.key, e.value],
    ];
    _ops.clear();
    _touched.clear();
    // Everything the thread needs, as data: the wires, and the keys this
    // isolate holds for their authors (a map lookup each, done here because
    // the key store lives here).
    final rows = <Object>[];
    final keys = <String, Uint8List>{..._opKeys};
    _opKeys.clear();
    final alts = <String, List<Uint8List>>{};
    final asked = <String>{};
    for (final e in batch) {
      rows
        ..add(e.p.encode())
        ..add(e.bearer)
        ..add(e.rssi)
        ..add(e.own)
        ..add(e.nowMs)
        ..add(e.tier.index);
      if (!e.p.has('sig')) continue;
      final f = e.p['f'] ?? '';
      if (!asked.add(f)) continue;
      final base = _base(f);
      final k = keyResolver?.call(base);
      if (k != null) keys[base] = k;
      // An issued callsign is held by lease (xprs_sig.dart): its holder's key.
      if (!_derived(f)) {
        final a = xprsAlternateKeys?.call(f);
        if (a != null && a.isNotEmpty) alts[f] = a;
      }
    }
    final reply = await w.write({
      'rows': rows,
      'ops': ops,
      'keys': keys,
      'alts': alts,
      'self': selfCallsign,
      'aka': selfAlsoKnownAs.toList(),
      'fstations': followedStations.toList(),
      'fkinds': followedKinds.toList(),
      'fgroups': followedGroups.toList(),
      'maxBytes': maxBytes,
      'maxGroupBytes': maxGroupBytes,
      'maxAgeDays': maxAgeDays,
    });
    _handed = const [];
    if (gen != _gen) return; // closed meanwhile: not this store's news
    if (reply == null) {
      // The thread is gone: the rows come back and are written here.
      _pending.insertAll(0, batch);
      while (_pending.length > _pendingMax) {
        _pending.removeAt(0);
        dropped++;
      }
      _writerGone('ended with a batch in hand');
      for (final op in ops) {
        _runOp(op);
      }
      return;
    }
    final err = reply['error'];
    if (err != null) {
      dropped += batch.length;
      LogService.instance.add('XPRS archive: writer thread refused a batch: $err');
      return;
    }
    _apply(reply);
    // More arrived while it wrote: on, without waiting for the timer.
    if (_pending.length >= _flushEarlyAt) {
      unawaited(Future<void>(() => flushInSlices()));
    } else if (_ops.isNotEmpty) {
      _handSoon();
    }
  }

  void _writerGone(String why) {
    if (_writer == null) return;
    _writer = null;
    LogService.instance
        .add('XPRS archive: writer thread $why; writing on this isolate');
  }

  /// What the writer thread did, made true here: counters, caches, hooks.
  /// Each is a map update; nothing here reads or writes the store.
  void _apply(Map<String, Object?> r) {
    final db = _db;
    if (db == null) return;
    admitted += r['admitted'] as int? ?? 0;
    forged += r['forged'] as int? ?? 0;
    groupPruned += r['groupPruned'] as int? ?? 0;
    writerBatches++;
    writerRows += r['rows'] as int? ?? 0;
    final ms = r['ms'] as int? ?? 0;
    writerMs += ms;
    final slowest = r['slowest'] as int? ?? 0;
    if (slowest > writerSlowest) writerSlowest = slowest;
    for (final l in (r['logs'] as List? ?? const [])) {
      LogService.instance.add('$l');
    }
    final verdicts = r['verdicts'] as List? ?? const [];
    final onV = onVerdict;
    if (onV != null) {
      for (var i = 0; i + 1 < verdicts.length; i += 2) {
        try {
          onV(verdicts[i] as String, XprsSigState.values[verdicts[i + 1] as int]);
        } catch (_) {}
      }
    }
    // The counters as the writer saved them: reading them here opened the
    // catalog anew after each of its commits (60 ms, TANK2, 2027-01-02).
    final counts = r['counts'] as Map?;
    if (counts != null) {
      _counts
        ..clear()
        ..addAll({
          for (final e in counts.entries)
            '${e.key}': (e.value as List).cast<int>().toList(),
        });
    }
    (r['held'] as Map? ?? const {}).forEach((toc, n) {
      final h = _held[toc];
      if (h != null) {
        final v = h + (n as int);
        _held[toc as String] = v < 0 ? 0 : v;
      }
    });
    if (_rooms.isNotEmpty || _warming.isNotEmpty) {
      (r['gone'] as Map? ?? const {}).forEach((g, ids) {
        final s = '$g';
        final cut = s.indexOf('|');
        final type = s.substring(0, cut), toc = s.substring(cut + 1);
        _dropRooms(type, toc, (ids as List?)?.cast<String>().toSet());
      });
    }
    final notes = r['notes'] as List? ?? const [];
    for (var i = 0; i + 3 < notes.length; i += 4) {
      _roomsNote(notes[i] as String, notes[i + 1] as String,
          notes[i + 2] as String, notes[i + 3] as String);
    }
    if (r['names'] == true) CoreState.instance.changed(CoreState.names);
    if (r['typeIndex'] == true) _typeIndex = true;
    if (r['callTypeIndex'] == true) _callTypeIndex = true;
    if (r['heardBy'] == true) _heardBy = true;
    if (r['roomOf'] == true) _roomList = true;
    final stored = r['stored'] as List? ?? const [];
    if (stored.isNotEmpty) CoreState.instance.changed(CoreState.archive);
    final hook = onFiled;
    final filed = r['filed'] as List? ?? const [];
    if (hook != null && filed.isNotEmpty) {
      for (var i = 0; i + 2 < filed.length; i += 3) {
        final p = XprsPacket.parse(filed[i] as String);
        if (p == null) continue;
        try {
          hook(p, filed[i + 1] as String, XprsSigState.values[filed[i + 2] as int]);
        } catch (_) {}
      }
      try {
        onFiledDone?.call();
      } catch (_) {}
    }
    final notify = onStored;
    if (notify != null) {
      for (var i = 0; i + 1 < stored.length; i += 2) {
        try {
          notify(stored[i] as String, stored[i + 1] as int?);
        } catch (_) {}
      }
    }
  }

  /// Written now, wherever this station writes: for a caller that reads
  /// the rows straight after (a post of its own, an act just aired).
  Future<void> flushNow() async {
    if (_writer?.alive ?? false) {
      final running = _handing;
      if (running != null) await running;
      await _handOver();
    }
    if (_pending.isNotEmpty && !(_writer?.alive ?? false)) flush();
  }

  /// For a reader about to answer from the store (a history request): what
  /// was admitted is sent to be written, and this returns at once. With a
  /// writer thread the answer covers what is already written, and what was
  /// heard in the last seconds goes with the next ask; without one (the
  /// web, tests) it is written here first, as before.
  ///
  /// It was a synchronous [flush] in the history server, on every request
  /// any station made: with the thread running it wrote twenty seconds of
  /// rows on the main isolate AND waited for the thread's lock, and the
  /// requests came on the asking station's own twenty-second clock. That
  /// was the C61's 1.9 s every twenty seconds through 1.14.0-beta.6.
  void flushBeforeRead({int? nowMs}) {
    if (_writer?.alive ?? false) {
      if (_pending.isNotEmpty) _handSoon();
      return;
    }
    flush(nowMs: nowMs);
  }

  /// The least time between two batches somebody's question sends off, in ms.
  /// A batch is a commit or several, and each writes a page of every index it
  /// touches again, about 270 KB for a handful of rows. A public archive is
  /// asked more than once a second: one batch for each question was 500 MB an
  /// hour for 5,000 new rows, and the whole file rewritten every two hours to
  /// take that back (performance.md 8.46).
  static int handGapMs = 5000;
  int _handedAtMs = 0;
  Timer? _handLater;

  /// Send what waits to the writer thread: now, when the last time is long
  /// enough ago, else once it is.
  void _handSoon() {
    if (_handLater != null) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final wait = handGapMs - (now - _handedAtMs);
    if (wait <= 0 || wait > handGapMs) {
      _handedAtMs = now;
      unawaited(flushInSlices());
      return;
    }
    _handLater = Timer(Duration(milliseconds: wait), () {
      _handLater = null;
      if (_pending.isEmpty && _ops.isEmpty) return;
      _handedAtMs = DateTime.now().millisecondsSinceEpoch;
      unawaited(flushInSlices());
    });
  }

  /// The wire of a packet admitted but not yet written (here, or with the
  /// writer thread), by its section 5 identifier.
  String? pendingWire(String id) {
    final key = id.trim().toLowerCase();
    if (key.isEmpty) return null;
    for (final list in [_pending, _handed]) {
      for (final e in list) {
        if (xprsIdentifier(e.p) == key) return e.p.encode();
      }
    }
    return null;
  }

  /// Queue a write for the writer thread and send it soon. The main isolate
  /// never writes the file while the thread does: zx makes a second writer
  /// WAIT for the lock, and that wait is a sleep on the isolate that draws
  /// (measured on the C61 with 1.14.0-beta.5: 1.9 s every twenty seconds,
  /// each heard `t:mailbox` waiting out the thread's transaction).
  void _op(List<Object?> op) {
    _ops.add(op);
    if (_handing != null) return; // the batch out now sends it when back
    unawaited(Future<void>(_handSoon));
  }

  /// One queued write, wherever it runs: on the writer thread, or here when
  /// there is no thread (then the methods below write directly).
  void _runOp(List<Object?> op) {
    try {
      switch (op[0]) {
        case 'decl':
          final p = XprsPacket.parse(op[1] as String);
          if (p != null) recordMailboxDecl(p, nowMs: op[2] as int?);
        case 'served':
          noteServed(op[1] as String, nowMs: op[2] as int?);
        case 'touch':
          _db?.execute('UPDATE served_visitors SET last=? WHERE call=?',
              [op[2], op[1]]);
        case 'unserved':
          forgetServed(op[1] as String);
        case 'retier':
          retier(
              promoted: {...(op[1] as List).cast<String>()},
              demoted: {...(op[2] as List).cast<String>()});
        case 'forgetGroup':
          forgetGroup(op[1] as String);
        case 'purge':
          purgeModerated(op[1] as String, op[2] as String);
        case 'purgePublic':
          purgePublic(op[1] as String);
        case 'clearStrangers':
          _clearStrangersNow();
        case 'forgetDepositor':
          _forgetDepositorNow(op[1] as String,
              alsoProtected: op.length > 2 && op[2] == true);
        case 'typeIndex':
          // Only the thread builds it; were the thread gone, the next start
          // asks again rather than this isolate taking the seconds.
          final db = _db;
          if (!_isWriter || db == null) return;
          final sw = Stopwatch()..start();
          db.execute(_typeIndexSql);
          _typeIndexBuilt = true;
          LogService.instance.add('XPRS archive: index by type built once, '
              'in ${sw.elapsedMilliseconds} ms');
        case 'callTypeIndex':
          final db = _db;
          if (!_isWriter || db == null) return;
          final sw = Stopwatch()..start();
          _callTypeIndexSql.forEach(db.execute);
          _callTypeIndexBuilt = true;
          LogService.instance.add('XPRS archive: indexes by callsign and type '
              'built once, in ${sw.elapsedMilliseconds} ms');
        case 'heardBy':
          final db = _db;
          if (!_isWriter || db == null) return;
          final sw = Stopwatch()..start();
          final n = _fillHeardBy(db);
          _heardByBuilt = true;
          LogService.instance.add('XPRS archive: who each observation hears, '
              '$n of them, listed once in ${sw.elapsedMilliseconds} ms');
        case 'roomOf':
          final db = _db;
          if (!_isWriter || db == null) return;
          final sw = Stopwatch()..start();
          final n = _fillRoomOf(db);
          _roomListBuilt = true;
          LogService.instance.add('XPRS archive: the room of each message, '
              '$n of them, listed once in ${sw.elapsedMilliseconds} ms');
        case 'roomGone':
          // Lines whose packet is gone (a room ask met them): by key.
          final db = _db;
          if (db == null) return;
          final ids = (op[1] as List).cast<String>();
          db.transaction(() {
            for (final id in ids) {
              db.execute('DELETE FROM room_of WHERE id = ?', [id]);
            }
          });
      }
    } catch (e) {
      LogService.instance.add('XPRS archive: ${op[0]} failed: $e');
    }
  }

  /// Rows written per transaction on the writer thread: the file lock is
  /// held for one of these, so this isolate's own occasional writes never
  /// wait long for it.
  static const int writerSlice = 32;

  /// Open the store as the writer thread's archive. The schema is the main
  /// isolate's work ([init]); this only writes rows into it. Null, or why
  /// not.
  String? openWriter(String path, String? secret) {
    _isWriter = true;
    try {
      final db = openStoreDbWithSecret(path, secret, autoCompact: false);
      _db = db;
      _loadCounts(db);
      _prunedThisSession = false;
      return null;
    } catch (e) {
      _db = null;
      return 'open failed: $e';
    }
  }

  /// Open the store as the reading thread's archive: nothing is written here.
  void openReader(String path, String? secret) {
    _isReader = true;
    _db = openStoreDbWithSecret(path, secret, autoCompact: false);
  }

  /// One batch, on the writer thread: everything [flush] does, a slice of
  /// [writerSlice] rows per transaction with each slice's signatures checked
  /// before its transaction begins, then the housekeeping once. Returns
  /// what the main isolate needs to make true on its side ([_apply]).
  Map<String, Object?> writeBatch(Map<String, Object?> b) {
    final db = _db;
    if (db == null) return {'error': 'closed'};
    final sw = Stopwatch()..start();
    selfCallsign = b['self'] as String? ?? '';
    selfAlsoKnownAs = {...(b['aka'] as List? ?? const []).cast<String>()};
    followedStations = {...(b['fstations'] as List? ?? const []).cast<String>()};
    followedKinds = {...(b['fkinds'] as List? ?? const []).cast<String>()};
    followedGroups = {...(b['fgroups'] as List? ?? const []).cast<String>()};
    maxBytes = b['maxBytes'] as int? ?? maxBytes;
    maxGroupBytes = b['maxGroupBytes'] as int? ?? maxGroupBytes;
    maxAgeDays = b['maxAgeDays'] as int? ?? maxAgeDays;
    final keys = (b['keys'] as Map? ?? const {}).cast<String, Uint8List>();
    final alts = <String, List<Uint8List>>{
      for (final e in (b['alts'] as Map? ?? const {}).entries)
        e.key as String: (e.value as List).cast<Uint8List>(),
    };
    keyResolver = (c) => keys[c];
    xprsAlternateKeys = alts.isEmpty ? null : (c) => alts[c] ?? const [];
    final verdicts = <Object>[];
    onVerdict = (c, s) => verdicts
      ..add(c)
      ..add(s.index);
    final filed = <Object>[];
    onFiled = (p, id, s) => filed
      ..add(p.encode())
      ..add(id)
      ..add(s.index);
    onFiledDone = null;
    final stored = <Object?>[];
    onStored = (f, t) => stored
      ..add(f)
      ..add(t);
    _notes = [];
    _gone = {};
    _heldDelta = {};
    _namesChanged = false;
    final logs = <String>[];
    final log = LogService.instance;
    final before = log.onLine;
    log.onLine = logs.add;
    final a0 = admitted, f0 = forged, g0 = groupPruned;
    final rows = b['rows'] as List? ?? const [];
    for (var i = 0; i + 5 < rows.length; i += 6) {
      final p = XprsPacket.parse(rows[i] as String);
      if (p == null) continue;
      _pending.add(_Pending(p, rows[i + 1] as String, rows[i + 2] as int,
          rows[i + 3] as bool, rows[i + 4] as int, Tier.values[rows[i + 5] as int]));
    }
    final n = _pending.length;
    var slowest = 0;
    try {
      while (_db != null && _pending.isNotEmpty) {
        final t = sw.elapsedMilliseconds;
        // The curve work outside the transaction: inside it, the file lock
        // would be held for it. The verdicts are remembered (xprs_sig), so
        // the write below looks them up.
        for (final e in _pending.take(writerSlice)) {
          if (e.p.has('sig') && !e.p.has('n')) {
            xprsVerify(e.p, keyResolver?.call(_base(e.p['f'] ?? '')));
          }
        }
        flush(max: writerSlice);
        final d = sw.elapsedMilliseconds - t;
        if (d > slowest) slowest = d;
      }
      // After the rows, as the main isolate would have: forgetting a group
      // deletes what was queued for it too.
      for (final op in (b['ops'] as List? ?? const [])) {
        _runOp((op as List).cast<Object?>());
      }
      final t = sw.elapsedMilliseconds;
      _prune(db);
      final d = sw.elapsedMilliseconds - t;
      if (d > slowest) slowest = d;
    } finally {
      log.onLine = before;
    }
    return {
      'rows': n,
      if (_countsSaved)
        'counts': {for (final e in _counts.entries) e.key: [...e.value]},
      'admitted': admitted - a0,
      'forged': forged - f0,
      'groupPruned': groupPruned - g0,
      'verdicts': verdicts,
      'filed': filed,
      'stored': stored,
      'notes': _notes,
      'gone': _gone,
      'held': _heldDelta,
      'names': _namesChanged,
      'typeIndex': _typeIndexBuilt,
      'callTypeIndex': _callTypeIndexBuilt,
      'heardBy': _heardByBuilt,
      'roomOf': _roomListBuilt,
      'logs': logs,
      'ms': sw.elapsedMilliseconds,
      'slowest': slowest,
    };
  }

  /// The types 7.8.1 lets an author correct and 7.8.2 lets an author withdraw.
  static const Set<String> _withdrawable = {
    'message', 'status', 'info', 'warning', 'offer', 'need', 'event', 'place',
    'passage', 'blog',
  };

  static final RegExp _idRe = RegExp(r'^[0-9a-f]{6}$');

  /// Drop the original and every edit of it that [p] (a verified withdrawal)
  /// names, and remember the identifiers. Only the author's own rows: the
  /// delete is keyed on the signer's `fromc`, so a withdrawal can never reach
  /// somebody else's packet.
  void _purgeWithdrawn(ZxSqlDb db, ZxSqlDbStatement tomb, XprsPacket p,
      String fromc, int nowMs) {
    final kind = (p['remove'] ?? '').trim().toLowerCase();
    if (kind.isEmpty || !_withdrawable.contains(kind)) return;
    final target = (p['r'] ?? '').trim().toLowerCase();
    if (!_idRe.hasMatch(target) || fromc.isEmpty) return;
    tomb.execute([target, fromc, nowMs]);
    final edits = db.select(
        'SELECT id FROM packets WHERE fromc = ? '
        "AND (wire LIKE '% edit:' || ? || ' %' OR wire LIKE '% edit:' || ?)",
        [fromc, target, target]);
    // A long post is held as its parts (7.6), each with an identifier of its
    // own, and maybe as the joined packet too. Deleting only the row named
    // left the parts behind: the words survived on every archive holding
    // them, and a reader rebuilt the withdrawn post from them.
    final pieces = _piecesOf(db, fromc, target);
    for (final id in [for (final r in edits) r['id'] as String, ...pieces]) {
      tomb.execute([id, fromc, nowMs]);
    }
    _delete(db, 'DELETE FROM packets WHERE fromc = ? AND id = ?',
        [fromc, target]);
    for (final id in [for (final r in edits) r['id'] as String, ...pieces]) {
      _delete(db, 'DELETE FROM packets WHERE fromc = ? AND id = ?',
          [fromc, id]);
    }
  }

  /// Every other row that is the same post as [target] from [fromc]: the
  /// parts of a split post and the joined packet. One (author, ts) is one
  /// post (7.6 keys a set on `(f, ts)`), so when [target]'s own row is held
  /// (the joined packet, or one part a reader showed) its timestamp finds the
  /// rest. When only parts are held, [target] is the identifier of the packet
  /// they join into: the author's split rows are joined and the set whose
  /// identifier it is goes. A withdrawal is rare, and the walk is bounded.
  List<String> _piecesOf(ZxSqlDb db, String fromc, String target) {
    final own = db.select(
        'SELECT pts FROM packets WHERE fromc = ? AND id = ? LIMIT 1',
        [fromc, target]);
    if (own.isNotEmpty) {
      return [
        for (final r in db.select(
            'SELECT id FROM packets WHERE fromc = ? AND pts = ? AND id != ? '
            "AND wire NOT LIKE '% remove:%' AND wire NOT LIKE '% edit:%'",
            [fromc, own.first['pts'], target]))
          r['id'] as String,
      ];
    }
    final table = XprsPartTable();
    for (final r in db.select(
        'SELECT id, wire FROM packets WHERE fromc = ? '
        "AND wire LIKE '% n:%' ORDER BY pts DESC LIMIT 900",
        [fromc])) {
      final part = XprsPacket.parse(r['wire'] as String);
      if (part == null) continue;
      final whole = table.offer(part, clear: part['m'] ?? '');
      if (whole != null && xprsIdentifier(whole.packet) == target) {
        return whole.partIds;
      }
    }
    return const [];
  }

  /// A moderator's removal of [target] in [group] (10.4.1), already checked
  /// against the roster at its moment: drop the message and its edits, which
  /// were sent to the group, whoever wrote them. Remembered under the group's
  /// own name so a replay is refused the same way.
  void purgeModerated(String group, String target) {
    final db = _db;
    final g = _base(group);
    if (db == null || g.isEmpty || !_idRe.hasMatch(target)) return;
    if (_queues) {
      _op(['purge', group, target]);
      return;
    }
    try {
      // A restart replays every act: the first time did the work, so later
      // ones are one primary-key lookup instead of a walk of the group's rows.
      if (db.select('SELECT 1 FROM withdrawn WHERE id = ? AND fromc = ? LIMIT 1',
              [target, '*$g']).isNotEmpty) {
        return;
      }
      final ids = [
        target,
        for (final r in db.select(
            'SELECT id FROM packets WHERE toc = ? '
            "AND (wire LIKE '% edit:' || ? || ' %' OR wire LIKE '% edit:' || ?)",
            [g, target, target]))
          r['id'] as String,
      ];
      final now = DateTime.now().millisecondsSinceEpoch;
      // 10.10: a station's own rooms are undirected, so a removal in them
      // (the station is the group) deletes the undirected row too.
      final own = g == _selfBase.toUpperCase();
      db.transaction(() {
        for (final id in ids) {
          _delete(db, 'DELETE FROM packets WHERE toc = ? AND id = ?', [g, id]);
          if (own) {
            _delete(db, "DELETE FROM packets WHERE toc = '' AND id = ?", [id]);
          }
          db.execute(
              'INSERT OR IGNORE INTO withdrawn(id,fromc,ts) VALUES(?,?,?)',
              [id, '*$g', now]);
        }
        _saveCounts(db);
      });
    } catch (e) {
      LogService.instance.add('XPRS archive: moderated purge failed: $e');
    }
  }

  /// A listed moderator's removal of [target] in the public rooms (10.10.3),
  /// already judged by [XprsPublicModerators]: drop the undirected message
  /// and its edits, whoever wrote them. Only a `t:message`, and never one
  /// said in the Local room, which is its station's to run (10.10); a call
  /// for help is another type and cannot be reached (10.7). Remembered under
  /// `*` so a copy arriving later is refused.
  void purgePublic(String target) {
    final db = _db;
    if (db == null || !_idRe.hasMatch(target)) return;
    if (_queues) {
      _op(['purgePublic', target]);
      return;
    }
    try {
      if (storeExists(db,
          'SELECT 1 FROM withdrawn WHERE id = ? AND fromc = ?', [target, '*'])) {
        return;
      }
      final held = db.select(
          "SELECT type, wire FROM packets WHERE toc = '' AND id = ? LIMIT 1",
          [target]);
      if (held.isNotEmpty &&
          (held.first['type'] != 'message' ||
              _isLocalWire('${held.first['wire']}'))) {
        return;
      }
      final ids = [
        target,
        for (final r in db.select(
            "SELECT id FROM packets ${_typeIndex ? 'INDEXED BY idx_pk_type ' : ''}WHERE type = 'message' "
            "AND toc = '' "
            "AND (wire LIKE '% edit:' || ? || ' %' OR wire LIKE '% edit:' || ?) "
            'LIMIT 64',
            [target, target]))
          r['id'] as String,
      ];
      final now = DateTime.now().millisecondsSinceEpoch;
      db.transaction(() {
        for (final id in ids) {
          _delete(db,
              "DELETE FROM packets WHERE toc = '' AND id = ? AND type = 'message'",
              [id]);
          db.execute(
              'INSERT OR IGNORE INTO withdrawn(id,fromc,ts) VALUES(?,?,?)',
              [id, '*', now]);
        }
        _saveCounts(db);
      });
    } catch (e) {
      LogService.instance.add('XPRS archive: public purge failed: $e');
    }
  }

  /// What the spool holds, by whose it is, as rows and wire bytes: `mine`
  /// (this station's own and its owners'), `followed`, `others` (strangers'
  /// undirected traffic, what the byte cap bounds) and `mail` (strangers'
  /// messages addressed to somebody, held until they collect them).
  /// Identities count nowhere: they are kept by rule, not by choice. Read
  /// from the counters, never a scan (the owner's `cmd:zstore`).
  Map<String, List<int>> shares() {
    final out = {
      'mine': [0, 0],
      'followed': [0, 0],
      'others': [0, 0],
      'mail': [0, 0],
    };
    _counts.forEach((k, c) {
      final f = k.split('|');
      if (f.length != 3 || f[0] == 'identity') return;
      final key = switch (f[2]) {
        '0' => 'mine',
        '1' => 'followed',
        _ => f[1] == '1' ? 'others' : 'mail',
      };
      out[key]![0] += c[0];
      out[key]![1] += c[1];
    });
    return out;
  }

  /// The owner's "clear other people's messages" (`cmd:zstore
  /// zd:clear=others`): every stranger's undirected row goes. Never what
  /// this station or its owners said, what they follow, an identity, or a
  /// message held for somebody away (a message left with a station must get
  /// through). Bounded batches, so a big spool does not hold the writer in
  /// one transaction. Completes when the rows are gone and counted.
  Future<int> clearStrangers() async {
    if (_queues) {
      _ops.add(['clearStrangers']);
      final busy = _handing;
      if (busy != null) await busy;
      await flushInSlices();
      return 0;
    }
    return _clearStrangersNow();
  }

  int _clearStrangersNow() {
    final db = _db;
    if (db == null) return 0;
    var total = 0;
    try {
      while (true) {
        final ids = [
          for (final r in db.select(
              "SELECT id FROM packets WHERE toc = '' AND own = 0 AND mine = 0 "
              "AND tier = 2 AND type != 'identity' LIMIT 2000"))
            r['id'] as String,
        ];
        if (ids.isEmpty) break;
        db.transaction(() {
          for (final id in ids) {
            total += _delete(db,
                "DELETE FROM packets WHERE id = ? AND toc = '' AND tier = 2",
                [id]);
          }
          _saveCounts(db);
        });
        if (ids.length < 2000) break;
      }
      LogService.instance
          .add('XPRS archive: cleared $total of other people\'s messages');
    } catch (e) {
      LogService.instance.add('XPRS archive: clearing failed: $e');
    }
    return total;
  }

  static bool _isLocalWire(String wire) => wire.contains(' scope:local ');

  /// True when [id] is held here and is nothing a public moderator reaches
  /// (10.10.3): an alert, a call for help, mail, or something said in the
  /// Local room. False when it is a public room's message, and when it is
  /// not held (a removal may arrive before what it removes). One keyed read.
  bool publicOutOfReach(String id) {
    final db = _db;
    if (db == null || !_idRe.hasMatch(id)) return false;
    try {
      final held =
          db.select('SELECT type, toc, wire FROM packets WHERE id = ? LIMIT 8', [id]);
      if (held.isEmpty) return false;
      return !held.any((r) =>
          r['type'] == 'message' &&
          '${r['toc'] ?? ''}'.isEmpty &&
          !_isLocalWire('${r['wire']}'));
    } catch (_) {
      return false;
    }
  }

  /// The identifiers the public rooms' moderators removed (10.10.3), newest
  /// first, as this archive remembers them: what [XprsPublicModerators]
  /// starts from after a restart, so a wapp holding its own copy of a room
  /// is still told. One read at start, of a table that ages out.
  List<String> publicRemoved({int limit = 512}) {
    final db = _db;
    if (db == null) return const [];
    try {
      return [
        for (final r in db.select(
            'SELECT id FROM withdrawn WHERE fromc = ? ORDER BY ts DESC LIMIT ?',
            ['*', limit]))
          r['id'] as String,
      ];
    } catch (_) {
      return const [];
    }
  }

  /// True when [p] is an original or an edit that a verified withdrawal of
  /// the same author already destroyed. A withdrawal itself is never refused.
  bool _isWithdrawn(ZxSqlDb db, XprsPacket p, String fromc) {
    if (p.has('remove') || !_withdrawable.contains(p.type)) return false;
    final root = (p['edit'] ?? '').trim().toLowerCase();
    final ids = [xprsIdentifier(p), if (_idRe.hasMatch(root)) root];
    final to = _base(p['d'] ?? '');
    // `*` alone is the public rooms' record (10.10.3), which reaches a
    // `t:message` said beyond its station's Local room and nothing else.
    if (to.isEmpty &&
        (p.type != 'message' || (p['scope'] ?? '') == 'local')) {
      return storeExists(
          db,
          'SELECT 1 FROM withdrawn WHERE id IN (${[for (final _ in ids) '?'].join(',')}) '
          'AND fromc = ?',
          [...ids, fromc]);
    }
    for (final id in ids) {
      final r = db.select(
          'SELECT 1 FROM withdrawn WHERE id = ? AND (fromc = ? OR fromc = ?) '
          'LIMIT 1',
          [id, fromc, '*$to']);
      if (r.isNotEmpty) return true;
    }
    return false;
  }

  /// How many presence rows a station followed by callsign keeps on the
  /// followed shelf: a week of a device reporting every five minutes.
  static const int followedPresenceMax = 2016;

  /// Keep the newest [followedPresenceMax] presence rows of [fromc] on the
  /// followed shelf and drop the rest.
  ///
  /// The followed tier has no quota and no expiry (XPRS.md 12), which is right
  /// for what a person says and unbounded for a device that says the same
  /// thing every minute for years. Ordered by the packet's own `ts:`, so a
  /// replayed old page never displaces a newer reading; served by
  /// idx_pk_from(fromc, pts). A row a public archiver keeps for strangers is
  /// on another shelf and not touched.
  void _capFollowedPresence(ZxSqlDb db, String fromc) {
    if (fromc.isEmpty) return;
    _delete(db,
        'DELETE FROM packets WHERE fromc = ? AND tier = ? '
        "AND type IN ('observation','service') AND id NOT IN ("
        'SELECT id FROM packets WHERE fromc = ? AND tier = ? '
        "AND type IN ('observation','service') ORDER BY pts DESC LIMIT ?)",
        [fromc, Tier.followed.index, fromc, Tier.followed.index,
         followedPresenceMax]);
  }

  /// A stranger's presence kept because a wapp follows its type: only the
  /// newest is ever read (what a station serves now), so a station that
  /// announces every few minutes holds two rows, not a day's worth.
  static const int followedKindPresenceMax = 2;

  void _capKindPresence(ZxSqlDb db, String fromc, String type) {
    _delete(db,
        'DELETE FROM packets WHERE fromc = ? AND tier = ? AND type = ? AND id NOT IN ('
        'SELECT id FROM packets WHERE fromc = ? AND tier = ? AND type = ? '
        'ORDER BY pts DESC LIMIT ?)',
        [fromc, Tier.stranger.index, type, fromc, Tier.stranger.index, type,
         followedKindPresenceMax]);
  }

  /// Keep, per callsign, only the identity announcements that still carry the
  /// newest value of some field.
  ///
  /// §6.3.2: "An identity announcement carries any subset of these fields, and
  /// a receiver keeps, for each field, **the value from the newest verifiable
  /// announcement that carried it**." A station re-announces every thirty
  /// minutes (§18.1) and each announcement carries a fresh `ts:`, so each is a
  /// different §5 identifier and a different row: 48 rows a day per station if
  /// nothing collapses them.
  ///
  /// The fields are `k:` (the key binding, re-sent often) and the decoration,
  /// `nick:`, `file:` and `m:`, which may arrive split across packets because
  /// the whole does not fit one frame on every bearer. A row goes only when
  /// every field it carries is also carried by a NEWER row, so a key-only
  /// announcement can never evict the picture, and a picture-only one can never
  /// evict the description. Newest is the packet's own `ts:`, not when we heard
  /// it, so a re-aired old announcement cannot displace a newer one.
  ///
  /// Only a verified row covers a verified one: a decoration stored while the
  /// sender's key was still unknown must not evict the one that was checked.
  /// Unverified rows are collapsed among themselves the same way. At most four
  /// rows of each kind per station, for ever.
  static const _identityFields = ['k', 'nick', 'file', 'm', 'url', 'pos'];

  /// An archiver's announcements (13.0.5) by the same rule: the newest two
  /// are kept for what every announcement carries, and an older one only while
  /// it still has the newest value of a fact that takes turns
  /// (kXprsServiceFragments: its place, what keeps it going). Strangers'
  /// shelf only; a followed station keeps its history.
  void _collapseServices(ZxSqlDb db, String fromc) {
    if (fromc.isEmpty) return;
    final rows = db.select(
        "SELECT id, wire, sig FROM packets WHERE type = 'service' AND fromc = ? "
        'AND tier = ? ORDER BY pts DESC, ts DESC LIMIT 64',
        [fromc, Tier.stranger.index]);
    final coveredVerified = <String>{};
    final coveredAny = <String>{};
    var seen = 0;
    for (final r in rows) {
      final p = XprsPacket.parse(r['wire'] as String? ?? '');
      if (p == null) continue;
      // The newest two are always kept (followedKindPresenceMax), as for
      // any followed kind: what moves between them, `count:`, is read too.
      final always = seen++ < followedKindPresenceMax;
      final fields = <String>{
        '', // what every announcement carries
        for (final f in kXprsServiceFragments)
          if (p.has(f)) f,
      };
      final verified = (r['sig'] as int? ?? 0) == XprsSigState.verified.index;
      final covered = verified ? coveredVerified : coveredAny;
      if (!always && fields.every(covered.contains)) {
        _delete(db, 'DELETE FROM packets WHERE id = ?', [r['id']]);
        continue;
      }
      coveredAny.addAll(fields);
      if (verified) coveredVerified.addAll(fields);
    }
  }

  void _collapseIdentities(ZxSqlDb db, String fromc) {
    if (fromc.isEmpty) return;
    final rows = db.select(
        "SELECT id, wire, sig FROM packets WHERE type = 'identity' AND fromc = ? "
        'ORDER BY pts DESC, ts DESC LIMIT 64',
        [fromc]);
    final coveredVerified = <String>{};
    final coveredAny = <String>{};
    for (final r in rows) {
      final p = XprsPacket.parse(r['wire'] as String? ?? '');
      // A group's founding is the root of its chain (10.1): its key, its
      // archives and the first admin, which nothing later repeats. Never
      // covered by a newer identity: a rename carries `k:` and `nick:`, and
      // each folder of Embaixada lost its founding to its first rename, and
      // with it every reader but n5 (2026-12-22).
      if (p != null && xprsIsFounding(p)) continue;
      final fields = <String>{
        for (final f in _identityFields)
          if (p != null && p.has(f)) f,
        // Another identity of the person (6.3.3): one row per kind, the
        // newest. It carries none of the fields above, and an empty set is
        // "all covered": every stated Reticulum identity was deleted as it
        // was filed, so no reader could ever reach a holder by it (bench
        // 2026-12-08).
        if (p != null && (p['idtype'] ?? '').isNotEmpty)
          'idtype:${p['idtype']!.trim().toLowerCase()}',
      };
      // A row this rule does not understand is kept, never collapsed away.
      if (fields.isEmpty) continue;
      final verified = (r['sig'] as int? ?? 0) == XprsSigState.verified.index;
      final covered = verified ? coveredVerified : coveredAny;
      if (fields.every(covered.contains)) {
        _delete(db, 'DELETE FROM packets WHERE id = ?', [r['id']]);
        continue;
      }
      coveredAny.addAll(fields);
      if (verified) coveredVerified.addAll(fields);
    }
  }

  // ── names: who is known here by name (Search) ─────────────────────────────

  /// The most callsigns the names table keeps; the longest silent go first.
  static const int namesMax = 20000;

  /// A callsign and a nick folded for matching: lower case, and `_` (a space
  /// on the wire, 10.1) and `-` read as spaces, so "book club" finds
  /// `Book-club` and `Book_club`.
  static String nameKey(String s) =>
      s.toLowerCase().replaceAll(RegExp(r'[_\-]+'), ' ').trim();

  /// Rebuild [fromc]'s names row from its stored identities: the newest
  /// verified one decides the time, the newest verified one carrying `nick:`
  /// the name (`-` clears it). No verified identity, no row: a name nobody
  /// can check is not offered to a search.
  void _refreshName(ZxSqlDb db, String fromc) {
    if (fromc.isEmpty) return;
    final rows = db.select(
        "SELECT pts, wire FROM packets WHERE type = 'identity' AND fromc = ? "
        'AND sig = ? ORDER BY pts DESC LIMIT 8',
        [fromc, XprsSigState.verified.index]);
    if (rows.isEmpty) return;
    String? nick;
    for (final r in rows) {
      final p = XprsPacket.parse(r['wire'] as String? ?? '');
      if (p == null || !p.has('nick')) continue;
      final n = (p['nick'] ?? '').trim();
      nick = n == '-' ? '' : n;
      break;
    }
    final ts = (rows.first['pts'] as num).toInt();
    final n = nick ?? '';
    db.execute(
        'INSERT INTO names(call, nick, ts, k) VALUES(?, ?, ?, ?) '
        'ON CONFLICT(call) DO UPDATE SET nick = excluded.nick, '
        'ts = MAX(ts, excluded.ts), k = excluded.k',
        [fromc, n, ts, nameKey('$fromc $n')]);
    if (++_namesSinceTrim >= 256) {
      _namesSinceTrim = 0;
      final over = (db.select('SELECT COUNT(*) c FROM names').first['c'] as num)
              .toInt() -
          namesMax;
      if (over > 0) {
        db.execute(
            'DELETE FROM names WHERE call IN '
            '(SELECT call FROM names ORDER BY ts ASC LIMIT ?)',
            [over]);
      }
    }
  }

  int _namesSinceTrim = 0;

  /// Once, when the table is new: the identities already stored. One pass
  /// over the spool at the first start that has the table, never again.
  void _backfillNames(ZxSqlDb db) {
    final calls = [
      for (final r in db.select(
          "SELECT DISTINCT fromc FROM packets WHERE type = 'identity'"))
        r['fromc'] as String? ?? '',
    ];
    for (final c in calls) {
      _refreshName(db, c);
    }
  }

  /// Callsigns known here by a verified identity whose callsign or name
  /// contains [query] (folded as [nameKey]; empty matches all), most recently
  /// announced first. [prefix] keeps one callsign prefix (`X5`: the groups).
  /// What Search shows; what fills it is the identities this station heard
  /// and those its archivers replayed (XprsCatchup's names pull).
  List<({String call, String nick, int tsMs})> names(
      {String query = '', String? prefix, int limit = 60}) {
    final db = _db;
    if (db == null) return const [];
    final where = StringBuffer('1=1');
    final args = <Object?>[];
    final q = nameKey(query);
    if (q.isNotEmpty) {
      where.write(' AND instr(k, ?) > 0');
      args.add(q);
    }
    if (prefix != null && prefix.isNotEmpty) {
      where.write(' AND substr(call, 1, ?) = ?');
      args..add(prefix.length)..add(prefix.toUpperCase());
    }
    args.add(limit.clamp(1, 500));
    return [
      for (final r in db.select(
          'SELECT call, nick, ts FROM names WHERE $where '
          'ORDER BY ts DESC LIMIT ?',
          args))
        (
          call: r['call'] as String,
          nick: r['nick'] as String? ?? '',
          tsMs: (r['ts'] as num).toInt(),
        ),
    ];
  }

  /// Have [a] and [b] exchanged a DIRECT message before, in either direction?
  ///
  /// Section 13.7.1 gates the automatic receipt on exactly this: "a direct
  /// message has already passed between the two callsigns, in either
  /// direction". Not politeness — an acknowledgement is airtime on a shared
  /// channel, and answering a stranger also confirms to everyone listening that
  /// this callsign is here and awake. Two stations that have already exchanged
  /// have both costs priced in; a stranger has not agreed to either.
  ///
  /// Indexed on `(fromc, toc)` via the existing type/time index; the limit makes
  /// it a lookup rather than a scan.
  bool hasExchanged(String a, String b) {
    final db = _db;
    if (db == null) return false;
    final x = _base(a), y = _base(b);
    if (x.isEmpty || y.isEmpty) return false;
    // Two lookups on idx_pk_from (fromc, ...): an OR of the two pairs made
    // the planner scan the spool.
    // What we sent is looked up by whom it went to: over our own messages it
    // read all of them for somebody we never wrote to, 384 ms for one card of
    // the launcher (TANK2, app performance.md 8.69).
    bool sent(String f, String t, [String index = '']) => db.select(
        'SELECT 1 FROM packets ${index}WHERE fromc = ? AND toc = ? '
        "AND type = 'message' LIMIT 1",
        [f, t]).isNotEmpty;
    return sent(x, y, _callTypeIndex ? 'INDEXED BY idx_pk_tt ' : '') ||
        sent(y, x);
  }

  /// [hasExchanged], read by the reading thread: for whoever can wait, as a
  /// picture fetched ahead can.
  Future<bool> hasExchangedLater(String a, String b) async {
    if (!readsOffThread) return hasExchanged(a, b);
    final gen = _gen;
    final w = await _readerWorker();
    if (gen != _gen) return false; // closed meanwhile
    final got = await w?.call('exchanged', [a, b, _callTypeIndex]);
    if (gen != _gen) return false;
    if (got is bool) return got;
    if (w != null && !w.alive) _reader = null;
    return hasExchanged(a, b);
  }

  /// Whether a verified copy of [from]'s message at [ts] is held. One author
  /// at one second is one post (6.6, 7.6 key a post on its sender and
  /// timestamp), so a copy of it that does not verify is a damaged one: a
  /// reader shows the verified copy and never the other as a second message
  /// (xprsOneCopyEach; Global, 2026-12-20). A lookup on idx_pk_from.
  bool holdsVerifiedPost(String from, String ts) {
    final db = _db;
    final f = _base(from);
    final pts = xprsParseTs(ts);
    if (db == null || f.isEmpty || pts == null) return false;
    return db.select(
        "SELECT 1 FROM packets WHERE fromc = ? AND pts = ? AND type = 'message' "
        'AND sig = ? LIMIT 1',
        [f, pts, XprsSigState.verified.index]).isNotEmpty;
  }

  /// [holdsVerifiedPost] on the reading thread, for whoever can wait.
  Future<bool> holdsVerifiedPostLater(String from, String ts) async {
    if (!readsOffThread) return holdsVerifiedPost(from, ts);
    final gen = _gen;
    final w = await _readerWorker();
    if (gen != _gen) return false; // closed meanwhile
    final got = await w?.call('post', [from, ts]);
    if (got is bool) return got;
    return gen == _gen && holdsVerifiedPost(from, ts);
  }

  /// Our base callsign, set by the owner at init/profile switch so `mine` can
  /// be computed at flush time without asking a service from inside the store.
  ///
  /// This is the name this station AIRS: an operator's licensed callsign when
  /// they have one, else the one their key derives (XPRS.md 6.4.1). We wear
  /// exactly one name on the air (XPRS.md 3.0.1).
  String selfCallsign = '';
  String get _selfBase => _base(selfCallsign);

  /// The name this station keeps mail and archives under: the device's X3
  /// when the install has one beside the person (DeviceIdentity), the
  /// profile otherwise (a headless server's profile IS its station).
  String get archiverName {
    final dev = DeviceIdentity.instance;
    return dev.ready ? dev.callsign : _selfBase;
  }

  /// Names this station still ANSWERS to, bare and uppercase.
  ///
  /// An operator who sets their licensed callsign starts airing `CT1ABC`, but
  /// every peer that has met them holds a binding for the callsign their key
  /// derives, and a 1:1 already on its way is addressed to that one. Refusing
  /// it as not-for-us would lose mail for the sake of tidiness.
  ///
  /// So we send under one name and answer to both. This holds the ones we no
  /// longer air, which today means exactly one: the derived callsign. It is
  /// deliberately NOT used by the echo skip (a packet bearing our old name is
  /// not our own echo, and suppressing it would hide a diagnostic) and NOT by
  /// closed-group membership, which is a verified record of a name and is not
  /// ours to alias (XPRS.md 6.4.2).
  Set<String> selfAlsoKnownAs = const {};

  /// Is [d] addressed to this station, under any name it answers to?
  ///
  /// THE test for "our own mail". It was four hand-written comparisons, two of
  /// which compared the whole string rather than the base, so a 1:1 to another
  /// of our own devices (`X1SELF-2`, XPRS.md 3.1) was already read as
  /// somebody else's at the gateway.
  bool addressesUs(String? d) {
    final to = _base((d ?? '').trim()).toUpperCase();
    if (to.isEmpty) return false;
    return to == _selfBase.toUpperCase() || selfAlsoKnownAs.contains(to);
  }

  /// Copies stored before the codec put damaged `via:` back together
  /// (2026-12-14, xprs_packet.dart): a `via:` an old relay wrote ahead of
  /// `m:` beside the new one at the end, `via:` runs inside the words, a
  /// `via:` cut after the signature. Each was kept under an identifier of
  /// its own. Read again, each is the copy its author signed: dropped where
  /// that copy is held, else rewritten to it. Bounded per start; once a pass
  /// finds fewer than [viaRepairBatch], `fixes` remembers it and no start
  /// scans again. Returns the rows changed.
  ///
  /// Run again since 2026-12-20 (a new key, so every store passes once more):
  /// copies a Bluetooth hop damaged by sending an earlier copy's tail after
  /// the real end (`... sig:<sig> via:X3A,X3B K9Y4,X333SM`), stored with the
  /// signature and the path as words, under an identifier of their own, and
  /// shown as a second message in Global. A row rewritten that carries a
  /// signature it was stored without is marked unverified: it was never
  /// checked, and a reader then treats it as the copy it is. The old tail
  /// sits after a NUL (the wire ends there), and a `via:` cut short (` vi`)
  /// before the next relay's is trailer too.
  static const int viaRepairBatch = 5000;
  static const String _saidFix = 'said-2027-01-01';

  /// `said` for a store that was written before the table existed: for each
  /// author whose newest packet is of the last two days, the newest packet
  /// held of them that is not an identity. Once, by name: a range of
  /// `newest` and one read of the author's index for each, never the spool.
  void _fillSaid(ZxSqlDb db) {
    try {
      if (storeExists(db, 'SELECT 1 FROM fixes WHERE k = ?', [_saidFix])) {
        return;
      }
      final since = DateTime.now().millisecondsSinceEpoch - 2 * 86400000;
      db.transaction(() {
        for (final r in db.select(
            'SELECT fromc FROM newest WHERE pts >= ? ORDER BY pts DESC LIMIT 5000',
            [since])) {
          final c = r['fromc'] as String;
          final p = db.select(
              'SELECT pts FROM packets WHERE fromc = ? AND pts >= ? '
              "AND type <> 'identity' ORDER BY pts DESC LIMIT 1",
              [c, since]);
          if (p.isEmpty) continue;
          db.execute(
              'INSERT INTO said(fromc, pts) VALUES(?, ?) '
              'ON CONFLICT(fromc) DO UPDATE SET pts = MAX(pts, excluded.pts)',
              [c, (p.first['pts'] as num).toInt()]);
        }
        db.execute('INSERT INTO fixes(k) VALUES(?) ON CONFLICT(k) DO NOTHING',
            [_saidFix]);
      });
    } catch (e) {
      LogService.instance.add('XPRS archive: said fill failed: $e');
    }
  }

  static const String _broughtSet =
      'INSERT INTO brought(fromc, byc, pts) VALUES(?, ?, ?) '
      'ON CONFLICT(fromc, byc) DO UPDATE SET pts = MAX(pts, excluded.pts)';
  static const String _broughtFix = 'brought-2027-01-01';

  /// The station that brought the author of [p] in from another network:
  /// the first of its `via:`, which is the gateway that translated it.
  static String? _gatewayOf(XprsPacket p) {
    final v = xprsVia(p);
    if (v.isEmpty) return null;
    final g = v.first.trim().toUpperCase().split('-').first;
    return g.isEmpty ? null : g;
  }

  /// `brought` for a store written before the table existed: the gateways
  /// of whoever of another network said something in the last day. Once, by
  /// name: a range of `said` and at most twenty packets of each author by
  /// their index, never the spool.
  void _fillBrought(ZxSqlDb db) {
    try {
      if (storeExists(db, 'SELECT 1 FROM fixes WHERE k = ?', [_broughtFix])) {
        return;
      }
      final since = DateTime.now().millisecondsSinceEpoch - 86400000;
      db.transaction(() {
        for (final r in db.select(
            'SELECT fromc FROM said WHERE pts >= ? ORDER BY pts DESC LIMIT 5000',
            [since])) {
          final c = r['fromc'] as String;
          if (_ownPrefix.hasMatch(c) || c.contains('@')) continue;
          for (final w in db.select(
              'SELECT wire, pts FROM packets WHERE fromc = ? AND pts >= ? '
              'ORDER BY pts DESC LIMIT 20',
              [c, since])) {
            final p = XprsPacket.parse(w['wire'] as String);
            if (p == null) continue;
            if (xprsNetworkOf(c) == null && !XprsOrigin.of(p).isForeign) {
              continue;
            }
            final by = _gatewayOf(p);
            if (by == null) continue;
            db.execute(_broughtSet, [c, by, (w['pts'] as num).toInt()]);
          }
        }
        db.execute('INSERT INTO fixes(k) VALUES(?) ON CONFLICT(k) DO NOTHING',
            [_broughtFix]);
      });
    } catch (e) {
      LogService.instance.add('XPRS archive: brought fill failed: $e');
    }
  }

  /// Which stations brought each author of another network in since
  /// [sinceMs], newest gateway first: a node two gateways hear names both.
  /// A range on `brought`, at most [limit] rows.
  Map<String, List<String>> broughtBy(int sinceMs, {int limit = 5000}) {
    final db = _db;
    if (db == null) return const {};
    final out = <String, List<String>>{};
    try {
      for (final r in db.select(
          'SELECT fromc, byc FROM brought WHERE pts >= ? '
          'ORDER BY pts DESC LIMIT ?',
          [sinceMs, limit])) {
        (out[r['fromc'] as String] ??= <String>[]).add(r['byc'] as String);
      }
    } catch (_) {
      // A store from before the table: the next start makes it.
    }
    return out;
  }

  static const String _viaFix = 'nul-2026-12-20';

  int _repairVia(ZxSqlDb db) {
    try {
      if (storeExists(db, 'SELECT 1 FROM fixes WHERE k = ?', [_viaFix])) return 0;
      final rows = db.select(
          "SELECT id, wire FROM packets WHERE wire LIKE '% via:% m:%' "
          "OR wire LIKE '% via:% via:%' OR wire LIKE '% sig:% v' "
          "OR wire LIKE '% sig:% vi' OR wire LIKE '% sig:% via' "
          "OR (type = 'message' AND wire LIKE '% m:% via:% %') "
          'OR wire LIKE ? '
          'LIMIT $viaRepairBatch', ['%\x00%']);
      var dropped = 0, rewritten = 0;
      db.transaction(() {
        for (final r in rows) {
          final id = r['id'] as String, wire = r['wire'] as String;
          final p = XprsPacket.parse(wire);
          if (p == null) continue;
          final fixed = p.encode(), fid = xprsIdentifier(p);
          if (fid == id && fixed == wire) continue;
          if (fid != id &&
              storeExists(db, 'SELECT 1 FROM packets WHERE id = ?', [fid])) {
            dropped += _delete(db, 'DELETE FROM packets WHERE id = ?', [id]);
          } else {
            db.execute(
                'UPDATE packets SET id = ?, wire = ?, '
                'sig = CASE WHEN sig = ? AND ? THEN ? ELSE sig END WHERE id = ?',
                [
                  fid,
                  fixed,
                  XprsSigState.unsigned.index,
                  p.has('sig') ? 1 : 0,
                  XprsSigState.unverified.index,
                  id,
                ]);
            rewritten++;
          }
        }
        if (rows.length < viaRepairBatch) {
          db.execute('INSERT INTO fixes(k) VALUES(?) ON CONFLICT(k) DO NOTHING',
              [_viaFix]);
        }
        _saveCounts(db);
      });
      if (dropped + rewritten > 0) {
        LogService.instance.add('XPRS archive: damaged via: copies put right: '
            '$dropped dropped (the signed copy is held), $rewritten rewritten');
      }
      return dropped + rewritten;
    } catch (e) {
      LogService.instance.add('XPRS archive: via: repair failed: $e');
      return 0;
    }
  }

  /// [_repairVia] now, for a test.
  int repairViaNow() {
    final db = _db;
    return db == null ? 0 : _repairVia(db);
  }

  void _prune(ZxSqlDb db, {int? nowMs}) {
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    // Age, once per session. Our own side of the conversation is exempt, the
    // same way the byte cap below already exempts it: this station IS its own
    // archive, and a log that deletes what you said and what was said to you
    // is not one. Everyone else's traffic still ages out — that is the
    // archiver's job and where the storage actually goes.
    //
    // Own `observation` beacons are the exception to the exemption: one every
    // 300 s is ~100k rows a year, and a beacon is telemetry rather than
    // something anybody said. They age out with the rest.
    //
    // Expired declarations go in the same breath.
    if (!_prunedThisSession) {
      _prunedThisSession = true;
      try {
        db.transaction(() {
        // `identity` never ages out. It is the key binding, and a station
        // heard once a year ago is exactly the one whose signature this
        // station cannot check without it (§18.1). Bounded by construction —
        // `_collapseIdentities` keeps two rows per callsign, ever — so ten
        // thousand distinct stations is about 3.6 MB against a 500 MB spool.
        // A followed station's traffic does not age out either (30.3), so the
        // age pass is a strangers' pass: `tier = 2`, with our own beacons the
        // one thing of ours that still expires.
        _delete(db,
            'DELETE FROM packets WHERE pts < ? '
            "AND (tier = 2 OR (own = 1 AND type = 'observation')) "
            "AND mine = 0 AND type != 'identity'",
            [now - maxAgeDays * 86400000]);
        // The same age out of the list of rooms: a key range per room and
        // type, never the whole list. (A line whose packet went another way
        // is taken out when a room ask meets it.)
        // Only once its index is there: before, the list is being made.
        for (final room
            in _roomList || _roomListBuilt ? _roomNames : const <String>[]) {
          for (final t in kXprsTalk) {
            db.execute(
                'DELETE FROM room_of WHERE room = ? AND type = ? AND pts < ?',
                [room, t, now - maxAgeDays * 86400000]);
          }
        }
        db.execute(
            'DELETE FROM mailbox_decl WHERE until IS NOT NULL AND until < ?',
            [now]);
        // Person by person along the index, never the whole table.
        for (var who = '';;) {
          final next = db.select(
              'SELECT fromc FROM mailbox_decl WHERE fromc > ? '
              'ORDER BY fromc LIMIT 1',
              [who]);
          if (next.isEmpty) break;
          who = next.first['fromc'] as String;
          _trimDecls(db, who);
        }
        db.execute('DELETE FROM late WHERE at < ?',
            [now - lateKept.inMilliseconds]);
        // A year is far longer than any copy is held or replayed.
        db.execute('DELETE FROM withdrawn WHERE ts < ?',
            [now - 365 * 86400000]);
        _saveCounts(db);
        });
      } catch (e) {
        LogService.instance.add('XPRS archive: age prune failed: $e');
      }
      _repairVia(db);
      _fillSaid(db);
      _fillBrought(db);
      // What [_delete] took, here and since the last start, is no longer
      // heard by anybody. Seconds on a large spool (9 s for 360,000 lines on
      // a Pi): once a start, apart from the prune's own transaction.
      try {
        db.execute('DELETE FROM heard_by WHERE id NOT IN '
            "(SELECT id FROM packets WHERE type = 'observation')");
      } catch (e) {
        LogService.instance.add('XPRS archive: heard_by prune failed: $e');
      }
    }
    // Byte cap, every 20th flush and at most once per [capEvery]. One
    // bounded batch that converges over successive passes rather than
    // looping.
    if (++_flushesSinceCap < 20) return;
    final wall = DateTime.now().millisecondsSinceEpoch;
    if (wall - _capAtMs < capEvery.inMilliseconds) return;
    _flushesSinceCap = 0;
    _capAtMs = wall;
    final sw = Stopwatch()..start();
    try {
      db.transaction(() {
        _pruneGroups(db);
        _saveCounts(db);
      });
    } catch (e) {
      LogService.instance.add('XPRS archive: group prune failed: $e');
    }
    final groupsMs = sw.elapsedMilliseconds;
    try {
      _capBytes(db, now);
    } catch (e) {
      _loadCounts(db);
      LogService.instance.add('XPRS archive: cap prune failed: $e');
    }
    final capMs = sw.elapsedMilliseconds - groupsMs;
    // The file appends; superseded pages stay until a compaction. Rewrite it
    // once it has doubled since the last one (ZxSqlDb.maybeCompact).
    try {
      if (db.maybeCompact()) {
        LogService.instance
            .add('XPRS archive: compacted to ${db.stats().fileBytes} bytes');
      }
    } catch (e) {
      LogService.instance.add('XPRS archive: compaction failed: $e');
    }
    final ms = sw.elapsedMilliseconds;
    if (ms >= 200) {
      LogService.instance.add('perf: archive cap pass took ${ms}ms '
          '(groups=${groupsMs}ms cap=${capMs}ms '
          'compact=${ms - groupsMs - capMs}ms)');
    }
  }

  /// The byte cap: the wire bytes held (the counters) against [maxBytes].
  ///
  /// The cap is the STRANGERS' quota. Mine and the people I follow are
  /// exempt by tier (XPRS.md 30.3: "a station holds the notes of the people
  /// its operator follows and never drops them… and it discards a stranger's
  /// chatter within hours"), so the number the operator sets is honestly a
  /// bound on other people's traffic rather than on everything. Identity is
  /// exempt too: the cap evicts OLDEST FIRST, and a key binding heard long
  /// ago is the row most likely to be oldest and least likely to be heard
  /// again. One bounded batch per call, converging over successive flushes.
  ///
  /// §12.11: class first, age second. The spool (ordinary heard traffic, no
  /// `d:`) goes before custody mail (`d:` for a station that did NOT name
  /// us), which goes before declared mail (`d:` for a callsign whose
  /// `t:mailbox hold:` names us) — the last thing an archiver may drop.
  void _capBytes(ZxSqlDb db, int now) {
    final bytes = dataBytes;
    if (bytes <= maxBytes) return;
    var rows = 0, strangerBytes = 0;
    _counts.forEach((k, c) {
      if (k.endsWith('|2') && !k.startsWith('identity|')) {
        rows += c[0];
        strangerBytes += c[1];
      }
    });
    if (rows == 0) return;
    final avg = (strangerBytes / rows).clamp(64, 1 << 20);
    var drop = ((bytes - maxBytes) / avg).ceil() + 500;
    if (drop > 20000) drop = 20000;
    const strangers = "own = 0 AND mine = 0 AND type != 'identity' AND tier = 2";
    final ids = <String>[
      // class 1: the spool, oldest first (idx_pk_to: toc = '', by pts)
      for (final r in db.select(
          "SELECT id FROM packets WHERE toc = '' AND $strangers "
          'ORDER BY pts ASC LIMIT ?',
          [drop]))
        r['id'] as String,
    ];
    if (ids.length < drop) {
      final declared = <String>{
        for (final r in db.select(
            'SELECT DISTINCT fromc FROM mailbox_decl WHERE pos >= 0 '
            'AND (until IS NULL OR until >= ?)',
            [now]))
          r['fromc'] as String,
      };
      final custody = <String>[], held = <String>[];
      for (final r in db.select(
          "SELECT id, toc FROM packets WHERE tier = 2 AND toc <> '' "
          "AND own = 0 AND mine = 0 AND type != 'identity' "
          'ORDER BY pts ASC LIMIT ?',
          [drop - ids.length])) {
        (declared.contains(r['toc']) ? held : custody).add(r['id'] as String);
      }
      ids.addAll(custody);
      ids.addAll(held);
    }
    db.transaction(() {
      for (final id in ids.take(drop)) {
        _delete(db, 'DELETE FROM packets WHERE id = ?', [id]);
      }
      _saveCounts(db);
    });
  }

  /// The per-group ceiling (10.9.3), one bounded batch per group over it.
  void _pruneGroups(ZxSqlDb db) {
    final over = db.select(
        'SELECT toc, SUM(length(wire)) b, COUNT(*) n FROM packets '
        "WHERE toc >= 'X5' AND toc < 'X6' AND own = 0 "
        "AND type NOT IN ('identity', 'moderate') "
        'GROUP BY toc HAVING b > ?',
        [maxGroupBytes]);
    for (final r in over) {
      final toc = r['toc'] as String;
      final b = r['b'] as int;
      final n = r['n'] as int;
      if (n == 0) continue;
      final avg = (b / n).clamp(64, 1 << 20);
      var drop = ((b - maxGroupBytes) / avg).ceil() + 50;
      if (drop > 5000) drop = 5000;
      _delete(db,
          'DELETE FROM packets WHERE id IN '
          '(SELECT id FROM packets WHERE toc = ? AND own = 0 '
          "AND type NOT IN ('identity', 'moderate') ORDER BY pts ASC LIMIT ?)",
          [toc, drop]);
      groupPruned += drop;
    }
  }

  /// Move rows between shelves when the follow list changes.
  ///
  /// Following somebody should protect what they already said, and unfollowing
  /// should let it age like anyone else's — otherwise the tier would only ever
  /// describe traffic heard after the decision. Rare and indexed: it runs when
  /// the operator follows or unfollows, not on any packet path.
  void retier({Set<String> promoted = const {}, Set<String> demoted = const {}}) {
    final db = _db;
    if (db == null) return;
    if (_queues) {
      _op(['retier', promoted.toList(), demoted.toList()]);
      return;
    }
    try {
      void move(String sql, String c, int from, int to) {
        for (final r in db.select(
            '$sql RETURNING type, toc, length(wire) b', [_base(c)])) {
          final b = (r['b'] as num).toInt();
          _bump(r['type'] as String, r['toc'] as String, from, -1, -b);
          _bump(r['type'] as String, r['toc'] as String, to, 1, b);
        }
      }

      db.transaction(() {
        for (final c in promoted) {
          move('UPDATE packets SET tier = 1 WHERE fromc = ? AND tier = 2', c, 2, 1);
        }
        for (final c in demoted) {
          move('UPDATE packets SET tier = 2 WHERE fromc = ? AND tier = 1', c, 1, 2);
        }
        _saveCounts(db);
      });
    } catch (e) {
      _loadCounts(db);
      LogService.instance.add('XPRS archive: retier failed: $e');
    }
  }

  /// How many rows sit on each shelf — what the Archiver screen shows, and the
  /// only honest answer to "what is this device keeping, and for whom".
  ///
  /// From the counters kept with the rows; read when the screen refreshes (the archive fires
  /// `core.archive` at most every 20 s), never per packet.
  ({int own, int followed, int stranger, int total}) countsByTier() {
    final db = _db;
    if (db == null) return (own: 0, followed: 0, stranger: 0, total: 0);
    var mine = 0, fol = 0, str = 0;
    _counts.forEach((k, c) {
      switch (k.substring(k.lastIndexOf('|') + 1)) {
        case '0':
          mine += c[0];
        case '1':
          fol += c[0];
        default:
          str += c[0];
      }
    });
    return (own: mine, followed: fol, stranger: str, total: mine + fol + str);
  }

  /// Drop everything this station holds about one closed group.
  ///
  /// Forgetting a group is not deleting it: the group goes on existing
  /// wherever anybody else holds its record, and 26.6 says as much about the
  /// key. This is only the local copy — and it has to include the archive,
  /// because the roster is replayed from these rows at startup and a group
  /// forgotten in memory alone comes straight back on the next launch.
  ///
  /// Rides `idx_pk_to(toc, pts)`, so it is a range delete rather than a scan.
  int forgetGroup(String group) {
    final db = _db;
    if (db == null) return 0;
    final g = _base(group.trim().toUpperCase());
    if (g.isEmpty) return 0;
    if (_queues) {
      // On the thread, after the rows queued before it: 0 here, the rows go
      // with the next batch.
      _op(['forgetGroup', g]);
      return 0;
    }
    flush(); // anything still queued would be written back after the delete
    return db.transaction(() {
      final n = _delete(db, 'DELETE FROM packets WHERE toc = ?', [g]) +
          _delete(db, 'DELETE FROM packets WHERE fromc = ?', [g]);
      db.execute('DELETE FROM newest WHERE fromc = ?', [g]);
      db.execute('DELETE FROM said WHERE fromc = ?', [g]);
      _saveCounts(db);
      return n;
    });
  }

  /// What the spool occupies on disk, for the Archiver screen: the file,
  /// compressed by zx, with any superseded pages not yet compacted away.
  int get spoolBytes {
    final db = _db;
    return db == null ? 0 : db.stats().fileBytes;
  }

  // ── mailbox declarations (section 13.12) ─────────────────────────────────

  /// Act on a `t:mailbox` packet. Only a VERIFIED one is acted on — §13.12:
  /// "a receiver that cannot verify one must not act on it"; forging one is
  /// how an attacker collects somebody's mail. Returns true when the
  /// declaration (or cancellation) named us and was recorded.
  bool recordMailboxDecl(XprsPacket p, {int? nowMs}) {
    final db = _db;
    if (db == null || p.type != 'mailbox') return false;
    final fromc = _base(p['f'] ?? '');
    if (fromc.isEmpty) return false;
    if (_queues) {
      // The signature is checked, and the row written, on the writer thread.
      // The answer here is read from the packet: a forged declaration that
      // claims to name us is admitted to the spool only to be dropped there
      // as forged, the way every forged packet is (flush).
      final k = keyResolver?.call(fromc);
      if (k != null) _opKeys[fromc] = k;
      _op(['decl', p.encode(), nowMs ?? DateTime.now().millisecondsSinceEpoch]);
      _declaredAt[fromc] = DateTime.now().millisecondsSinceEpoch;
      if ((p['remove'] ?? '') == 'mailbox') return (p['r'] ?? '').trim().isNotEmpty;
      final named = _holdPos(p) >= 0;
      if (named) _wasNamed(fromc);
      onDeclared?.call(fromc);
      return named;
    }
    final state = xprsVerify(p, keyResolver?.call(fromc));
    if (state != XprsSigState.verified) return false;

    if ((p['remove'] ?? '') == 'mailbox') {
      final r = (p['r'] ?? '').trim();
      if (r.isEmpty) return false;
      db.execute(
          'DELETE FROM mailbox_decl WHERE id=? AND fromc=?', [r, fromc]);
      return true;
    }
    final pos = _holdPos(p);
    // A declaration NOT naming us is still recorded (pos -1): section 12.8.1
    // routes held mail by "who holds for X", and an archiver that only
    // remembered its own appointments could never answer it. The return
    // value keeps its old meaning -- "named us" -- because ingest admission
    // rides on it.
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    db.execute(
        'INSERT OR REPLACE INTO mailbox_decl(id,fromc,pos,since,until,ts,wire) '
        'VALUES(?,?,?,?,?,?,?)',
        [
          xprsIdentifier(p),
          fromc,
          pos,
          xprsParseTs(p['since']),
          xprsParseTs(p['until']),
          xprsParseTs(p['ts']) ?? now,
          p.encode(),
        ]);
    _trimDecls(db, fromc);
    if (pos >= 0) _wasNamed(fromc);
    onDeclared?.call(fromc);
    return pos >= 0;
  }

  /// Declarations without an end kept of one person: [holdersFor] looks at the
  /// newest so many and never at an older one.
  static const int _declsKept = 32;

  /// The newest [_declsKept] of [fromc] stay. Every device says again who keeps
  /// its mail, and each was kept for good: for a busy callsign every question
  /// about it read them all (117 ms for one packet, TANK2, app performance.md
  /// 8.69). One with an end goes when that is past.
  void _trimDecls(ZxSqlDb db, String fromc) {
    final last = db.select(
        'SELECT ts FROM mailbox_decl WHERE fromc=? AND until IS NULL '
        'ORDER BY ts DESC LIMIT 1 OFFSET ?',
        [fromc, _declsKept - 1]);
    if (last.isEmpty) return;
    db.execute(
        'DELETE FROM mailbox_decl WHERE fromc=? AND until IS NULL AND ts<?',
        [fromc, last.first['ts']]);
  }

  /// L1 of the gossip layers (12.9.4): who [baseCallsign] declared as its
  /// mailboxes, in the declaration's own order of preference (13.12). The
  /// narrowest active window wins (13.12.1); windowed beats open-ended.
  ///
  /// A visitor this station serves through its page ([servesVisitor]) and
  /// who has not declared yet is held HERE: the answer is this station, so
  /// a holder of their mail anywhere routes it to the page that delivers
  /// it (12.8.1 consults exactly this). Their own declaration, once made,
  /// replaces that answer — the recipient's word beats the offer.
  List<String> holdersFor(String baseCallsign, {int? nowMs}) {
    final db = _db;
    if (db == null) return const [];
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final base = _base(baseCallsign);
    final rows = db.select(
        'SELECT wire, ts, until FROM mailbox_decl WHERE fromc=? '
        'AND (since IS NULL OR since<=?) AND (until IS NULL OR until>=?) '
        'ORDER BY (until IS NULL) ASC, ts DESC LIMIT 32',
        [base, now, now]);
    if (rows.isEmpty) {
      final me = archiverName;
      return _served.contains(base) && me.isNotEmpty ? [me] : const [];
    }
    // A list too long for one packet is said in several of the same moment
    // (XprsMailbox.pieces), the fuller ones first.
    final parts = [
      for (final r in rows)
        if (r['ts'] == rows.first['ts'] && r['until'] == rows.first['until'])
          switch (XprsPacket.parse(r['wire'] as String)) {
            final p? => xprsArchivesCsv(p),
            _ => '',
          }
    ]..sort((a, b) => b.length.compareTo(a.length));
    return {
      for (final h in parts)
        for (final c in h.split(','))
          if (_base(c).isNotEmpty) _base(c)
    }.toList();
  }

  /// Whether [baseCallsign] currently has an active declaration naming us —
  /// the admission ticket for its Reticulum-borne traffic (§12.3). A visitor
  /// this station serves is declared by the offer it accepted
  /// ([servesVisitor]): its mail is admitted the same way.
  bool hasActiveDecl(String baseCallsign, {int? nowMs}) {
    final db = _db;
    if (db == null) return false;
    // Somebody the owner did not let in (XprsArchiverAccess) has no ticket,
    // whatever they declared: their declaration stays recorded for routing
    // and counts again the day they are let in.
    if (!XprsArchiverAccess.instance.admits(baseCallsign)) return false;
    if (_served.contains(_base(baseCallsign))) return true;
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final standing = _standing;
    if (standing != null && !_declaredAt.containsKey(_base(baseCallsign))) {
      // Every declaration somebody ever made was read for each packet of
      // theirs: 250 ms for the first one after a start (TANK2, app
      // performance.md 8.69). Who stands is read by the reading thread, again
      // when it is due; whoever declared something since is looked up below.
      if (now - _coHeldAtMs >= _coHeldFor.inMilliseconds) {
        unawaited(warmCoHeld());
      }
      return standing.contains(_base(baseCallsign));
    }
    // pos>=0: only declarations that NAME US are an admission ticket --
    // the table now also holds everyone else's declarations for routing
    // (holdersFor above), and those must not open the door.
    return db.select(
        'SELECT 1 FROM mailbox_decl WHERE fromc=? AND pos>=0 '
        'AND (since IS NULL OR since<=?) AND (until IS NULL OR until>=?) '
        'LIMIT 1',
        [_base(baseCallsign), now, now]).isNotEmpty;
  }

  /// Everybody whose declaration names this station and another archive: who
  /// [XprsTriplicate] looks after. Read from [coHeld], so asked per packet.
  /// Before the first reading there is nobody: what is missed then is found by
  /// the comparison.
  Set<String> get coHeldPeople {
    if (_coHeld == null && readsOffThread) {
      unawaited(warmCoHeld());
      return const {};
    }
    final m = coHeld();
    if (!identical(m, _coHeldFrom)) {
      _coHeldFrom = m;
      _coHeldPeople = {for (final s in m.values) ...s};
    }
    return _coHeldPeople;
  }

  Map<String, Set<String>>? _coHeldFrom;
  Set<String> _coHeldPeople = const {};

  /// The newest declaration of [call] as it was signed, or null.
  String? declarationOf(String call) {
    final db = _db;
    if (db == null) return null;
    final r = db.select(
        'SELECT wire FROM mailbox_decl WHERE fromc=? ORDER BY ts DESC LIMIT 1', [_base(call)]);
    return r.isEmpty ? null : r.first['wire'] as String;
  }

  /// The kinds a person's archives compare (12.9.9): their words, their mail
  /// and what is said of both.
  static const Set<String> copyKinds = {'message', 'reaction', 'status', 'blog'};

  /// Whether [p] is one of the records the archives of a person all have:
  /// signed (or a part of a signed one), let onto the internet by its scope,
  /// and no e-mail, which stays with its gateway.
  static bool isCopied(XprsPacket p) =>
      copyKinds.contains(p.type) &&
      (p.has('sig') || p.has('n')) &&
      !(p['f'] ?? '').contains('@') &&
      !(p['d'] ?? '').contains('@') &&
      xprsReachAdmits(xprsScopeReach(p), XprsReach.global);

  final Map<String, bool> _copiedMemo = {};

  /// The identifiers of the records of [person] held here, said between
  /// [sinceMs] and [untilMs], by their own date: the same list at every
  /// archive that has them all.
  ///
  /// A page at a time, oldest first (the order of the index: newest first took
  /// seventeen times as long), with a turn of the event loop after each. The
  /// archive is on the thread that serves everybody, and one person of 45,000
  /// records held it for 1.3 s (320,000 records, 2026-12-29).
  Future<List<(String, int)>> copiesOf(String person,
      {required int sinceMs, required int untilMs, int limit = 20000}) async {
    final who = _base(person);
    if (_db == null || who.isEmpty) return const [];
    flushBeforeRead(nowMs: DateTime.now().millisecondsSinceEpoch);
    final out = <String, int>{};
    for (final col in const ['fromc', 'toc']) {
      for (final t in copyKinds) {
        var from = sinceMs, page = _copyPage;
        while (out.length < limit) {
          final db = _db;
          if (db == null) return const []; // closed meanwhile
          final rows = db.select(
              'SELECT id, pts, wire FROM packets WHERE $col = ? AND type = ? '
              'AND pts >= ? AND pts < ? ORDER BY pts ASC LIMIT ?',
              [who, t, from, untilMs, page]);
          for (final r in rows) {
            final id = r['id'] as String;
            // A packet never changes, so it is read once, not at every comparison.
            var yes = _copiedMemo[id];
            if (yes == null) {
              final p = XprsPacket.parse(r['wire'] as String);
              yes = p != null && isCopied(p);
              if (_copiedMemo.length >= 20000) _copiedMemo.remove(_copiedMemo.keys.first);
              _copiedMemo[id] = yes;
            }
            if (yes) out[id] = r['pts'] as int;
          }
          if (rows.length < page) break;
          await Future<void>.delayed(Duration.zero);
          // On from the last date, which more records may share: read again,
          // and in a larger page when one date fills this one.
          final last = rows.last['pts'] as int;
          page = last == from ? page * 4 : _copyPage;
          from = last;
        }
      }
    }
    return [for (final e in out.entries) (e.key, e.value)];
  }

  static const int _copyPage = 200;

  /// The newest active declaration of each torrent (`X6`, 10.11) held here.
  Iterable<XprsPacket> torrentDeclarations({int limit = 20000, int? nowMs}) sync* {
    final db = _db;
    if (db == null) return;
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    var last = '';
    // A range of the index on the author, newest first within each.
    for (final r in db.select(
        "SELECT fromc, wire FROM mailbox_decl WHERE fromc >= 'X6' AND fromc < 'X7' "
        'AND (since IS NULL OR since<=?) AND (until IS NULL OR until>=?) '
        'ORDER BY fromc, (until IS NULL) ASC, ts DESC LIMIT ?', [now, now, limit])) {
      if (r['fromc'] == last) continue;
      last = r['fromc'] as String;
      if (XprsPacket.parse(r['wire'] as String) case final p?) yield p;
    }
  }

  /// The newest `t:identity` of each torrent held here: its key and its name.
  Iterable<XprsPacket> torrentIdentities({int limit = 20000}) sync* {
    final db = _db;
    if (db == null) return;
    var last = '';
    for (final r in db.select(
        "SELECT fromc, wire FROM packets WHERE fromc >= 'X6' AND fromc < 'X7' "
        "AND type = 'identity' ORDER BY fromc, pts DESC LIMIT ?", [limit])) {
      if (r['fromc'] == last) continue;
      final p = XprsPacket.parse(r['wire'] as String);
      if (p == null || p.has('idtype')) continue;
      last = r['fromc'] as String;
      yield p;
    }
  }

  /// The holders of the same people, read from the active declarations that
  /// name this station (12.9.9): for each other holder, the people who named
  /// both. A person's archives keep each other in step through it: each asks
  /// the others for what they hold of the people they share, and each serves
  /// the others exactly that. Read again at most every [_coHeldFor], so a
  /// busy archive does not parse its declarations for every history ask;
  /// a new partner waits that long at most. Bounded by [caredForCalls]'
  /// ceiling, one parse per declaration.
  Map<String, Set<String>> coHeld({int? nowMs}) {
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final held = _coHeld;
    if (held != null && now - _coHeldAtMs < _coHeldFor.inMilliseconds) {
      return held;
    }
    if (_db == null) return const {};
    // A statement per person: 470 ms for the list of a phone, in the middle
    // of receiving a message (TANK2, 2027-01-01). Whoever asks meanwhile gets
    // the list as it was.
    if (held != null && readsOffThread) {
      unawaited(warmCoHeld());
      return held;
    }
    final out = <String, Set<String>>{};
    for (final person in _declarers(now)) {
      _addCoHeld(out, person, now);
    }
    _coHeldAtMs = now;
    return _coHeld = out;
  }

  Future<void>? _coHeldWarming;

  /// [coHeld] is there: for whoever can wait for the first reading.
  Future<void> coHeldReady() async {
    if (_coHeld == null && readsOffThread) await warmCoHeld();
  }

  /// Read [coHeld] in slices of 8 ms with a turn for everybody else between
  /// them: before the first packet needs it, and each time it is due again.
  Future<void> warmCoHeld() => _coHeldWarming ??= () async {
        // A turn first: this may not end before it is kept as the one running.
        await Future<void>.delayed(Duration.zero);
        try {
          if (_db == null) return;
          final gen = _gen;
          final now = DateTime.now().millisecondsSinceEpoch;
          // Named meanwhile ([_wasNamed]): read once more soon, as asked.
          final named = _namedCount;
          final out = <String, Set<String>>{};
          // Who named whom is read by the reading thread: the list of who
          // declared anything is one statement, 150 to 360 ms of it on a
          // phone, whatever the slices after it (TANK2, 2027-01-01).
          final read = readsOffThread ? await _holdersLater(now) : null;
          if (gen != _gen) return; // closed meanwhile
          // '' says that the list was cut: then nobody is refused by it.
          _standing = read == null || read.remove('') != null ? null : {...read.keys};
          // The writer files within [_writeBehind]: what is younger than that
          // may not have been there to read.
          _declaredAt.removeWhere(
              (_, at) => at < now - _writeBehind.inMilliseconds * 3);
          final access = XprsArchiverAccess.instance;
          final sw = Stopwatch()..start();
          for (final person in read?.keys ?? _declarers(now)) {
            if (read == null) {
              _addCoHeld(out, person, now);
            } else if (access.admits(person)) {
              _noteCoHeld(out, person, read[person]!);
            }
            if (sw.elapsedMilliseconds < 8) continue;
            await Future<void>.delayed(Duration.zero);
            if (gen != _gen) return; // closed meanwhile
            sw.reset();
          }
          _coHeldAtMs = named == _namedCount
              ? now
              : now - _coHeldFor.inMilliseconds + 15000;
          _coHeld = out;
        } finally {
          _coHeldWarming = null;
        }
      }();

  void _addCoHeld(Map<String, Set<String>> out, String person, int now) =>
      _noteCoHeld(out, person, holdersFor(person, nowMs: now));

  /// [holdersFor], read by the reading thread for whoever can wait. Nobody is
  /// an answer only after looking here too: a declaration taken a moment ago
  /// may not be in the file yet, and a look that finds nothing costs little.
  Future<List<String>> holdersForLater(String baseCallsign) async {
    if (_db == null || !readsOffThread) return holdersFor(baseCallsign);
    final gen = _gen;
    final w = await _readerWorker();
    if (gen != _gen) return const [];
    final got = await w?.call('holdersOf', baseCallsign);
    if (gen != _gen) return const [];
    if (got is List && got.isNotEmpty) return got.cast<String>();
    if (w != null && !w.alive) _reader = null;
    return holdersFor(baseCallsign);
  }

  /// Everybody whose declaration stands and names this station, with the
  /// archives it names, read by the reading thread; null when it is not there.
  Future<Map<String, List<String>>?> _holdersLater(int now) async {
    final gen = _gen;
    final w = await _readerWorker();
    if (w == null || gen != _gen) return null;
    final got = await w.call('holders', now);
    if (got is! Map) {
      if (!w.alive && gen == _gen) _reader = null;
      return null;
    }
    return {
      for (final e in got.entries) e.key as String: (e.value as List).cast<String>()
    };
  }

  void _noteCoHeld(Map<String, Set<String>> out, String person, List<String> holders) {
    for (final c in holders) {
      if (c == person || _isMe(c)) continue;
      (out[c] ??= <String>{}).add(person);
    }
  }

  bool _isMe(String base) =>
      base == _base(archiverName) ||
      base == _selfBase ||
      selfAlsoKnownAs.any((n) => _base(n) == base);

  /// Who named this station in a declaration that stands, and is let in.
  List<String> _declarers(int now) {
    final access = XprsArchiverAccess.instance;
    return [for (final p in _named(now)) if (access.admits(p)) p];
  }

  Set<String> _named(int now) {
    final db = _db;
    final seen = <String>{};
    _namedCut = false;
    if (db == null) return seen;
    // Newest active declaration per person, as holdersFor reads it: by its
    // index, all the packets of a long list, the ones not naming us too.
    final rows = db.select(
        'SELECT fromc FROM mailbox_decl WHERE pos>=0 '
        'AND (since IS NULL OR since<=?) AND (until IS NULL OR until>=?) '
        'ORDER BY fromc, (until IS NULL) ASC, ts DESC LIMIT 4000',
        [now, now]);
    for (final r in rows) {
      seen.add(r['fromc'] as String);
    }
    _namedCut = rows.length >= 4000;
    return seen;
  }

  /// [_named] left some out.
  bool _namedCut = false;

  Map<String, Set<String>>? _coHeld;
  int _coHeldAtMs = 0;

  /// Everybody whose declaration stands and names this station, as the reading
  /// thread last read it ([warmCoHeld]); null before that, and where nothing
  /// is read on a thread.
  Set<String>? _standing;

  /// Who declared or took back something since then, and when: what the writer
  /// made of it (the signature is checked there) is looked up.
  final Map<String, int> _declaredAt = {};
  static const Duration _coHeldFor = Duration(minutes: 5);

  /// Whether the newest declaration of [call] names this station among its
  /// archives (9.12): a person's, a station's or a torrent's (10.11).
  bool namesUs(String call, {int? nowMs}) {
    final me = {
      for (final n in [archiverName, selfCallsign, ...selfAlsoKnownAs]) _base(n),
    }..remove('');
    return holdersFor(_base(call), nowMs: nowMs).any(me.contains);
  }

  int _namedCount = 0;

  void _wasNamed(String call) {
    _namedCount++;
    // Who shares whom is read again soon, not in five minutes: a person who
    // just chose this archive is looked after from their first words on.
    final soon = DateTime.now().millisecondsSinceEpoch -
        _coHeldFor.inMilliseconds + 15000;
    if (_coHeldAtMs > soon) _coHeldAtMs = soon;
    onNamed?.call(call);
  }

  /// A declaration was taken, whomever it names: whose.
  void Function(String call)? onDeclared;

  /// A verified declaration that names this station was taken: whose.
  void Function(String call)? onNamed;

  /// The people whose words and mail [holder] may be served here as their
  /// other holder (12.9.9): they named both this station and [holder].
  Set<String> sharedWith(String holder, {int? nowMs}) =>
      coHeld(nowMs: nowMs)[_base(holder)] ?? const {};

  /// The other holders of the people this station holds for, those shared
  /// with the most people first (12.9.9): the archives this one keeps in
  /// step with.
  ///
  /// Whoever cannot wait gets nobody before the first reading, which the start
  /// does on the archive's thread: read here it held the thread that draws for
  /// 560 ms, for a status answer (TANK2, app performance.md 8.69).
  List<String> partners({int? nowMs, int max = 32}) {
    if (_coHeld == null && readsOffThread) {
      unawaited(warmCoHeld());
      return const [];
    }
    final e = coHeld(nowMs: nowMs).entries.toList()
      ..sort((a, b) => b.value.length != a.value.length
          ? b.value.length.compareTo(a.value.length)
          : a.key.compareTo(b.key));
    return [for (final x in e.take(max)) x.key];
  }

  /// For a test: read the declarations again on the next ask.
  void debugForgetCoHeld() => _coHeld = null;

  /// Test seam: how many declarations of [call] are kept.
  int debugDeclsOf(String call) =>
      _db?.select('SELECT COUNT(*) c FROM mailbox_decl WHERE fromc = ?',
          [_base(call)]).first['c'] as int? ??
      0;

  int get declCount {
    final db = _db;
    if (db == null) return 0;
    return db.select('SELECT COUNT(*) c FROM mailbox_decl').first['c'] as int;
  }

  /// How many stations are cared for here: distinct declarers with an active
  /// declaration that NAMES this station (12.9.5), plus the visitors this
  /// station serves through its page and who have not declared yet (one
  /// station counted once). This is the archiver's load, and what sets its
  /// `room:` (13.0.2).
  int caredFor({int? nowMs}) {
    final db = _db;
    if (db == null) return 0;
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final access = XprsArchiverAccess.instance;
    if (!access.closed && access.blocked.isEmpty) {
      return db.select(
          'SELECT COUNT(*) c FROM ('
          'SELECT fromc c FROM mailbox_decl WHERE pos>=0 '
          'AND (since IS NULL OR since<=?) AND (until IS NULL OR until>=?) '
          'UNION SELECT call c FROM served_visitors)',
          [now, now]).first['c'] as int;
    }
    // Only the people let in count (XprsArchiverAccess).
    return caredForCalls(nowMs: now).where(access.admits).length;
  }

  /// Who this archiver keeps for, by callsign: active declarations naming
  /// it and the visitors it serves through its page, whether the owner lets
  /// them in or not (the Archiver page shows both, to let in or put out).
  /// Bounded: an archiver's ceiling is hundreds (`roomStations`).
  List<String> caredForCalls({int? nowMs, int limit = 2000}) {
    final db = _db;
    if (db == null) return const [];
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    return [
      for (final r in db.select(
          'SELECT c FROM ('
          'SELECT fromc c FROM mailbox_decl WHERE pos>=0 '
          'AND (since IS NULL OR since<=?) AND (until IS NULL OR until>=?) '
          'UNION SELECT call c FROM served_visitors) ORDER BY c LIMIT ?',
          [now, now, limit]))
        '${r['c']}',
    ];
  }

  /// The owner put [call] out (XprsArchiverAccess.block): drop what this
  /// archiver kept FOR them, their publications on the strangers' shelf and
  /// the page's offer to be their mailbox. Their declarations stay for
  /// routing (12.8.1) and no longer open any door. Nothing of the owners',
  /// nothing addressed to this station, nothing followed.
  Future<int> forgetDepositor(String call) async {
    final c = _base(call);
    if (c.isEmpty) return 0;
    // A member's words were on the protected shelf (tier 1, XprsArchiverAccess
    // .protects): theirs go too, unless the owner follows them, whose shelf
    // that also is.
    final alsoProtected = !followed.contains(c);
    if (_queues) {
      forgetServed(c);
      _ops.add(['forgetDepositor', c, alsoProtected]);
      final busy = _handing;
      if (busy != null) await busy;
      await flushInSlices();
      return 0;
    }
    return _forgetDepositorNow(c, alsoProtected: alsoProtected);
  }

  int _forgetDepositorNow(String c, {bool alsoProtected = false}) {
    final tiers = alsoProtected ? '(1,2)' : '(2)';
    final db = _db;
    if (db == null) return 0;
    var total = 0;
    try {
      while (true) {
        final ids = [
          for (final r in db.select(
              'SELECT id FROM packets WHERE fromc = ? AND own = 0 AND mine = 0 '
              "AND tier IN $tiers AND type != 'identity' LIMIT 2000",
              [c]))
            r['id'] as String,
        ];
        if (ids.isEmpty) break;
        db.transaction(() {
          for (final id in ids) {
            total += _delete(db,
                'DELETE FROM packets WHERE id = ? AND fromc = ? AND tier IN $tiers',
                [id, c]);
          }
          _saveCounts(db);
        });
        if (ids.length < 2000) break;
      }
    } catch (e) {
      LogService.instance.add('XPRS archive: forgetting $c failed: $e');
    }
    forgetServed(c);
    LogService.instance
        .add('XPRS archive: $c put out, $total of their records dropped');
    return total;
  }

  // ── served visitors (12.7, 12.8.3: the station as a visitor's mailbox) ───

  /// Callsigns in `served_visitors`, mirrored in RAM: the receive funnel asks
  /// [servesVisitor] per directed packet and must not pay a query for it.
  final Set<String> _served = {};

  /// This station offered itself as [call]'s mailbox (WebChatApi
  /// `/api/session`, `offer`), or [call] came back: insert, or refresh `last`.
  /// Where this station stands in a declaration's `hold:` list, under any
  /// name it answers to (the person, or the device's X3: DeviceIdentity),
  /// or -1.
  int _holdPos(XprsPacket p) {
    final hold = xprsArchivesCsv(p)
        .split(',')
        .map(_base)
        .where((c) => c.isNotEmpty)
        .toList();
    for (var i = 0; i < hold.length; i++) {
      final h = hold[i].toUpperCase();
      if (h == _selfBase.toUpperCase() || selfAlsoKnownAs.contains(h)) return i;
    }
    return -1;
  }

  void noteServed(String call, {int? nowMs}) {
    final db = _db;
    final c = _base(call);
    if (db == null || c.isEmpty) return;
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    if (_queues) {
      _served.add(c);
      _op(['served', c, now]);
      return;
    }
    db.execute(
        'INSERT INTO served_visitors(call,since,last) VALUES(?,?,?) '
        'ON CONFLICT(call) DO UPDATE SET last=excluded.last',
        [c, now, now]);
    _served.add(c);
  }

  /// [call] was heard again through the page: refresh `last` when it is a
  /// visitor this station serves; nothing otherwise (the offer is
  /// [noteServed]'s, made when the station has room).
  void touchServed(String call, {int? nowMs}) {
    final c = _base(call);
    if (!_served.contains(c)) return;
    if (_queues) {
      _touched[c] = nowMs ?? DateTime.now().millisecondsSinceEpoch;
      return;
    }
    _db?.execute('UPDATE served_visitors SET last=? WHERE call=?',
        [nowMs ?? DateTime.now().millisecondsSinceEpoch, c]);
  }

  /// Is [call] a visitor this station is the mailbox of? One set lookup.
  bool servesVisitor(String call) => _served.contains(_base(call));

  /// Every served visitor: callsign, when the offer was made, when last seen.
  List<({String call, int sinceMs, int lastMs})> servedVisitors(
      {int max = 10000}) {
    final db = _db;
    if (db == null) return const [];
    return [
      for (final r in db.select(
          'SELECT call,since,last FROM served_visitors ORDER BY last DESC '
          'LIMIT ?',
          [max]))
        (
          call: r['call'] as String,
          sinceMs: (r['since'] as num).toInt(),
          lastMs: (r['last'] as num).toInt(),
        ),
    ];
  }

  /// Forget [call] as a served visitor (its declaration now names somebody
  /// else, or the operator said so). Its archived mail stays where it is.
  void forgetServed(String call) {
    final c = _base(call);
    if (_queues) {
      _served.remove(c);
      _touched.remove(c);
      _op(['unserved', c]);
      return;
    }
    _db?.execute('DELETE FROM served_visitors WHERE call=?', [c]);
    _served.remove(c);
  }

  /// The lines of this station's directory (12.9): every callsign the spool
  /// holds a record from, with the freshest record's own `ts:`, and every
  /// served visitor with when it was last seen. Bounded by [limit]; one
  /// indexed GROUP BY, run by the announcer every ten minutes on a public
  /// archiver and nowhere else.
  /// The authors who said anything at or after [sinceMs], each with the
  /// time of the newest thing they said, newest first, at most [limit]: the
  /// one answer to "who was active" (xprs_activity.dart). A range read on
  /// `said`, never a scan of the spool. An identity announcement is not
  /// something said: an install sends one every thirty minutes by itself. An author whose newest time is
  /// later than [nowMs] plus a few minutes of clock skew is left out: dated
  /// tomorrow, by a wrong clock or on purpose, it would otherwise count as
  /// active for good, since that column only ever moves up.
  ///
  /// `net` is the network a gateway brought the author in from, when the
  /// newest thing held of them came that way and their callsign does not say
  /// it (`aprs`); empty for everybody else. An author heard only on a
  /// simulated radio is left out: that stays on this station.
  List<({String call, int tsMs, String net})> activeSince(int sinceMs,
      {int limit = 5000, int? nowMs}) {
    final db = _db;
    if (db == null) return const [];
    final until = (nowMs ?? DateTime.now().millisecondsSinceEpoch) + _futureSkewMs;
    final out = <({String call, int tsMs, String net})>[];
    for (final r in db.select(
        'SELECT fromc, pts FROM said WHERE pts >= ? AND pts <= ? '
        'ORDER BY pts DESC LIMIT ?',
        [sinceMs, until, limit])) {
      final call = r['fromc'] as String;
      final pts = (r['pts'] as num).toInt();
      var net = '';
      // Only a callsign somebody was issued can have come from a network
      // that does not name itself in it: one keyed read for those.
      if (!_ownPrefix.hasMatch(call) && xprsNetworkOf(call) == null) {
        final c = db.select(
            'SELECT net, pts, sim FROM carried WHERE fromc = ?', [call]);
        if (c.isNotEmpty && (c.first['pts'] as num).toInt() >= pts) {
          if ((c.first['sim'] as num).toInt() != 0) continue;
          net = c.first['net'] as String;
        }
      }
      out.add((call: call, tsMs: pts, net: net));
    }
    return out;
  }

  /// A callsign XPRS derives from a key (`X1` to `X6`): never carried in.
  static final RegExp _ownPrefix = RegExp(r'^X[1-6]');

  /// How far ahead of its arrival a packet's own time may be (clock skew).
  static const int _futureSkewMs = 5 * 60 * 1000;

  /// The newest time this archive holds a packet from each callsign, never
  /// later than now: the weekly pass that keeps the callsign leases' year
  /// counting from the last time a callsign was heard (XprsPeople.heardAt).
  /// One row per callsign from the table kept at flush, not a scan of the
  /// spool. The spool keeps nothing signed by a key that does not hold its
  /// callsign (dropped as forged), so these are the holder or unsigned.
  Map<String, int> lastHeardByCallsign({int limit = 100000, int? nowMs}) {
    final db = _db;
    if (db == null) return const {};
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    return {
      for (final r in db.select(
          'SELECT fromc, pts FROM newest LIMIT ?', [limit]))
        r['fromc'] as String: (r['pts'] as num).toInt() > now
            ? now
            : (r['pts'] as num).toInt(),
    };
  }

  List<XprsDirectoryEntry> directoryEntries({int limit = 10000}) {
    final db = _db;
    if (db == null) return const [];
    final out = <String, int>{};
    for (final r in db.select(
        'SELECT fromc, pts m FROM newest ORDER BY fromc LIMIT ?', [limit])) {
      out[r['fromc'] as String] = (r['m'] as num).toInt();
    }
    for (final v in servedVisitors(max: limit)) {
      final was = out[v.call];
      if (was == null || v.lastMs > was) out[v.call] = v.lastMs;
    }
    final calls = [
      for (final c in out.keys)
        if (!XprsHosting.instance.hides(c)) c
    ]..sort();
    return [
      for (final c in calls.take(limit)) XprsDirectoryEntry(c, out[c]!),
    ];
  }

  // ── reading the spool ─────────────────────────────────────────────────────

  /// Archived packets, newest first by the packet's own timestamp — the order
  /// a `cmd:history` replay airs them in (§25.2.1). [only] matches sender or
  /// addressee. One row past [limit] is never returned; the responder asks
  /// for limit+1 itself to learn whether more exists.
  /// What counts as conversation: the default a radio replay serves when the
  /// asker named no `kind:`. A person catching up wants what was SAID, and a
  /// twelve-record page spent on presence beacons reaches none of it.
  static const Set<String> kXprsTalk = {
    'message', 'reaction', 'blog', 'event', 'warning', 'sos', 'info', 'status',
  };

/// How many records of [types] the archive holds, without building any.
  ///
  /// [query] materialises a Dart Map per row INCLUDING the wire, so asking it
  /// for a count means allocating the page to throw it away. A caller that
  /// wanted `.length` of a thousand-row page ran that once a minute on the
  /// main isolate, forever, on the device with the biggest archive -- which is
  /// megabytes of garbage a minute to learn one integer, and is what an
  /// out-of-memory on a busy archiver looks like from the inside
  /// (docs/performance.md 4.2: the drains are cheap calls in hot loops, not
  /// expensive algorithms).
  ///
  /// [undirected] counts only what carries no `d:` (publications), which is
  /// all a stranger on a hotspot may be told the size of.
  int countOf({List<String>? types, bool undirected = false}) {
    if (_db == null) return 0;
    final want = types == null || types.isEmpty ? null : types.toSet();
    var n = 0;
    _counts.forEach((k, c) {
      final parts = k.split('|');
      if (want != null && !want.contains(parts[0])) return;
      if (undirected && parts[1] != '1') return;
      n += c[0];
    });
    return n;
  }

    List<Map<String, dynamic>> query({
    int? sinceMs,
    int? untilMs,
    String? only,
    List<String>? types,
    List<String>? to,
    int limit = 200,
    String? rankFor,
    /// Answer only from this station's OWN traffic.
    ///
    /// What a private station serves a stranger (XPRS.md 12: it "serves its
    /// own publications to whoever asks over the radio"). Serving the followed
    /// shelf as well would publish the follow list, which 16.2 keeps on the
    /// device.
    bool ownOnly = false,
    /// Exactly this author, bare callsign, on idx_pk_from. [only] is the
    /// wider 12.6 question (author, addressee or a `hears:` list) and a scan;
    /// "what did this device say" is this one.
    String? from,
    /// Every author whose callsign says it is this kind (xprs_presence.dart),
    /// by the kind's prefix on the same index. A kind without one prefix (a
    /// station: X2, X3 or a licence) selects nothing.
    XprsKind? fromKind,
    /// Only what may be offered to this asker (XPRS.md 12.1): publications
    /// (no `d:`), mail to or from it, and group traffic, whose membership is
    /// the group's own business (10.9.3). Anybody else's mail is held for its
    /// addressee and "never offered to a third party".
    String? mailFor,
    bool fromEmail = false,
    bool toEmail = false,
    /// Only what these people said or were sent (12.9.9): rows whose author
    /// or addressee is one of them. What a person's other holder is served.
    /// At most 500 callsigns; more selects nothing.
    Set<String>? about,
    /// One chat room (XPRS.md 9.11): `local`, `regional` or `global`, by the
    /// scope word its author wrote before `m:`. Global is everything that is
    /// neither local nor regional (no scope, `scope:global`, a country). The
    /// web chat asks a room at a time so that one busy room cannot fill the
    /// whole window (spec/API-HTTP.md, `room`). Combine with [to] = [''] for
    /// the undirected traffic a room shows.
    String? room,
    /// Exactly one packet, by its section 5 identifier: the primary key, so
    /// one row and no scan. What a message's Info page reads to say how that
    /// message travelled (its wire, `via:`, bearer, signal, when it was heard
    /// and how many copies collapsed onto it).
    String? id,
    /// Leave out corrections (7.8.1, `edit:`): for a caller that puts each
    /// beside the message it corrects ([correctionsIn]).
    bool corrections = true,
  }) {
    // A query that walks a long index range reads every row it passes
    // (filters such as [about] and [mailFor] are not in any index), so an
    // answer of three rows can cost the whole window. Said once it takes
    // 200 ms, with its shape, because nothing else names it (performance.md
    // 8.32: counters first).
    final sw = Stopwatch()..start();
    final rows = _query(
        sinceMs: sinceMs,
        untilMs: untilMs,
        only: only,
        types: types,
        to: to,
        limit: limit,
        rankFor: rankFor,
        ownOnly: ownOnly,
        from: from,
        fromKind: fromKind,
        mailFor: mailFor,
        fromEmail: fromEmail,
        toEmail: toEmail,
        about: about,
        room: room,
        id: id,
        corrections: corrections);
    final ms = sw.elapsedMilliseconds;
    if (ms >= 200) {
      LogService.instance.add('perf: archive query took ${ms}ms${_isReader ? ' on its own thread' : ''} '
          '(rows=${rows.length} limit=$limit types=${types?.join(',')} '
          'since=${sinceMs != null} until=${untilMs != null} '
          'only=${only ?? ''} from=${from ?? ''} to=${to?.join(',')} '
          'own=$ownOnly mailFor=${mailFor != null} '
          'about=${about?.length ?? 0} room=${room ?? ''} '
          'kind=${fromKind?.name ?? ''} rank=${rankFor != null})');
    }
    return rows;
  }

  // ── Reading on a thread of its own ──────────────────────────────────────

  /// This instance IS the reading thread's archive ([_ArchiveReader]).
  bool _isReader = false;
  Future<StoreWorker?>? _reader;
  String _path = '';

  /// Asks answered by the thread since the last [drainReaderStats], the
  /// milliseconds they took there, and the slowest.
  static int _readerAsks = 0, _readerMs = 0, _readerSlowest = 0;
  static ({int asks, int ms, int slowest}) drainReaderStats() {
    final s = (asks: _readerAsks, ms: _readerMs, slowest: _readerSlowest);
    _readerAsks = _readerMs = _readerSlowest = 0;
    return s;
  }

  /// [query] for whoever can wait for the answer: read on a thread of its own,
  /// so that nobody else waits for the disk (app performance.md 8.65). The
  /// thread starts with the first ask. Where there are no threads (the web, a
  /// store without a writer thread) the same rows are read here.
  Future<List<Map<String, dynamic>>> queryLater({
    int? sinceMs,
    int? untilMs,
    List<String>? types,
    List<String>? to,
    String? from,
    bool fromEmail = false,
    bool toEmail = false,
    int limit = 60,
  }) =>
      askLater(XprsArchiveAsk(
          sinceMs: sinceMs,
          untilMs: untilMs,
          types: types,
          to: to,
          from: from,
          fromEmail: fromEmail,
          toEmail: toEmail,
          limit: limit));

  /// Are questions read on a thread of their own here ([askLater])?
  bool get readsOffThread => offThreadWrites && !_isWriter && !_isReader;

  /// [q] answered here.
  List<Map<String, dynamic>> ask(XprsArchiveAsk q) => query(
      sinceMs: q.sinceMs,
      untilMs: q.untilMs,
      only: q.only,
      types: q.types,
      to: q.to,
      from: q.from,
      mailFor: q.mailFor,
      ownOnly: q.ownOnly,
      fromEmail: q.fromEmail,
      toEmail: q.toEmail,
      about: q.about,
      room: q.room,
      corrections: q.corrections,
      limit: q.limit);

  /// [q] answered by the reading thread ([queryLater]).
  Future<List<Map<String, dynamic>>> askLater(XprsArchiveAsk q) async {
    if (_db == null) return const [];
    if (readsOffThread) {
      final gen = _gen;
      final w = await _readerWorker();
      if (gen != _gen) return const []; // closed meanwhile
      final got = await w?.call('query', {
        ...q.toMap(),
        'typeIndex': _typeIndex,
        'callTypeIndex': _callTypeIndex,
        'heardBy': _heardBy,
        'roomList': _roomList,
        // Whose rows are our own: the thread has no profile to ask.
        'names': q.ownOnly ? _ownNames().toList() : const <String>[],
      });
      if (gen != _gen) return const [];
      if (got is List && got.length == 2) {
        final ms = got[0] as int;
        _readerAsks++;
        _readerMs += ms;
        if (ms > _readerSlowest) _readerSlowest = ms;
        return [for (final r in got[1] as List) (r as Map).cast<String, dynamic>()];
      }
      // It ended: the next ask starts another.
      if (w != null && !w.alive) _reader = null;
    }
    return ask(q);
  }

  Future<StoreWorker?> _readerWorker() => _reader ??= startStoreWorker(
      _path, storeSecretFor(_path), _ArchiveReader.open,
      name: 'xprs-archive-reader');

  /// Have the newest [limit] of [types], to anybody, in memory before somebody
  /// who cannot wait asks for them (a wapp's page): read by the reading thread,
  /// kept as [_query] keeps its own. What is filed or deleted while it is read
  /// counts. With [room], the newest of that chat room instead.
  Future<void> warmNewest(List<String> types,
      {int limit = _roomRowsMax, String room = ''}) async {
    if (!readsOffThread || types.isEmpty || limit > _roomRowsMax) return;
    if (room.isEmpty ? !_typeIndex : !_roomList) return;
    final to = room.isEmpty ? null : const [''];
    final key = _standingKey(types, to, room, limit);
    if (_rooms.containsKey(key) || _warming.containsKey(key)) return;
    final held = _warming[key] =
        _RoomRows(room, types.toSet(), to?.toSet(), const [], limit);
    final gen = _gen;
    try {
      final rows = await askLater(XprsArchiveAsk(
          types: types,
          to: to,
          room: room.isEmpty ? null : room,
          limit: limit));
      // Closed, or one of them deleted meanwhile: the next ask reads.
      if (gen != _gen || !identical(_warming[key], held) || _rooms.containsKey(key)) return;
      held
        ..whole = rows.length < limit
        ..rows = [
          for (final r in rows)
            if (!held.lost.contains(r['id'])) ((r['ts'] as int) * 1000, r)
        ];
      if (_rooms.length >= _roomsMax) _rooms.remove(_rooms.keys.first);
      _rooms[key] = held;
    } finally {
      if (identical(_warming[key], held)) _warming.remove(key);
    }
  }

  final Map<String, _RoomRows> _warming = {};

  /// The names our own rows are filed under. On the reading thread, as the
  /// asking side said.
  Set<String>? _readerNames;
  Set<String> _ownNames() =>
      _readerNames ??
      {
        if (_selfBase.isNotEmpty) _selfBase.toUpperCase(),
        ...selfAlsoKnownAs,
        if (archiverName.isNotEmpty) _base(archiverName).toUpperCase(),
      };

  /// What was filed after [after], in the order it was filed, whenever it was
  /// written: how a reader that keeps its place reads each row once, instead
  /// of the newest hundred again at every look. [types]: those alone.
  ///
  /// `next` is the place to ask from next time; `more` when there is more to
  /// read now ([limit] rows, or [walk] rows of any type passed). `reset`: this
  /// archive does not know the place (a first ask, or the store was made
  /// anew), so nothing is answered, and `next` is where it ends now.
  ///
  /// The place is in the file and holds over a restart; [filedAfter] knows
  /// the last thousand rows of this run, for a page that asks every second.
  ({List<Map<String, dynamic>> rows, int next, bool more, bool reset})
      filedSince(int after,
          {List<String>? types, int limit = 60, int walk = 2000}) {
    final db = _db;
    if (db == null) return (rows: const [], next: after, more: false, reset: false);
    // By rowid, the order of filing: a range, never a walk of the spool.
    final top = (db
            .select('SELECT rowid AS seq FROM packets ORDER BY rowid DESC LIMIT 1')
            .firstOrNull?['seq'] as int?) ??
        0;
    if (after < 0 || after > top) {
      return (rows: const [], next: top, more: false, reset: true);
    }
    final to = math.min(top, after + walk);
    final want = types ?? const <String>[];
    final lim = limit.clamp(1, 200);
    final got = db.select(
        'SELECT rowid AS seq,id,ts,pts,type,fromc,toc,bearer,rssi,mine,own,sig,heard,wire '
        'FROM packets WHERE rowid > ? AND rowid <= ? '
        '${want.isEmpty ? '' : 'AND type IN (${List.filled(want.length, '?').join(',')}) '}'
        'ORDER BY rowid LIMIT ?',
        [after, to, ...want, lim]);
    final next = got.length < lim ? to : got.last['seq'] as int;
    return (
      rows: [for (final r in got) _rowOf(r)],
      next: next,
      more: next < top,
      reset: false,
    );
  }

  /// The most (person, type) pairs answered by an index range each.
  static const int _aboutRangesMax = 60;

  /// Asks about people answered that way, for the tests.
  int aboutAsks = 0;

  List<Map<String, dynamic>> _query({
    int? sinceMs,
    int? untilMs,
    String? only,
    List<String>? types,
    List<String>? to,
    required int limit,
    String? rankFor,
    required bool ownOnly,
    String? from,
    XprsKind? fromKind,
    String? mailFor,
    bool fromEmail = false,
    bool toEmail = false,
    Set<String>? about,
    String? room,
    String? id,
    bool corrections = true,
  }) {
    final db = _db;
    if (db == null) return const [];
    // A room's newest rows, asked for again and again by every page that is
    // open on it: answered from what the last ask found plus what was filed
    // since ([_rooms]).
    final lim = limit.clamp(1, 1000);
    String? roomKey;
    // (With no room: the newest undirected rows of some types, the page's
    // other standing question: one idx_pk_type range per type, below, once
    // the index exists.)
    if (id == null &&
        // The reading thread is not told what was filed since.
        !_isReader &&
        corrections &&
        untilMs == null &&
        !ownOnly &&
        only == null &&
        rankFor == null &&
        fromKind == null &&
        mailFor == null &&
        !fromEmail &&
        !toEmail &&
        about == null &&
        (from == null || from.trim().isEmpty) &&
        // To anybody: the newest of some types, on their index. Check-in asks
        // for its events so at each opening and for each list, and each was
        // read again: 229 ms before its first picture (TANK2, 2027-01-01).
        (to != null || _typeIndex) &&
        types != null &&
        types.isNotEmpty &&
        // A page of a few hundred rows is kept; a thousand-row ask is not a
        // standing question, and twelve of those would be megabytes of
        // packets held for nobody (performance.md 8.7).
        lim <= _roomRowsMax) {
      // What is newer than a date is the head of a kept answer that reaches
      // back to it, whatever its length: a room opened again asks from its
      // newest line on.
      if (sinceMs == null) {
        roomKey = _standingKey(types, to, room ?? '', lim);
      }
      var held = sinceMs == null
          // The newest forty are the head of the newest two hundred.
          ? _rooms[roomKey] ?? _reachingTo(types, to, room ?? '', lim, 0)
          : _reachingTo(types, to, room ?? '', lim, sinceMs);
      // It lost rows since it was read: it no longer says the newest [lim].
      if (sinceMs == null &&
          held != null &&
          !held.whole &&
          held.rows.length < lim) {
        held = null;
      }
      if (held != null) {
        roomHits++;
        if (held.fresh.isNotEmpty) {
          final ids = held.fresh.toList();
          held.fresh.clear();
          final got = db.select(
              'SELECT id,ts,pts,type,fromc,toc,bearer,rssi,mine,own,sig,heard,wire '
              'FROM packets WHERE id IN (${List.filled(ids.length, '?').join(',')}) '
              'LIMIT ?',
              [...ids, ids.length]);
          final byId = {for (final r in held.rows) r.$2['id']: r};
          // Older than what is held, with others between that are not.
          final floor = held.whole || held.rows.isEmpty ? null : held.rows.last.$1;
          for (final r in got) {
            if (floor != null && (r['pts'] as int) < floor) continue;
            byId[r['id']] = (r['pts'] as int, _rowOf(r));
          }
          held.rows = byId.values.toList()
            ..sort((a, b) => b.$1.compareTo(a.$1));
          if (held.rows.length > held.limit) {
            held.rows.length = held.limit;
            held.whole = false;
          }
        }
        return [
          for (final r in held.rows
              .takeWhile((r) => sinceMs == null || r.$1 >= sinceMs)
              .take(lim))
            Map.of(r.$2)
        ];
      }
    }
    final where = StringBuffer('1=1');
    final args = <Object?>[];
    if (id != null && id.trim().isNotEmpty) {
      where.write(' AND id = ?');
      args.add(id.trim().toLowerCase());
    }
    if (room != null && room.isNotEmpty) {
      // The header is the wire up to ` m:`, padded so ` scope:local ` matches
      // at its end too; text after m: never decides the room.
      const head = "(substr(wire, 1, instr(wire || ' m:', ' m:')) || ' ')";
      const local = "instr($head, ' scope:local ') > 0";
      const regional = "instr($head, ' scope:regional ') > 0";
      switch (room) {
        case 'local':
          where.write(' AND $local');
        case 'regional':
          where.write(' AND $regional');
        case 'global':
          where.write(' AND NOT ($local) AND NOT ($regional)');
        default:
          return const [];
      }
    }
    if (ownOnly) where.write(' AND own = 1');
    // Written by an e-mail address: the `@` in `f:`, which stands before
    // `d:` (the column holds a callsign, cut at a dash).
    if (fromEmail) {
      where.write(" AND instr(substr(wire, 1, instr(wire, ' d:')), '@') > 0");
    }
    // Written to one: the `@` in the word after ` d:`.
    if (toEmail) {
      where.write(" AND instr(wire, ' d:') > 0 AND "
          "instr(substr(wire, instr(wire, ' d:') + 3, "
          "instr(substr(wire, instr(wire, ' d:') + 3) || ' ', ' ')), '@') > 0");
    }
    if (from != null && from.trim().isNotEmpty) {
      where.write(' AND fromc = ?');
      args.add(_base(from));
    }
    if (about != null) {
      final calls = [for (final c in about) _base(c)]
        ..removeWhere((c) => c.isEmpty);
      if (calls.isEmpty || calls.length > 500) return const [];
      final marks = List.filled(calls.length, '?').join(',');
      where.write(' AND (fromc IN ($marks) OR toc IN ($marks))');
      args
        ..addAll(calls)
        ..addAll(calls);
    }
    if (mailFor != null && mailFor.trim().isNotEmpty) {
      final a = _base(mailFor);
      // An open group's talk (7.3) is nobody's mail: asked for by its name,
      // it is served like a room's. Only a group NAME opens this -- a
      // person's callsign in only: must never let their mail through.
      // A wapp names the group in [to] instead.
      final open = {
        for (final g in [?only, ...?to])
          if (g.trim().toUpperCase() case final og
              when og.isNotEmpty && xprsAddressKind(og) == 'open')
            og
      };
      where.write(" AND (toc = '' OR toc = ? OR fromc = ? "
          "OR (toc >= 'X5' AND toc < 'X6')${' OR toc = ?' * open.length})");
      args
        ..add(a)
        ..add(a)
        ..addAll(open);
    }
    if (fromKind != null) {
      final prefix = xprsKindPrefix(fromKind);
      if (prefix == null) return const [];
      // A range, not GLOB: the same rows, and an index range scan whatever
      // the planner makes of a bound pattern. Callsigns are uppercase ASCII,
      // so 'X4' <= c < 'X5' is exactly the X4 prefix.
      final last = prefix.codeUnitAt(prefix.length - 1);
      where.write(' AND fromc >= ? AND fromc < ?');
      args
        ..add(prefix)
        ..add(prefix.substring(0, prefix.length - 1) +
            String.fromCharCode(last + 1));
    }
    // Ask for the rows you will render, not a page you will sieve.
    //
    // The chat rooms asked for "the newest 48 messages" and filtered on their
    // side, which is a lottery against whatever else the station is doing.
    // Measured on the C61 mid store-and-forward: the newest 48 message rows
    // were ALL this station's own custody re-airs to one absent peer — 343 of
    // the newest 371 spanning five minutes — so of 400 rows fetched, the
    // rooms could render zero, and a group post sat unrendered in the archive
    // for an hour. A destination list makes the window mean something: the
    // empty string is the undirected traffic a scope room reads, a group
    // callsign is that group's room, and idx_pk_to(toc, pts) serves both.
    if (to != null && to.isNotEmpty) {
      where.write(' AND toc IN (${List.filled(to.length, '?').join(',')})');
      args.addAll(to.map((d) => d.trim().isEmpty ? '' : _base(d)));
    }
    // ONE LOOKUP PER TYPE, when nothing narrower applies. A spool is mostly
    // observations, so `type IN (talk)` over the window walked every one of
    // them, and an ask that found nothing walked the whole window (2.5 s per
    // inline history request on the Pi's server, 2026-11-23). On
    // idx_pk_type(type, pts) each type is a range read newest first.
    // An author, a callsign, our own names or a group room already have
    // their own index; undirected traffic (toc = '') is most of the file.
    final byType = _typeIndex &&
        types != null &&
        types.isNotEmpty &&
        types.length <= _typeRangesMax &&
        rankFor == null &&
        !ownOnly &&
        (only == null || only.trim().isEmpty) &&
        (id == null || id.trim().isEmpty) &&
        (from == null || from.trim().isEmpty) &&
        fromKind == null &&
        (to == null || to.every((d) => d.trim().isEmpty));
    // ONE CALLSIGN'S ROWS OF A FEW TYPES: an index range per type, exact.
    // idx_pk_from and idx_pk_to hold everything a callsign ever said or was
    // sent, and a station's is its beacons and the asks addressed to it: of
    // the Pi's 315,000 rows, 189,000 were commands, 44,000 by the station and
    // 54,000 to it. `fromc = ? AND type IN (file)` walked the 44,000 to find
    // seven files (3.5 s on every page that opened its map), `toc = ? AND
    // type IN (service)` the 54,000 to find none (4 s per history request,
    // 2026-11-27). On (fromc, type, pts) and (toc, type, pts) each is the
    // rows asked for and no others (tool/station_asks_time.dart).
    final onlyCall =
        only != null && only.trim().isNotEmpty ? _base(only) : null;
    final ownNames = ownOnly ? _ownNames() : const <String>{};
    final callTyped = _callTypeIndex &&
        types != null &&
        types.isNotEmpty &&
        types.length <= _typeRangesMax &&
        rankFor == null &&
        fromKind == null &&
        (id == null || id.trim().isEmpty) &&
        (onlyCall != null ||
            ownNames.isNotEmpty ||
            (from != null && from.trim().isNotEmpty));
    // WHAT A FEW PEOPLE SAID OR WERE SENT (12.9.9), the same way: an index
    // range per person, side and type. As one OR in a walk of every message
    // of the window it took TANK2 550 ms for one row, on the isolate that
    // draws, each time a partner archive asked (2026-12-26). For many people
    // the walk is one statement where this would be thousands.
    final aboutCalls = <String>{
      if (about != null)
        for (final c in about)
          if (_base(c).isNotEmpty) _base(c)
    };
    final aboutTyped = _callTypeIndex &&
        aboutCalls.isNotEmpty &&
        byType &&
        aboutCalls.length * {...types}.length <= _aboutRangesMax;
    // WHAT WAS SENT TO SOMEBODY, of a few types, the same way: idx_pk_to holds
    // every command and answer addressed to them too, and `toc = ? AND type IN
    // (message)` walked them all: 2.6 s at a login on n5 (2026-12-31).
    final toTyped = _callTypeIndex &&
        types != null &&
        types.isNotEmpty &&
        to != null &&
        to.any((d) => d.trim().isNotEmpty) &&
        {...to}.length * {...types}.length <= _aboutRangesMax &&
        rankFor == null &&
        !callTyped &&
        ownNames.isEmpty &&
        onlyCall == null &&
        fromKind == null &&
        (id == null || id.trim().isEmpty);
    // A caller that only reads conversations (message + reaction) must not
    // have its window eaten by the observation chatter, which outnumbers
    // everything else on a busy bench.
    if (types != null && types.isNotEmpty && !byType && !callTyped && !toTyped) {
      where.write(' AND type IN (${List.filled(types.length, '?').join(',')})');
      args.addAll(types);
    }
    if (!corrections) where.write(" AND wire NOT LIKE '% edit:______ %'");
    if (sinceMs != null) {
      where.write(' AND pts >= ?');
      args.add(sinceMs);
    }
    if (untilMs != null) {
      where.write(' AND pts < ?');
      args.add(untilMs);
    }
    if (aboutTyped) {
      aboutAsks++;
      return _byIndex(db, where, args, [
        for (final c in aboutCalls)
          for (final t in {...types}) ...[
            ('fromc = ? AND type = ?', [c, t], 'idx_pk_ft'),
            ('toc = ? AND type = ?', [c, t], 'idx_pk_tt'),
          ],
      ], lim);
    }
    if (callTyped) {
      final kinds = {...types};
      // [onlyCall] is the 12.6 question: sent by it, addressed to it, or an
      // observation ABOUT it, which names it in `hears:` (see below).
      return _byIndex(db, where, args, [
        if (onlyCall != null) ...[
          for (final t in kinds) ...[
            // Asked of our own rows only (`own = 1`, which no index knows):
            // what somebody else sent is none of them, and is not read.
            if (ownNames.isEmpty || ownNames.contains(onlyCall))
              ('fromc = ? AND type = ?', [onlyCall, t], 'idx_pk_ft'),
            ('toc = ? AND type = ?', [onlyCall, t], 'idx_pk_tt'),
          ],
          if (kinds.contains('observation') && !_heardBy)
            ("type = 'observation' AND instr(wire, ?) > 0", [onlyCall],
                'idx_pk_type'),
        ] else if (ownNames.isNotEmpty)
          // `own = 1` has no index: our rows are the ones under our names.
          for (final n in ownNames)
            for (final t in kinds)
              ('fromc = ? AND type = ?', [n, t], 'idx_pk_ft')
        else
          // `fromc = ?` is in [where] already.
          for (final t in kinds) ('type = ?', [t], 'idx_pk_ft'),
      ], lim, also: [
        if (onlyCall != null && kinds.contains('observation') && _heardBy)
          ..._heardRows(db, where, args, onlyCall, sinceMs, untilMs, lim,
              by: ownNames),
      ]);
    }
    // ONE CALLSIGN, ASKED AS SEPARATE LOOKUPS. `fromc=? OR toc=? OR (an
    // observation naming it)` cannot use idx_pk_from or idx_pk_to, so the
    // planner walked every row in the window: a history request for a
    // callsign this station holds nothing of read a week of a busy spool to
    // answer 404 (2 to 10 s, the Pi's server, 2026-11-23, named by the stall
    // watch). Each half is an indexed range on its own; observations are read
    // only when the ask includes them. Merged here, newest first.
    if (onlyCall != null && rankFor == null) {
      return _byIndex(db, where, args, [
        ('fromc = ?', [onlyCall], null),
        ('toc = ?', [onlyCall], null),
        if ((types == null || types.contains('observation')) && !_heardBy)
          ("type = 'observation' AND instr(wire, ?) > 0", [onlyCall], null),
      ], lim, also: [
        if ((types == null || types.contains('observation')) && _heardBy)
          ..._heardRows(db, where, args, onlyCall, sinceMs, untilMs, lim,
              by: ownNames),
      ]);
    }
    // THIS STATION'S OWN PUBLICATIONS, the same way: `own = 1` has no index,
    // and a stranger's history request is answered from our own rows only,
    // so it walked the whole window to find a handful (7 to 49 s on the Pi's
    // server, each a 404, 2026-11-23). Our rows are the ones under our own
    // names, and idx_pk_from serves each name.
    if (ownNames.isNotEmpty && rankFor == null) {
      return _byIndex(db, where, args,
          [for (final n in ownNames) ('fromc = ?', [n], null)], lim);
    }
    if (onlyCall != null) {
      final c = onlyCall;
      // An observation ABOUT the named callsign has that callsign in its
      // `hears:` list and someone else in `f:` — matching sender/addressee
      // alone made `only:X kind:observation` (12.9.4's bulk-gossip ask, "the
      // signed sightings this station holds about X") return nothing, ever.
      // instr() over the wire is a scan, but one confined to observation
      // rows already narrowed by the type filter and the time window; a
      // substring hit beyond the hears: list adds at worst an extra record
      // to a page, and a sighting informs routing, never compels it
      // (10.6.3).
      where.write(" AND (fromc=? OR toc=? OR "
          "(type='observation' AND instr(wire, ?) > 0))");
      args
        ..add(c)
        ..add(c)
        ..add(c);
    }
    // Relevance bands, newest-first WITHIN each band (25.2.1 keeps newest
    // first; this only decides which newest).
    //
    // Measured on a bench station: the newest 200 records were 120 t:identity,
    // 69 t:observation, 11 t:service and no messages, so a strictly
    // chronological page of twelve is twelve beacons and the conversation is
    // never reached. Ordering by band first costs one CASE and uses the
    // (toc,pts) and (fromc,pts) indexes that already exist.
    var order = 'pts DESC';
    if (rankFor != null && rankFor.trim().isNotEmpty) {
      final me = _base(rankFor);
      final talk = kXprsTalk.map((t) => "'$t'").join(',');
      order = 'CASE '
          // 1. their own mail, either direction
          'WHEN toc=? OR fromc=? THEN 0 '
          // 2. what was said locally
          'WHEN type IN ($talk) THEN 1 '
          // 3. presence and service chatter, which a short page rarely reaches
          'ELSE 2 END, pts DESC';
      args
        ..add(me)
        ..add(me);
    }
    // A ROOM, FROM THE LIST OF ROOMS: the talk sent to nobody that belongs
    // to one room is an index range of `room_of`, each line then one row by
    // its id. Only when nothing else narrows the ask (every other filter
    // was applied to rows this would have to read anyway).
    final viaRoomOf = _roomList &&
        room != null &&
        _roomNames.contains(room) &&
        types != null &&
        types.isNotEmpty &&
        types.every(kXprsTalk.contains) &&
        to != null &&
        to.isNotEmpty &&
        to.every((d) => d.trim().isEmpty) &&
        rankFor == null &&
        !ownOnly &&
        !fromEmail &&
        !toEmail &&
        about == null &&
        fromKind == null &&
        (mailFor == null || mailFor.trim().isEmpty) &&
        (only == null || only.trim().isEmpty) &&
        (id == null || id.trim().isEmpty) &&
        (from == null || from.trim().isEmpty);
    final List<Map<String, Object?>> rows;
    if (viaRoomOf) {
      roomOfAsks++;
      rows = _roomOfRows(db, room, {...types}, sinceMs, untilMs, lim,
          corrections: corrections);
    } else if (byType) {
      // The index is NAMED. Left to choose, zx's planner takes idx_pk_to for
      // `toc = ''` (most of the file) and sorts: 5 s for the forty blog rows
      // of a 315,000-row archive, 3 ms on idx_pk_type (tool/plan_probe.dart).
      // The type index existed for three days and was never the plan.
      //
      // Asked for what was sent to nobody, the type index still walks what
      // was sent to somebody: 38 MB read for a page where (toc, type, pts),
      // which is the rows asked for and no others, reads 27 (n5's archive,
      // 2.3 million rows, nothing cached, 2026-12-30).
      final toNobody = _callTypeIndex && to != null && to.isNotEmpty;
      rows = _byIndexRows(
          db,
          where,
          args,
          [
            for (final t in {...types})
              toNobody
                  ? ("toc = '' AND type = ?", [t], 'idx_pk_tt')
                  : ('type = ?', [t], 'idx_pk_type')
          ],
          lim);
    } else if (toTyped) {
      rows = _byIndexRows(
          db,
          where,
          args,
          [
            for (final d in {for (final d in to) d.trim().isEmpty ? '' : _base(d)})
              for (final t in {...types}) ('toc = ? AND type = ?', [d, t], 'idx_pk_tt')
          ],
          lim);
    } else {
      args.add(lim);
      rows = db.select(
          'SELECT id,ts,pts,type,fromc,toc,bearer,rssi,mine,own,sig,heard,wire '
          'FROM packets WHERE $where ORDER BY $order LIMIT ?',
          args);
    }
    if (roomKey != null) {
      roomScans++;
      if (_rooms.length >= _roomsMax) _rooms.remove(_rooms.keys.first);
      _rooms[roomKey] = _RoomRows(
          room ?? '',
          types!.toSet(),
          to == null ? null : {for (final d in to) d.trim().isEmpty ? '' : _base(d)},
          [for (final r in rows) (r['pts'] as int, _rowOf(r))],
          lim);
    }
    return [for (final r in rows) _rowOf(r)];
  }

  /// [where] narrowed by each of [halves] in turn, every one an indexed
  /// range, merged newest first: what an OR across columns cannot be.
  List<Map<String, dynamic>> _byIndex(ZxSqlDb db, StringBuffer where,
          List<Object?> args, List<_Half> halves, int lim,
          {List<Map<String, Object?>> also = const []}) =>
      [
        for (final r in _byIndexRows(db, where, args, halves, lim, also: also))
          _rowOf(r)
      ];

  static const String _rowCols =
      'SELECT id,ts,pts,type,fromc,toc,bearer,rssi,mine,own,sig,heard,wire '
      'FROM packets ';

  /// [also]: rows already read another way ([_heardRows]), merged in.
  List<Map<String, Object?>> _byIndexRows(ZxSqlDb db, StringBuffer where,
      List<Object?> args, List<_Half> halves, int lim,
      {List<Map<String, Object?>> also = const []}) {
    final byId = <Object?, Map<String, Object?>>{
      for (final r in also) r['id']: r
    };
    for (final (clause, its, index) in halves) {
      for (final r in db.select(
          '$_rowCols${index == null ? '' : 'INDEXED BY $index '}'
          'WHERE $where AND $clause ORDER BY pts DESC LIMIT ?',
          [...args, ...its, lim])) {
        byId[r['id']] = r;
      }
    }
    final rows = byId.values.toList()
      ..sort((a, b) => (b['pts'] as int).compareTo(a['pts'] as int));
    if (rows.length > lim) rows.length = lim;
    return rows;
  }

  // ── The room of each message ────────────────────────────────────────────

  static final RegExp _editWord = RegExp(r' edit:.{6} ');

  /// The newest [lim] rows of [room] among [types], within the window: the
  /// lines of `room_of` on its index, each then one packet by its key. A
  /// line whose packet is gone is skipped and handed to the writer to take
  /// out ([_runOp] `roomGone`).
  List<Map<String, Object?>> _roomOfRows(ZxSqlDb db, String room,
      Set<String> types, int? sinceMs, int? untilMs, int lim,
      {required bool corrections}) {
    final byId = <Object?, Map<String, Object?>>{};
    final gone = <String>[];
    final row = db.prepare('${_rowCols}WHERE id = ?');
    try {
      for (final t in types) {
        // Newest first, a page at a time until [lim] rows were found or the
        // lines ran out. A page starts AT the millisecond the last one ended
        // in, past what was read of it.
        var before = untilMs == null ? null : untilMs - 1;
        var readAt = <Object?>{};
        var found = 0;
        while (found < lim) {
          final asked = lim + readAt.length;
          final ids = db.select(
              'SELECT id,pts FROM room_of INDEXED BY idx_room_of '
              'WHERE room = ? AND type = ?'
              '${sinceMs == null ? '' : ' AND pts >= ?'}'
              '${before == null ? '' : ' AND pts <= ?'} '
              'ORDER BY pts DESC LIMIT ?',
              [
                room,
                t,
                if (sinceMs != null) sinceMs,
                if (before != null) before,
                asked,
              ]);
          for (final r in ids) {
            if (r['pts'] == before && readAt.contains(r['id'])) continue;
            final hit = row.select([r['id']]).firstOrNull;
            // Gone, or the identifier is another packet's now.
            if (hit == null || hit['toc'] != '' || hit['type'] != t) {
              if (hit == null && gone.length < 200) gone.add(r['id'] as String);
              continue;
            }
            if (!corrections && _editWord.hasMatch(hit['wire'] as String)) {
              continue;
            }
            byId[hit['id']] = hit;
            if (++found >= lim) break;
          }
          if (ids.length < asked) break;
          final last = ids.last['pts'] as int;
          readAt = {
            if (last == before) ...readAt,
            for (final r in ids)
              if (r['pts'] == last) r['id'],
          };
          before = last;
        }
      }
    } finally {
      row.dispose();
    }
    // The reading thread writes nothing: the next ask here tells the writer.
    if (gone.isNotEmpty && !_isReader) {
      if (offThreadWrites) {
        _op(['roomGone', gone]);
      } else {
        _runOp(['roomGone', gone]);
      }
    }
    final rows = byId.values.toList()
      ..sort((a, b) => (b['pts'] as int).compareTo(a['pts'] as int));
    if (rows.length > lim) rows.length = lim;
    return rows;
  }

  /// [room_of] from every talk row sent to nobody in the file, then its
  /// index: the writer thread's, once ([_roomList]). A page at a time on
  /// `(toc, type, pts)`, never the whole table, and a line already there
  /// (filed since the table was made, or by a build that did not finish) is
  /// left as it is. Returns how many rows it read.
  static int _fillRoomOf(ZxSqlDb db) {
    final ins = db.prepare(
        'INSERT OR IGNORE INTO room_of(id,room,type,pts) VALUES(?,?,?,?)');
    final indexed =
        storeExists(db, "SELECT 1 FROM zx_schema WHERE name = 'idx_pk_tt'");
    var n = 0;
    try {
      const page = 1000;
      for (final t in kXprsTalk) {
        int? at;
        var seenAt = <Object?>{};
        while (true) {
          final rows = db.select(
              'SELECT id,pts,wire FROM packets '
              '${indexed ? 'INDEXED BY idx_pk_tt ' : ''}'
              "WHERE toc = '' AND type = ? "
              '${at == null ? '' : 'AND pts <= ? '}ORDER BY pts DESC LIMIT ?',
              [t, if (at != null) at, page + seenAt.length]);
          final fresh = [
            for (final r in rows)
              if (r['pts'] != at || !seenAt.contains(r['id'])) r
          ];
          if (fresh.isEmpty) break;
          db.transaction(() {
            for (final r in fresh) {
              final p = XprsPacket.parse(r['wire'] as String);
              ins.execute(
                  [r['id'], p == null ? 'global' : _roomOf(p), t, r['pts']]);
            }
          });
          n += fresh.length;
          final last = fresh.last['pts'] as int;
          seenAt = {
            if (last == at) ...seenAt,
            for (final r in fresh)
              if (r['pts'] == last) r['id'],
          };
          at = last;
        }
      }
    } finally {
      ins.dispose();
    }
    db.execute(_roomOfIndexSql);
    return n;
  }

  // ── Who each observation hears ──────────────────────────────────────────

  /// The callsigns an observation's `hears:` names, bare.
  static Set<String> _heardIn(XprsPacket p) => {
        for (final c in (p['hears'] ?? '').split(','))
          if (c.trim().isNotEmpty) _base(c).toUpperCase(),
      };

  /// [heard_by] from every observation in the file, then its index: seconds
  /// on a large spool, so the writer thread's, once ([_heardBy]). Returns how
  /// many observations it read.
  static int _fillHeardBy(ZxSqlDb db) {
    // Whatever a build that did not finish left.
    db.execute('DELETE FROM heard_by');
    final ins = db.prepare(_heardBySet);
    var n = 0;
    try {
      // A page at a time, newest first. A page ends inside a millisecond's
      // rows as easily as between two: the next starts AT that millisecond
      // and skips what it has seen of it.
      const page = 2000;
      int? at;
      var seenAt = <Object?>{};
      while (true) {
        final rows = db.select(
            "SELECT id,pts,fromc,wire FROM packets WHERE type = 'observation' "
            '${at == null ? '' : 'AND pts <= ? '}ORDER BY pts DESC LIMIT ?',
            [if (at != null) at, page + seenAt.length]);
        final fresh = [
          for (final r in rows)
            if (r['pts'] != at || !seenAt.contains(r['id'])) r
        ];
        if (fresh.isEmpty) break;
        db.transaction(() {
          for (final r in fresh) {
            final p = XprsPacket.parse(r['wire'] as String);
            if (p == null) continue;
            for (final c in _heardIn(p)) {
              ins.execute([c, r['fromc'], r['pts'], r['id']]);
            }
          }
        });
        n += fresh.length;
        final last = fresh.last['pts'] as int;
        seenAt = {
          if (last == at) ...seenAt,
          for (final r in fresh)
            if (r['pts'] == last) r['id'],
        };
        at = last;
      }
    } finally {
      ins.dispose();
    }
    // By whom as well: a stranger is served this station's own sightings.
    db.execute('CREATE INDEX IF NOT EXISTS idx_heard_who '
        'ON heard_by(callc, byc, pts)');
    db.execute(
        'CREATE INDEX IF NOT EXISTS idx_heard_by ON heard_by(callc, pts)');
    return n;
  }

  /// The observations that hear [call], newest first, that [where] lets
  /// through: [heard_by] says which, each is then one row by its id. With
  /// [by], only those these stations made (our own names, for a stranger).
  /// A row gone since ([_delete]) is simply not there; the next start's prune
  /// takes its line out.
  List<Map<String, Object?>> _heardRows(ZxSqlDb db, StringBuffer where,
      List<Object?> args, String call, int? sinceMs, int? untilMs, int lim,
      {Set<String> by = const {}}) {
    final out = <Map<String, Object?>>[];
    final row = db.prepare('${_rowCols}WHERE id = ? AND $where');
    try {
      for (final who in by.isEmpty ? const <String?>[null] : by) {
        // Newest first, a page at a time until [lim] rows came through
        // [where] or the callsign's lines ran out. A page starts AT the
        // millisecond the last one ended in, past what was read of it.
        var before = untilMs == null ? null : untilMs - 1;
        var readAt = <Object?>{};
        var found = 0;
        while (found < lim) {
          final asked = lim + readAt.length;
          final ids = db.select(
              'SELECT id,pts FROM heard_by INDEXED BY '
              '${who == null ? 'idx_heard_by' : 'idx_heard_who'} '
              'WHERE callc = ?'
              '${who == null ? '' : ' AND byc = ?'}'
              '${sinceMs == null ? '' : ' AND pts >= ?'}'
              '${before == null ? '' : ' AND pts <= ?'} '
              'ORDER BY pts DESC LIMIT ?',
              [
                call.toUpperCase(),
                if (who != null) who,
                if (sinceMs != null) sinceMs,
                if (before != null) before,
                asked,
              ]);
          for (final r in ids) {
            if (r['pts'] == before && readAt.contains(r['id'])) continue;
            final hit = row.select([r['id'], ...args]).firstOrNull;
            if (hit == null) continue;
            out.add(hit);
            if (++found >= lim) break;
          }
          if (ids.length < asked) break;
          final last = ids.last['pts'] as int;
          readAt = {
            if (last == before) ...readAt,
            for (final r in ids)
              if (r['pts'] == last) r['id'],
          };
          before = last;
        }
      }
    } finally {
      row.dispose();
    }
    return out;
  }

  /// The newest correction (7.8.1) of each message to [group] that has one,
  /// by `<identifier of the original>|<who says it>`: only the author of the
  /// original corrects it, which the caller, who has it, checks. Kept for a few
  /// seconds: every page of a history asks it, a page after the other.
  Map<String, Map<String, dynamic>> correctionsIn(String group,
      {int max = 1000}) {
    final db = _db;
    final g = _base(group);
    if (db == null || g.isEmpty) return const {};
    final now = DateTime.now().millisecondsSinceEpoch;
    final kept = _corrections;
    if (kept != null && kept.group == g && now - kept.at < 5000) {
      return kept.byRoot;
    }
    final out = <String, Map<String, dynamic>>{};
    for (final r in db.select(
        "SELECT * FROM packets WHERE toc = ? AND type = 'message' "
        "AND wire LIKE '% edit:______ %' ORDER BY pts DESC LIMIT ?",
        [g, max])) {
      final root = XprsPacket.parse(r['wire'] as String)?['edit'];
      if (root != null) out.putIfAbsent('$root|${r['fromc']}', () => _rowOf(r));
    }
    _corrections = (group: g, at: now, byRoot: out);
    return out;
  }

  ({String group, int at, Map<String, Map<String, dynamic>> byRoot})?
      _corrections;

  /// Corrections taken in since the start: an answer of the reading thread is
  /// kept only when none came while it was read.
  int _edits = 0;

  /// [correctionsIn], read by the reading thread where there is one.
  Future<Map<String, Map<String, dynamic>>> correctionsInLater(String group) async {
    final g = _base(group);
    final kept = _corrections;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (_db == null || !readsOffThread || kept != null && kept.group == g && now - kept.at < 5000) {
      return correctionsIn(group);
    }
    final gen = _gen, edits = _edits;
    final w = await _readerWorker();
    if (gen != _gen) return const {}; // closed meanwhile
    final got = await w?.call('fixes', g);
    if (gen != _gen) return const {};
    if (got is Map) {
      final out = {
        for (final e in got.entries)
          e.key as String: (e.value as Map).cast<String, dynamic>()
      };
      if (edits == _edits) _corrections = (group: g, at: now, byRoot: out);
      return out;
    }
    if (w != null && !w.alive) _reader = null;
    return correctionsIn(group);
  }

  /// The message a gateway carried into one of [groups] under the other
  /// network's id [mid] (its `zmid:`, 9.11.5): the newest such row, or null.
  /// One indexed range per group, compared in the store.
  Map<String, dynamic>? carriedAs(List<String> groups, String mid) {
    final db = _db;
    if (db == null || !RegExp(r'^\d+-\d+$').hasMatch(mid)) return null;
    for (final g in groups) {
      final r = db.select(
          "SELECT * FROM packets WHERE toc = ? AND type = 'message' "
          'AND wire LIKE ? ORDER BY pts DESC LIMIT 1',
          [_base(g), '% zmid:$mid %']);
      if (r.isNotEmpty) return _rowOf(r.first);
    }
    return null;
  }

  static Map<String, dynamic> _rowOf(Map<String, Object?> r) => {
        'id': r['id'],
        'ts': (r['pts'] as int) ~/ 1000,
        'heardTs': (r['ts'] as int) ~/ 1000,
        'bearer': r['bearer'],
        'rssi': r['rssi'],
        'from': r['fromc'],
        'to': r['toc'],
        'type': r['type'],
        'mine': (r['mine'] as int) != 0,
        'own': (r['own'] as int) != 0,
        'sig': XprsSigState.values[(r['sig'] as int)].name,
        'heard': r['heard'],
        'wire': r['wire'],
        ..._reachOf(r['wire'] as String, r['bearer'] as String? ?? '',
            (r['own'] as int) != 0),
      };

  // ── How many messages a room holds ──────────────────────────────────────
  //
  // What a group's page shows beside each of its folders. Asked with every
  // poll of every visitor, eleven folders at a time, so it is counted once
  // (an index range on idx_pk_to, no row built: performance.md 8.7) and then
  // kept in step by [_bump], which already hears of every row filed or gone.
  final Map<String, int> _held = {};
  static const int _heldMax = 256;

  /// The `t:message` rows held for [call] (a group, a person): a number,
  /// never the rows. Counts what is written; what waits for the next flush
  /// arrives with it.
  int messagesTo(String call) {
    final db = _db;
    if (db == null) return 0;
    final c = _base(call);
    if (c.isEmpty) return 0;
    final kept = _held[c];
    if (kept != null) return kept;
    final n = (db.select(
                "SELECT COUNT(*) n FROM packets WHERE toc = ? AND type = 'message'",
                [c]).first['n'] as int?) ??
        0;
    if (_held.length >= _heldMax) _held.remove(_held.keys.first);
    return _held[c] = n;
  }

  /// Tool seams (tool/room_time.dart): a statement, and the row count.
  void debugExec(String sql) => _db?.execute(sql);
  int debugCount() =>
      (_db?.select('SELECT COUNT(*) n FROM packets').first['n'] as int?) ?? 0;

  /// Test seam: a deletion as the archive's own housekeeping makes one.
  int debugDelete(String sql) => _db == null ? 0 : _delete(_db!, sql);

  // ── A room's newest rows, kept between asks ─────────────────────────────
  //
  // The room test reads each row's wire (its `scope:` is nowhere else), so
  // "the newest fifty of the Local room" walked every undirected row the
  // station holds: 2.5 to 17 seconds on a station with a 120 MB archive,
  // on the one isolate, for every page poll of every visitor. A new
  // visitor's key lookup queued behind it and timed out (measured on the
  // Pi, 2026-11-22; performance.md 8: a verdict is computed once).
  //
  // The first ask of a room scans; its answer is kept, and a row filed
  // afterwards that belongs to the room is added on the next ask by its
  // identifier (the primary key). Any deletion drops what is kept, and the
  // next ask scans again.
  final Map<String, _RoomRows> _rooms = {};
  static const int _roomsMax = 12;
  static const int _roomRowsMax = 250;

  /// Room asks answered from memory, and those that scanned.
  int roomHits = 0;
  int roomScans = 0;

  /// The chat room of a packet (9.11): the scope word its author wrote, read
  /// by the codec; everything that is neither local nor regional is Global.
  /// The one rule for the live rooms and for the list of rooms (`room_of`).
  static String _roomOf(XprsPacket p) {
    final s = (p['scope'] ?? '').trim();
    return s == 'local' || s == 'regional' ? s : 'global';
  }

  // ── What was filed since an ask (spec/API-HTTP.md, `after` and `cursor`) ──
  //
  // A page that asks again every few seconds wants only what this station
  // took in since its last ask. The sender's timestamp cannot say that (a
  // packet arrives late, and rows are written behind), and the time a row
  // was heard is earlier than the moment it can be read. So the rows are
  // numbered as they are filed, in memory: the last [_filedMax] of them.
  static const int _filedMax = 1024;
  final Map<String, int> _filed = <String, int>{};
  int _filedSeq = 0;
  final String _filedTag =
      DateTime.now().millisecondsSinceEpoch.toRadixString(36);

  /// Where the filing stands now: handed to an asker, who gives it back as
  /// `after` to be told only what was filed since ([filedAfter]). Read it
  /// BEFORE the rows, so that a row filed in between is told twice, never
  /// missed.
  String get cursor => '$_filedTag.$_filedSeq';

  /// The identifiers of the rows filed after [cursor], or null when that
  /// cannot be said (a cursor of another run, or one older than what is
  /// remembered): the asker is then answered in full.
  Set<String>? filedAfter(String cursor) {
    final dot = cursor.indexOf('.');
    if (dot < 0 || cursor.substring(0, dot) != _filedTag) return null;
    final n = int.tryParse(cursor.substring(dot + 1));
    if (n == null || n < 0 || n > _filedSeq) return null;
    if (_filedSeq - n > _filed.length) return null;
    return <String>{
      for (final e in _filed.entries.skip(_filed.length - (_filedSeq - n)))
        e.key,
    };
  }

  void _filedNote(String id) {
    // Heard again (another bearer, a relay's copy): it was told already.
    if (_filed.containsKey(id)) return;
    _filed[id] = ++_filedSeq;
    if (_filed.length > _filedMax) _filed.remove(_filed.keys.first);
  }

  /// Rows went: out of every kept answer that could hold them. [ids] null: so
  /// many that the answer is read again when asked. All of it used to be, and
  /// the clean-up of a start threw away the rooms read ahead just before a
  /// person opened them (148 ms, TANK2, app performance.md 8.69).
  void _dropRooms(Object? type, Object? toc, Set<String>? ids) {
    bool had(String _, _RoomRows h) => h.types.contains(type) && h.holds(toc);
    if (ids == null) {
      _rooms.removeWhere(had);
      _warming.removeWhere(had);
      return;
    }
    for (final e in _rooms.entries) {
      if (!had(e.key, e.value)) continue;
      e.value.rows = [
        for (final r in e.value.rows) if (!ids.contains(r.$2['id'])) r
      ];
      e.value.fresh.removeAll(ids);
    }
    for (final e in _warming.entries) {
      if (had(e.key, e.value)) e.value.lost.addAll(ids);
    }
  }

  /// The name of a standing question in [_rooms]; [to] null is whoever.
  static String _standingKey(List<String> types, List<String>? to, String room, int lim) {
    final tos = [for (final d in to ?? const <String>[]) d.trim().isEmpty ? '' : _base(d)]..sort();
    return '$room|${([...types]..sort()).join(',')}|${to == null ? '*' : tos.join(',')}|$lim';
  }

  /// A kept answer to the same question of at least [lim] rows that holds
  /// everything since [sinceMs].
  _RoomRows? _reachingTo(
      List<String> types, List<String>? to, String room, int lim, int sinceMs) {
    final key = _standingKey(types, to, room, 0);
    final name = key.substring(0, key.length - 1);
    for (final e in _rooms.entries) {
      final h = e.value;
      if (h.limit < lim || !e.key.startsWith(name)) continue;
      // The newest [lim] of all are the newest [lim] since any date.
      if (h.rows.length >= lim ||
          // More than that has come since: what is held may no longer reach back.
          (h.whole && h.rows.length + h.fresh.length < h.limit) ||
          (h.rows.length > h.fresh.length &&
              h.rows[h.rows.length - 1 - h.fresh.length].$1 < sinceMs)) {
        return h;
      }
    }
    return null;
  }

  void _roomsNote(String type, String room, String id, String toc) {
    _filedNote(id);
    for (final h in _warming.values) {
      if ((h.room.isEmpty || h.room == room) &&
          h.types.contains(type) &&
          h.holds(toc)) {
        h.fresh.add(id);
      }
    }
    for (final e in _rooms.entries.toList()) {
      final h = e.value;
      if ((h.room.isNotEmpty && h.room != room) ||
          !h.types.contains(type) ||
          !h.holds(toc)) {
        continue;
      }
      h.fresh.add(id);
      // Too far behind to patch: scan again when somebody asks.
      if (h.fresh.length > 400) _rooms.remove(e.key);
    }
  }

  /// XPRS.md 9.11 for a stored row: its scope, normalised as the live delivery
  /// states it, and whether it was heard in range. Our own rows were sent in
  /// range; a row heard on a bearer wider than its scope is in no room.
  static Map<String, Object> _reachOf(String wire, String bearer, bool own) {
    final p = XprsPacket.parse(wire);
    if (p == null) return const {'scope': 'global', 'inRange': true};
    return {
      'scope': xprsScope(p).scope.name,
      'inRange': own || xprsReachAdmits(xprsScopeReach(p), xprsBearerReach(bearer)),
    };
  }

  /// The packet time (ms) of the newest row [fromc] authored among [types],
  /// or null when none is held. One indexed row: what a catch-up puts in
  /// `since:` so an archiver re-airs only what this station lacks.
  int? newestPts(String fromc, {List<String> types = const []}) {
    final db = _db;
    final c = _base(fromc);
    if (db == null || c.isEmpty) return null;
    final byType = types.isEmpty
        ? ''
        : ' AND type IN (${List.filled(types.length, '?').join(',')})';
    final rows = db.select(
        'SELECT pts FROM packets WHERE fromc = ?$byType '
        'ORDER BY pts DESC LIMIT 1',
        [c, ...types]);
    return rows.isEmpty ? null : rows.first['pts'] as int;
  }

  /// [newestPts] read on the archive's thread: a question sent can wait for it
  /// (137 ms on the thread that draws, TANK2, app performance.md 8.69).
  Future<int?> newestPtsLater(String fromc, {required List<String> types}) async {
    if (!readsOffThread) return newestPts(fromc, types: types);
    final rows = await askLater(
        XprsArchiveAsk(from: fromc, types: types, limit: 1, corrections: false));
    return rows.isEmpty ? null : (rows.first['ts'] as int) * 1000;
  }

  /// The newest `pts` held of packet type [type], whoever sent it: the
  /// `since:` of a followed type's catch-up (what is new since the last
  /// thing kept, heard directly or replayed alike).
  int? newestPtsOfType(String type) {
    final db = _db;
    if (db == null || type.isEmpty) return null;
    final rows = db.select(
        'SELECT pts FROM packets WHERE type = ? ORDER BY pts DESC LIMIT 1',
        [type]);
    return rows.isEmpty ? null : rows.first['pts'] as int;
  }

  /// Counters for /api/status-style checks.
  Map<String, dynamic> statusJson() {
    return {
      'ready': ready,
      'rows': countOf(),
      'bytes': spoolBytes,
      'data': dataBytes,
      'declarations': declCount,
      'pending': _pending.length,
      'admitted': admitted,
      'forged': forged,
      'dropped': dropped,
    };
  }
}

/// What one room ask found, and the identifiers filed since
/// ([XprsArchive._rooms]).
class _RoomRows {
  _RoomRows(this.room, this.types, this.to, this.rows, this.limit)
      : whole = rows.length < limit;

  /// How many rows were asked for.
  final int limit;

  /// Fewer were there: these are all.
  bool whole;

  /// What was deleted while they were being read.
  final Set<String> lost = {};
  final String room;
  final Set<String> types;

  /// Null: whoever it was sent to.
  final Set<String>? to;
  bool holds(Object? toc) => to?.contains(toc) ?? true;

  /// `(pts, row)`, newest first.
  List<(int, Map<String, dynamic>)> rows;
  final Set<String> fresh = {};
}

/// One indexed range of a merged ask ([XprsArchive._byIndexRows]): its
/// clause, the clause's arguments, and the index it is read on. The index is
/// named when the planner's own choice is known to be the wrong one (it takes
/// the first index an equality fits); null leaves the choice to it.
typedef _Half = (String, List<Object?>, String?);

/// The archive as its reading thread sees it ([XprsArchive.queryLater]).
class _ArchiveReader implements StoreWorkerTarget {
  static StoreWorkerTarget open(String path, String? secret) {
    XprsArchive.instance.openReader(path, secret);
    return _ArchiveReader();
  }

  @override
  Object? handle(String op, Object? arg) {
    final a = XprsArchive.instance;
    if (op == 'holders') {
      final now = arg as int;
      return {
        for (final p in a._named(now)) p: a.holdersFor(p, nowMs: now),
        if (a._namedCut) '': const <String>[],
      };
    }
    if (op == 'holds') return a.wireById(arg as String) != null;
    if (op == 'post') {
      final q = arg as List;
      return a.holdsVerifiedPost(q[0] as String, q[1] as String);
    }
    if (op == 'holdersOf') return a.holdersFor(arg as String);
    if (op == 'fixes') {
      a._corrections = null; // this thread is not told of new ones
      return a.correctionsIn(arg as String);
    }
    if (op == 'late') {
      final q = arg as List;
      return [
        for (final l in a.cameLate(
            fromMs: q[0] as int,
            beforeMs: q[1] as int,
            types: (q[2] as List).cast<String>(),
            afterId: q[3] as String,
            writtenSinceMs: q[4] as int,
            limit: q[5] as int))
          [l.at, l.id, l.row]
      ];
    }
    if (op == 'exchanged') {
      final q = arg as List;
      a._callTypeIndex = q[2] as bool;
      return a.hasExchanged(q[0] as String, q[1] as String);
    }
    final q = arg as Map;
    a
      .._typeIndex = q['typeIndex'] as bool
      .._callTypeIndex = q['callTypeIndex'] as bool
      .._heardBy = q['heardBy'] as bool
      .._roomList = q['roomList'] as bool
      .._readerNames = {...(q['names'] as List).cast<String>()};
    final sw = Stopwatch()..start();
    final rows = a.ask(XprsArchiveAsk.fromMap(q));
    return [sw.elapsedMilliseconds, rows];
  }

  @override
  void close() => XprsArchive.instance._closeReader();
}

/// One question to [XprsArchive.query] as a value, so that the same question
/// is answered here or on the reading thread ([XprsArchive.askLater]).
class XprsArchiveAsk {
  const XprsArchiveAsk({
    this.sinceMs,
    this.untilMs,
    this.only,
    this.types,
    this.to,
    this.from,
    this.mailFor,
    this.ownOnly = false,
    this.fromEmail = false,
    this.toEmail = false,
    this.about,
    this.room,
    this.corrections = true,
    this.limit = 200,
  });

  final int? sinceMs, untilMs;
  final String? only, from, mailFor, room;
  final List<String>? types, to;
  final Set<String>? about;
  final bool ownOnly, fromEmail, toEmail, corrections;
  final int limit;

  Map<String, Object?> toMap() => {
        'since': sinceMs,
        'until': untilMs,
        'only': only,
        'types': types,
        'to': to,
        'from': from,
        'mailFor': mailFor,
        'ownOnly': ownOnly,
        'fromEmail': fromEmail,
        'toEmail': toEmail,
        'about': about?.toList(),
        'room': room,
        'corrections': corrections,
        'limit': limit,
      };

  static XprsArchiveAsk fromMap(Map<Object?, Object?> q) => XprsArchiveAsk(
        sinceMs: q['since'] as int?,
        untilMs: q['until'] as int?,
        only: q['only'] as String?,
        types: (q['types'] as List?)?.cast<String>(),
        to: (q['to'] as List?)?.cast<String>(),
        from: q['from'] as String?,
        mailFor: q['mailFor'] as String?,
        ownOnly: q['ownOnly'] as bool,
        fromEmail: q['fromEmail'] as bool,
        toEmail: q['toEmail'] as bool,
        about: (q['about'] as List?)?.cast<String>().toSet(),
        room: q['room'] as String?,
        corrections: q['corrections'] as bool,
        limit: q['limit'] as int,
      );
}
