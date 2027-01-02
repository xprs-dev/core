/*
 * xprs_people — who a person is, and every way this station knows to reach
 * or recognise them.
 *
 * The one thing that identifies a person is their key, the `npub` (XPRS.md
 * 6.3). Everything else is an IDENTITY that accumulates under it: the
 * callsign the key derives, the issued callsigns it bound (6.4.2), the
 * Reticulum identities and LXMF addresses of their devices, the static
 * Bluetooth and WLAN addresses of their boards, their node on another mesh
 * (3.2), an e-mail address. Each identity is kept with HOW it was learned,
 * because these are not equally trustworthy, and with when it was first and
 * last seen.
 *
 * Before this, each of those facts lived in a table of its own, keyed by
 * callsign and fed from one source: the Reticulum identity of a callsign was
 * only learned from a hub announce, so a station that had verified messages
 * from an archiver in hand could not open a file link to it until the hub
 * forwarded that announce, up to an hour later and not every time. One
 * record, fed from every source, answers "who is this" and "how do I reach
 * them" in one place.
 *
 *   note      an identity of a holder, with its evidence
 *   of        a holder's identities, best first
 *   holders   who has an identity (several when it is contested)
 *   claim     a key takes over a record that had no key
 *
 * A HOLDER is an npub, or, for something heard that has no key (a Meshtastic
 * node, an unsigned issued callsign), an unclaimed record named by its own
 * identity ([unclaimed]). Two keys may both hold one issued callsign and both
 * verify (6.4.2): both are kept, nothing is merged.
 *
 * Kept in `people.zx`, inside the profile (encrypted with it): it holds
 * addresses of people. In memory when there is no store. Bounded: so many
 * identities of a type per holder, so many holders. Writes are queued and
 * committed in batches; a re-sighting moves `last` in the store at most once
 * an hour.
 */
library;

import 'dart:async';

import 'package:reticulum/reticulum.dart' show NostrCrypto;

import '../../platform/off_thread.dart';
import '../../storage/store_db.dart';
import '../log_service.dart';

/// The kinds of identity. A plain word, so another network is another word.
abstract final class XprsIdType {
  /// The callsign the key derives (`X1` to `X5`, XPRS.md 3).
  static const String callsign = 'callsign';

  /// A callsign an authority issued, bound to the key by the holder (6.4.2).
  static const String licence = 'licence';

  /// A Reticulum identity (32 hex), one per device.
  static const String reticulum = 'reticulum';

  /// An LXMF delivery address (32 hex), one per device (`lx:`).
  static const String lxmf = 'lxmf';

  /// A Bluetooth address that does not rotate (a board's).
  static const String ble = 'ble';

  /// A WLAN address.
  static const String wlan = 'wlan';

  /// A Meshtastic node, as XPRS writes it: `MT` + eight hex (3.2).
  static const String meshtastic = 'meshtastic';

  /// A MeshCore node: `MC` + eight hex (3.2).
  static const String meshcore = 'meshcore';

  static const String email = 'email';

  /// A Telegram account as XPRS names it: `TG` + its user id
  /// (telegram_ids.dart). Stated by whoever holds the account, on a device
  /// logged in to it or by a bot of that account.
  static const String telegram = 'telegram';

  /// A person on LXMF as XPRS names them: `LX` + the first eight hex digits
  /// of their delivery address (app/docs/lxmf.md 1). A name, never the
  /// address a message goes to; that is their [lxmf].
  static const String lxshort = 'lxshort';

  /// A Reticulum identity's public key (128 hex): what a message to that
  /// device is encrypted to, kept so a reply needs no fresh announce.
  static const String rnskey = 'rnskey';

  /// The name a record goes by on its own network (an LXMF announce's
  /// display name).
  static const String name = 'name';

  /// The kinds a person may state of themselves (XPRS.md 6.3.3), in the
  /// order a form offers them. Issued callsigns are stated from the
  /// profile's own list and are not entered here. Any other word is a kind
  /// too: this is the documented list, not a limit.
  static const List<String> statable = [
    email,
    meshtastic,
    meshcore,
    ble,
    wlan,
    reticulum,
    lxmf,
  ];

  /// The kinds a person types in themselves, in the order a form offers
  /// them. A radio address (`ble`, `wlan`) is not among them: a machine
  /// fills that in from what it hears, a person does not copy one out
  /// (decided 2026-11-22).
  static const List<String> typed = [
    email,
    meshtastic,
    meshcore,
    reticulum,
    lxmf,
  ];

  /// How far a kind is worth telling when its owner has not chosen: a
  /// board's radio address only helps somebody in range of it.
  static String defaultScope(String type) =>
      type == ble || type == wlan ? 'local' : 'global';

  /// [value] as this type is always written, or '' when it cannot be one.
  /// Whether a normalised Telegram identity is a group's address
  /// (`TG<id>G`, `TG<id>H`, a topic) rather than a person's account.
  static bool isTelegramGroup(String v) =>
      v.length > 2 && !RegExp(r'[0-9]').hasMatch(v[v.length - 1]) ||
      RegExp(r'^TG[0-9]+H[0-9]+$').hasMatch(v);

  static String normalise(String type, String value) {
    final v = value.trim();
    if (v.isEmpty) return '';
    switch (type) {
      case callsign:
      case licence:
        // Whole and uppercase; a device suffix is not part of who it is.
        final up = v.toUpperCase();
        final dash = up.indexOf('-');
        return dash > 0 ? up.substring(0, dash) : up;
      case reticulum:
      case lxmf:
        final hex = v.toLowerCase();
        return _hex.hasMatch(hex) ? hex : '';
      case ble:
      case wlan:
        // However a person writes it: AA:BB:.., aa-bb-.., aabb.ccdd.eeff or
        // twelve digits in a row (what a board prints on its label).
        final digits = v.toUpperCase().replaceAll(RegExp(r'[:\-. ]'), '');
        if (!_macDigits.hasMatch(digits)) return '';
        return [
          for (var i = 0; i < 12; i += 2) digits.substring(i, i + 2),
        ].join(':');
      case meshtastic:
      case meshcore:
        // The name it has here (MT/MC and eight digits), or the node's own
        // number as its network shows it: `!a1b2c3d4`, or the eight digits.
        var up = v.toUpperCase();
        if (up.startsWith('!')) up = up.substring(1);
        if (_nodeDigits.hasMatch(up)) {
          up = '${type == meshtastic ? 'MT' : 'MC'}$up';
        }
        return _foreign.hasMatch(up) &&
                up.startsWith(type == meshtastic ? 'MT' : 'MC')
            ? up
            : '';
      case lxshort:
        final up = v.toUpperCase();
        return _lxShort.hasMatch(up) ? up : '';
      case rnskey:
        final hex = v.toLowerCase();
        return _key.hasMatch(hex) ? hex : '';
      case telegram:
        // `TG` and the user id, or the id alone; a group's address
        // (`TG<id>G`, `TG<id>H`, a topic `TG<id>H<topic>`) is what an X5
        // states as its own (XPRS.md 10.1). The address names the kind.
        final up = v.toUpperCase();
        final id = up.startsWith('TG') ? up.substring(2) : up;
        return RegExp(r'^[0-9]{5,12}(G|H[0-9]{0,9})?$').hasMatch(id)
            ? 'TG$id'
            : '';
      case email:
        final e = v.toLowerCase();
        return e.contains('@') && !e.contains(' ') ? e : '';
      default:
        return v;
    }
  }

  static final RegExp _hex = RegExp(r'^[0-9a-f]{16,64}$');
  static final RegExp _macDigits = RegExp(r'^[0-9A-F]{12}$');
  static final RegExp _nodeDigits = RegExp(r'^[0-9A-F]{8}$');
  static final RegExp _foreign = RegExp(r'^M[TC][0-9A-F]{8}$');
  static final RegExp _lxShort = RegExp(r'^LX[0-9A-F]{8}$');
  static final RegExp _key = RegExp(r'^[0-9a-f]{128}$');
}

/// How an identity was learned, weakest first. A reader asks for a minimum.
enum XprsIdEvidence {
  /// Somebody else said it (a gateway's `via:`).
  relayed,

  /// Seen together on a transport: the address a verified packet came from,
  /// an announce that carried the callsign.
  observed,

  /// The owner of this device wrote it down.
  noted,

  /// The holder said it in a packet their key signed.
  signed,

  /// It follows from the key by arithmetic.
  derived,
}

/// One identity of a holder.
class XprsIdentity {
  XprsIdentity(this.type, this.value, this.evidence, this.firstMs, this.lastMs,
      {this.via = '', this.scope = ''})
      : savedMs = lastMs;

  /// The `last` the store holds, which trails [lastMs] by up to an hour.
  int savedMs;

  final String type;
  final String value;
  XprsIdEvidence evidence;
  final int firstMs;
  int lastMs;

  /// The bearer or the station it was learned through, where that is known.
  String via;

  /// How far the holder allows it to be told on (XPRS.md 9.11), where they
  /// said: `local`, `regional`, `global` or country codes. Empty: not to be
  /// told on at all, which is what an observed address is.
  String scope;

  Map<String, dynamic> toJson() => {
        'type': type,
        'value': value,
        'evidence': evidence.name,
        'first': firstMs,
        'last': lastMs,
        if (via.isNotEmpty) 'via': via,
        if (scope.isNotEmpty) 'scope': scope,
      };

  @override
  String toString() => '$type:$value (${evidence.name})';
}

/// Who holds an issued callsign: the key, when this station first heard it
/// claim the callsign, and when it last heard it use it.
class XprsLease {
  XprsLease(this.holder, this.sinceMs, this.lastMs);

  /// The callsign, where a list of leases needs it said ([ownLeases]).
  String callsign = '';
  final String holder;
  int sinceMs;
  int lastMs;
}

/// What became of a key's claim to an issued callsign.
enum XprsClaim {
  /// Not leased: an X5 group address (10.1), which nobody holds.
  derived,

  /// The callsign was free (never claimed here, or its holder silent for a
  /// year) and is this key's now.
  taken,

  /// This key holds it already.
  held,

  /// Another key holds it and was active within the year: an impostor.
  refused,
}

/// What [XprsPeople.initLater] is handed by the thread that read the store.
typedef _PeopleRead = ({
  Map<String, List<XprsIdentity>> by,
  Map<String, Set<String>> index,
  Map<String, XprsLease> leases,
  Map<String, Map<String, String>> heldBy,
  Map<String, Map<String, XprsLease>> witness,
  Map<String, XprsLease> primary,
  Map<String, String> named,
  Map<String, int> saidTs,
  bool seeded,
});

class XprsPeople {
  XprsPeople._();
  static final XprsPeople instance = XprsPeople._();

  /// Another one, for a test that must not share the instance.
  static XprsPeople debugFresh() => XprsPeople._();

  /// Identities of one type kept per holder: the newest and best stay.
  static const int perType = 8;

  /// Holders kept. Past it the one touched longest ago leaves, with what it
  /// held; a holder with something signed or derived leaves last.
  static const int maxHolders = 4096;

  /// Rows read from the store at start: more than [maxHolders] people can
  /// hold between them in practice, and a bound whatever the file holds.
  static const int maxRows = 32768;

  /// How much later a re-sighting must be to be written to the store again.
  static const int _lastStepMs = 60 * 60 * 1000;

  /// How long queued writes wait for a batch.
  static const Duration flushAfter = Duration(minutes: 1);

  int Function() nowMs = () => DateTime.now().millisecondsSinceEpoch;

  /// holder -> its identities. Insertion order is touch order: a touched
  /// holder is re-inserted, so the first key is the one touched longest ago.
  Map<String, List<XprsIdentity>> _by = {};

  /// `type|value` -> holders.
  Map<String, Set<String>> _index = {};

  ZxSqlDb? _db;
  final List<(String, List<Object?>)> _pending = [];
  Timer? _flushTimer;

  int noted = 0, evicted = 0;

  bool get ready => _db != null;
  int get holderCount => _by.length;

  /// The name of a record that has no key: its own identity.
  static String unclaimed(String type, String value) =>
      '~$type:${XprsIdType.normalise(type, value)}';

  static bool isUnclaimed(String holder) => holder.startsWith('~');

  static String _k(String type, String value) => '$type|$value';

  // ── The store ───────────────────────────────────────────────────────────

  /// Open `people.zx` at [path] and read what it holds. Without it (a locked
  /// profile, a platform with no stores) everything works in memory.
  void init(String path) {
    close();
    _opening(() {
      final db = openStoreDb(path, pageSize: 4096);
      _load(db);
      _db = db;
      _changed();
      _seedOnce(db);
    });
  }

  int _gen = 0;

  /// [init] with the reading done on another thread, for the isolate that
  /// draws: tens of thousands of rows held it for 352 ms at each start (TANK2,
  /// app performance.md 8.69). The lists are made there and handed over as they
  /// are, all in one turn: until then this is what it is before [init], and
  /// nobody can lease a callsign against half of the record.
  Future<void> initLater(String path) async {
    close();
    final gen = _gen;
    try {
      final read = await offThread(_readAway, (path, storeSecretFor(path)));
      if (gen != _gen) return; // opened or closed meanwhile
      _opening(() {
        final db = openStoreDb(path, pageSize: 4096);
        _by = read.by;
        _index = read.index;
        _leases = read.leases;
        _heldBy = read.heldBy;
        _witness = read.witness;
        _primary = read.primary;
        _named = read.named;
        _saidTs = read.saidTs;
        _db = db;
        _changed();
        // Looked up there as well: preparing a table takes the lock of the
        // file, whoever holds it meanwhile.
        if (!read.seeded) _seedOnce(db);
      });
    } catch (e) {
      LogService.instance.add('People: not read on another thread ($e), read here');
      if (gen == _gen) init(path);
    }
  }

  static _PeopleRead _readAway((String, String?) from) {
    final db = openStoreDbWithSecret(from.$1, from.$2, pageSize: 4096);
    try {
      final p = XprsPeople._().._load(db);
      return (
        by: p._by,
        index: p._index,
        leases: p._leases,
        heldBy: p._heldBy,
        witness: p._witness,
        primary: p._primary,
        named: p._named,
        saidTs: p._saidTs,
        seeded: _seeded(db),
      );
    } finally {
      db.dispose();
    }
  }

  void _opening(void Function() open) {
    try {
      open();
    } on ProfileLockedException {
      LogService.instance.add('People: profile locked, kept in memory');
    } catch (e) {
      LogService.instance.add('People: store failed to open: $e');
    }
  }

  /// Makes the tables that are missing and reads everything into the lists.
  void _load(ZxSqlDb db) {
    db.execute(
      'CREATE TABLE IF NOT EXISTS identities('
      'holder TEXT NOT NULL, type TEXT NOT NULL, value TEXT NOT NULL,'
      'evidence INTEGER NOT NULL, first_ms INTEGER NOT NULL,'
      'last_ms INTEGER NOT NULL, via TEXT NOT NULL, scope TEXT NOT NULL,'
      'PRIMARY KEY(holder, type, value))',
    );
    db.execute(
      'CREATE INDEX IF NOT EXISTS idx_id_value ON identities(type, value)',
    );
    // What a holder SAID of a kind (XPRS.md 6.3.3): the time of the
    // newest packet that stated it, so an older one cannot bring a
    // withdrawn identity back.
    db.execute(
      'CREATE TABLE IF NOT EXISTS said('
      'holder TEXT NOT NULL, type TEXT NOT NULL, ts INTEGER NOT NULL,'
      'PRIMARY KEY(holder, type))',
    );
    _by.clear();
    _index.clear();
    // The newest [maxRows], read newest first and filed oldest first, so
    // a holder's place in the map is its touch order again.
    final rows = db.select(
      'SELECT holder,type,value,evidence,first_ms,last_ms,via,scope '
      'FROM identities ORDER BY last_ms DESC LIMIT ?',
      [maxRows],
    ).toList();
    for (final r in rows.reversed) {
      final e = (r['evidence'] as int).clamp(0, XprsIdEvidence.values.length - 1);
      final id = XprsIdentity(
        r['type'] as String,
        r['value'] as String,
        XprsIdEvidence.values[e],
        r['first_ms'] as int,
        r['last_ms'] as int,
        via: r['via'] as String? ?? '',
        scope: r['scope'] as String? ?? '',
      );
      final holder = r['holder'] as String;
      _by.putIfAbsent(holder, () => []).add(id);
      _index.putIfAbsent(_k(id.type, id.value), () => {}).add(holder);
    }
    // Who holds each issued callsign, since when and until when (6.4.2).
    db.execute(
      'CREATE TABLE IF NOT EXISTS leases('
      'callsign TEXT PRIMARY KEY, holder TEXT NOT NULL,'
      'since_ms INTEGER NOT NULL, last_ms INTEGER NOT NULL)',
    );
    _leases.clear();
    _heldBy.clear();
    for (final r in db.select(
        'SELECT callsign,holder,since_ms,last_ms FROM leases '
        'ORDER BY last_ms ASC LIMIT ?',
        [primaryMax])) {
      final c = r['callsign'] as String;
      final holder = r['holder'] as String;
      _leases[c] = XprsLease(holder, r['since_ms'] as int, r['last_ms'] as int);
      _index1(c, holder);
    }
    // What each archiver said of who holds an issued callsign. Kept: a
    // station that restarted would otherwise know nothing again until
    // its archivers' directories came round, and that gap is the one an
    // impostor needs.
    db.execute(
      'CREATE TABLE IF NOT EXISTS witness('
      'callsign TEXT NOT NULL, archiver TEXT NOT NULL,'
      'holder TEXT NOT NULL, since_ms INTEGER NOT NULL,'
      'last_ms INTEGER NOT NULL, PRIMARY KEY(callsign, archiver))',
    );
    _witness.clear();
    final said = db.select(
        'SELECT callsign,archiver,holder,since_ms,last_ms FROM witness '
        'WHERE archiver <> ? ORDER BY last_ms DESC LIMIT ?',
        [_primaryRow, maxRows]).toList();
    for (final r in said.reversed) {
      final by = _witness.putIfAbsent(r['callsign'] as String, () => {});
      if (by.length >= _witnessPerCall) continue;
      by[r['archiver'] as String] = XprsLease(r['holder'] as String,
          r['since_ms'] as int, r['last_ms'] as int);
    }
    // What hub1 said, apart (witnessPrimary).
    _primary.clear();
    for (final r in db.select(
        'SELECT callsign,holder,since_ms,last_ms FROM witness '
        'WHERE archiver = ? ORDER BY last_ms ASC LIMIT ?',
        [_primaryRow, primaryMax])) {
      _primary[r['callsign'] as String] = XprsLease(r['holder'] as String,
          r['since_ms'] as int, r['last_ms'] as int);
    }
    db.execute('CREATE TABLE IF NOT EXISTS named('
        'k TEXT PRIMARY KEY, holder TEXT NOT NULL, ts INTEGER NOT NULL)');
    _named.clear();
    for (final r in db
        .select('SELECT k,holder FROM named ORDER BY ts DESC LIMIT ?', [maxNamed])
        .toList()
        .reversed) {
      _named[r['k'] as String] = r['holder'] as String;
    }
    _saidTs.clear();
    for (final r in db.select(
        'SELECT holder,type,ts FROM said ORDER BY ts DESC LIMIT ?',
        [maxRows])) {
      _saidTs[_k(r['holder'] as String, r['type'] as String)] =
          r['ts'] as int;
    }
  }

  static bool _seeded(ZxSqlDb db) {
    db.execute('CREATE TABLE IF NOT EXISTS marks('
        'name TEXT PRIMARY KEY, v INTEGER NOT NULL)');
    return db.select(
        "SELECT v FROM marks WHERE name='seed-derived' LIMIT 1").isNotEmpty;
  }

  void _seedOnce(ZxSqlDb db) {
    // Derived callsigns are leased since 2026-12-21: seed once from what
    // this record already holds (seedFromIdentities).
    if (!_seeded(db)) {
      var n = 0;
      batch(() {
        n = seedFromIdentities();
        _write(
            "INSERT OR REPLACE INTO marks(name,v) VALUES('seed-derived',?)",
            [nowMs()]);
      });
      LogService.instance
          .add('People: $n callsign(s) leased to the key first heard (6.4.2)');
    }
  }

  int _lastFlushMs = 0;

  void _write(String sql, List<Object?> params) {
    if (_db == null) return;
    _pending.add((sql, params));
    // Committed by the next write once a minute has passed, not only by a
    // timer: with the screen off a Dart timer barely fires (performance.md
    // 8.2), and what this station learned in a pocket would sit unwritten
    // until it was killed. The timer is for the quiet case, nothing more.
    if (_batching) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (_pending.length >= 200 ||
        (_lastFlushMs != 0 && now - _lastFlushMs >= flushAfter.inMilliseconds)) {
      _flushSliced();
    } else {
      if (_lastFlushMs == 0) _lastFlushMs = now;
      _flushTimer ??= Timer(flushAfter, _flushSliced);
    }
  }

  bool _batching = false;

  /// Run [fn] and commit what it wrote after it, a slice at a time
  /// ([_flushSliced]): a keys file of thousands of holders was one transaction
  /// (performance.md 8.34), and two hundred rows of it held the thread that
  /// draws for 123 ms on TANK2 (stall gate, 2026-12-29).
  void batch(void Function() fn) {
    if (_batching) return fn();
    _batching = true;
    try {
      fn();
    } finally {
      _batching = false;
      _flushSliced();
    }
  }

  static const int _sliceRows = 16;
  bool _slicing = false;

  /// Commits the queued writes in their order, [_sliceRows] a transaction and
  /// a turn of the event loop between. [flush] takes what is left at once.
  void _flushSliced() {
    if (_slicing) return;
    if (_db == null || _pending.isEmpty) return;
    _flushTimer?.cancel();
    _flushTimer = null;
    _lastFlushMs = DateTime.now().millisecondsSinceEpoch;
    final n = _pending.length < _sliceRows ? _pending.length : _sliceRows;
    _commit(_pending.sublist(0, n));
    _pending.removeRange(0, n);
    if (_pending.isEmpty) return;
    _slicing = true;
    Timer.run(() {
      _slicing = false;
      _flushSliced();
    });
  }

  /// Commit the queued writes in one transaction.
  void flush() {
    _flushTimer?.cancel();
    _flushTimer = null;
    final db = _db;
    if (db == null || _pending.isEmpty) return;
    final work = List.of(_pending);
    _pending.clear();
    _lastFlushMs = DateTime.now().millisecondsSinceEpoch;
    _commit(work);
  }

  void _commit(List<(String, List<Object?>)> work) {
    final db = _db;
    if (db == null) return;
    try {
      db.transaction(() {
        for (final (sql, params) in work) {
          db.execute(sql, params);
        }
      });
    } catch (e) {
      LogService.instance.add('People: commit of ${work.length} writes failed: $e');
    }
  }

  void close() {
    _gen++;
    flush();
    _flushTimer?.cancel();
    _flushTimer = null;
    _db?.dispose();
    _db = null;
  }

  void _put(String holder, XprsIdentity id) {
    id.savedMs = id.lastMs;
    _write(
      'INSERT INTO identities(holder,type,value,evidence,first_ms,last_ms,'
      'via,scope) VALUES(?,?,?,?,?,?,?,?) '
      'ON CONFLICT(holder,type,value) DO UPDATE SET '
      'evidence=excluded.evidence, last_ms=excluded.last_ms, '
      'via=excluded.via, scope=excluded.scope',
      [
        holder,
        id.type,
        id.value,
        id.evidence.index,
        id.firstMs,
        id.lastMs,
        id.via,
        id.scope,
      ],
    );
  }

  // ── Writing ─────────────────────────────────────────────────────────────

  /// [holder] (an npub, or an [unclaimed] name) has the identity
  /// [type]:[value], learned as [evidence]. Returns whether anything new was
  /// learned: a new identity, or stronger evidence for a known one.
  ///
  /// Evidence only ever rises: a callsign the key signed for is not made
  /// "observed" again by the next announce that carries it. [scope] is the
  /// holder's own word and replaces the one held when given.
  bool note(String holder, String type, String value,
      {required XprsIdEvidence evidence, String via = '', String? scope}) {
    final h = holder.trim();
    final v = XprsIdType.normalise(type, value);
    if (h.isEmpty || type.isEmpty || v.isEmpty) return false;
    // A callsign another key holds is not filed under this one (6.4.2):
    // a colliding key would otherwise sit beside the holder, be replayed
    // and handed on.
    if ((type == XprsIdType.callsign || type == XprsIdType.licence) &&
        !isUnclaimed(h)) {
      final lh = leaseHolder(v);
      if (lh != null && lh != h) return false;
    }
    final now = nowMs();
    noted++;

    var list = _by.remove(h); // re-insert: touched now
    list ??= [];
    _by[h] = list;

    XprsIdentity? id;
    for (final e in list) {
      if (e.type == type && e.value == v) {
        id = e;
        break;
      }
    }
    if (id != null) {
      final stronger = evidence.index > id.evidence.index;
      final rescoped = scope != null && scope != id.scope;
      final later = now - id.savedMs >= _lastStepMs;
      if (stronger) id.evidence = evidence;
      if (rescoped) id.scope = scope;
      if (via.isNotEmpty && (stronger || id.via.isEmpty)) id.via = via;
      id.lastMs = now;
      // Seen again within the hour: memory has the new time, the store
      // keeps the older one. A write per packet heard is what the cost
      // rules forbid.
      if (stronger || rescoped || later) _put(h, id);
      return stronger || rescoped;
    }

    id = XprsIdentity(type, v, evidence, now, now, via: via, scope: scope ?? '');
    list.add(id);
    _index.putIfAbsent(_k(type, v), () => {}).add(h);
    _put(h, id);
    _trimType(h, list, type);
    _trimHolders();
    return true;
  }

  void _trimType(String holder, List<XprsIdentity> list, String type) {
    final same = [for (final e in list) if (e.type == type) e];
    if (same.length <= perType) return;
    // The weakest evidence, then the one seen longest ago, leaves.
    same.sort((a, b) {
      final c = a.evidence.index.compareTo(b.evidence.index);
      return c != 0 ? c : a.lastMs.compareTo(b.lastMs);
    });
    for (final drop in same.take(same.length - perType)) {
      _drop(holder, list, drop);
    }
  }

  void _drop(String holder, List<XprsIdentity> list, XprsIdentity id) {
    list.remove(id);
    final k = _k(id.type, id.value);
    final hs = _index[k];
    hs?.remove(holder);
    if (hs != null && hs.isEmpty) _index.remove(k);
    _write('DELETE FROM identities WHERE holder=? AND type=? AND value=?',
        [holder, id.type, id.value]);
  }

  void _trimHolders() {
    while (_by.length > maxHolders) {
      // The one touched longest ago that holds nothing signed or derived;
      // failing that, simply the one touched longest ago.
      String? victim;
      for (final e in _by.entries) {
        if (!e.value.any((i) => i.evidence.index >= XprsIdEvidence.signed.index)) {
          victim = e.key;
          break;
        }
      }
      victim ??= _by.keys.first;
      forget(victim);
      evicted++;
    }
  }

  /// Forget [holder] and everything it held.
  void forget(String holder) {
    final list = _by.remove(holder);
    if (list == null) return;
    for (final id in list) {
      final k = _k(id.type, id.value);
      final hs = _index[k];
      hs?.remove(holder);
      if (hs != null && hs.isEmpty) _index.remove(k);
    }
    _write('DELETE FROM identities WHERE holder=?', [holder]);
    _saidTs.removeWhere((k, _) => k.startsWith('$holder|'));
    _write('DELETE FROM said WHERE holder=?', [holder]);
  }

  /// The holder withdrew [type]:[value] (a `-` on the wire), or the owner of
  /// this device removed a note.
  bool remove(String holder, String type, String value) {
    final list = _by[holder];
    final v = XprsIdType.normalise(type, value);
    if (list == null || v.isEmpty) return false;
    for (final id in list) {
      if (id.type == type && id.value == v) {
        _drop(holder, list, id);
        if (list.isEmpty) _by.remove(holder);
        return true;
      }
    }
    return false;
  }

  /// [type]:[value] turned out not to be [callsign]'s (the device at that
  /// address proved it is somebody else): taken off every holder that has
  /// both. How many were removed.
  int disown(String callsign, String type, String value) {
    final c = XprsIdType.normalise(callType(callsign), callsign);
    final v = XprsIdType.normalise(type, value);
    if (c.isEmpty || v.isEmpty) return 0;
    var n = 0;
    for (final h in List.of(_index[_k(type, v)] ?? const <String>{})) {
      final list = _by[h] ?? const <XprsIdentity>[];
      final names = isUnclaimed(h)
          ? h == unclaimed(callType(callsign), c)
          : list.any((e) => e.type == callType(callsign) && e.value == c);
      if (names && remove(h, type, v)) n++;
    }
    return n;
  }

  /// The device at [type]:[value] names itself as one of [keep] now: the
  /// address leaves every other person who had it from an announce. What a
  /// holder signed for stays, and so does a station's or a bot's, which
  /// share their person's address. How many were removed.
  int leftAddress(String type, String value, {required Set<String> keep}) {
    final v = XprsIdType.normalise(type, value);
    final hs = _index[_k(type, v)];
    if (hs == null || hs.length < 2) return 0;
    var n = 0;
    for (final h in List.of(hs)) {
      if (keep.contains(h)) continue;
      final list = _by[h] ?? const <XprsIdentity>[];
      if (list.any((e) =>
          e.type == XprsIdType.callsign && !e.value.startsWith('X1'))) {
        continue;
      }
      if (list.any((e) =>
              e.type == type &&
              e.value == v &&
              e.via == 'rns' &&
              e.evidence.index <= XprsIdEvidence.observed.index) &&
          remove(h, type, v)) {
        n++;
      }
    }
    return n;
  }

  /// The key [npub] proved it is who the keyless record [type]:[value] was
  /// about: what that record held becomes the person's, as [evidence] at
  /// most (what was only observed of a stranger stays observed), and the
  /// record is gone. A record that does not exist costs nothing.
  void claim(String npub, String type, String value,
      {XprsIdEvidence evidence = XprsIdEvidence.signed}) {
    final from = unclaimed(type, value);
    final list = _by[from];
    note(npub, type, value, evidence: evidence);
    if (list == null) return;
    for (final id in List.of(list)) {
      if (id.type == type && id.value == XprsIdType.normalise(type, value)) {
        continue;
      }
      note(npub, id.type, id.value,
          evidence: id.evidence.index < evidence.index ? id.evidence : evidence,
          via: id.via,
          scope: id.scope.isEmpty ? null : id.scope);
    }
    forget(from);
  }

  /// The identity type of a callsign: the derived kind for `X1` to `X5`,
  /// an issued one for anything else (XPRS.md 3, 6.4.2).
  static String callType(String callsign) {
    final c = callsign.trim().toUpperCase();
    return c.length >= 2 &&
            c.codeUnitAt(0) == 0x58 /* X */ &&
            c.codeUnitAt(1) >= 0x31 &&
            c.codeUnitAt(1) <= 0x36 /* X1-X5, and X6 a collection */
        ? XprsIdType.callsign
        : XprsIdType.licence;
  }

  /// Whoever goes by [callsign]: the person when a key is known for it,
  /// else the keyless record of that callsign. Never empty for a callsign.
  String holderOfCall(String callsign) {
    final t = callType(callsign);
    return personWith(t, callsign) ?? unclaimed(t, callsign);
  }

  /// [callsign] has the identity [type]:[value], filed under the person
  /// when the key is known and under the callsign's keyless record until
  /// then ([claim] folds it in when the key arrives).
  bool noteForCall(String callsign, String type, String value,
      {required XprsIdEvidence evidence, String via = ''}) {
    final c = XprsIdType.normalise(callType(callsign), callsign);
    if (c.isEmpty) return false;
    final holder = holderOfCall(c);
    if (isUnclaimed(holder) && (_by[holder]?.isEmpty ?? true)) {
      // The record names itself: its callsign is its first identity.
      note(holder, callType(c), c, evidence: XprsIdEvidence.observed, via: via);
    }
    return note(holder, type, value, evidence: evidence, via: via);
  }

  /// How long the same address must keep answering for one callsign before
  /// it is taken as that station's own. A phone's Bluetooth address rotates
  /// about every quarter of an hour; a board's never does.
  static const Duration stableAfter = Duration(minutes: 30);

  /// `callsign|type|value` -> when it was first seen. Bounded, oldest out.
  final Map<String, int> _seenSince = {};

  /// The same, as the strings arrived, and when the pair was last looked at.
  final Map<String, int> _addressChecked = {};
  static const int _addressEvery = 5 * 60 * 1000;
  static const int _seenMax = 256;

  /// [callsign] was heard directly from the hardware address [value] (a
  /// Bluetooth or WLAN address). Filed as observed only once the same
  /// address has gone on answering for [stableAfter]: an address that
  /// rotates never gets there, so nothing has to guess from its bits which
  /// kind it is. Returns whether it was filed now.
  bool noteAddress(String callsign, String type, String value) {
    // Called for every packet off a radio. The same callsign from the same
    // address is the usual case and is settled by one map lookup on the
    // strings as they came: the normalising, the regular expressions and
    // the search for the holder below run once a pair per [_addressEvery]
    // (performance.md 8.13: count the operations per packet).
    final raw = '$callsign|$type|$value';
    final now0 = nowMs();
    final seen = _addressChecked[raw];
    if (seen != null && now0 - seen < _addressEvery) return false;
    if (seen == null && _addressChecked.length >= _seenMax) {
      _addressChecked.remove(_addressChecked.keys.first);
    }
    _addressChecked[raw] = now0;
    final c = XprsIdType.normalise(callType(callsign), callsign);
    final v = XprsIdType.normalise(type, value);
    if (c.isEmpty || v.isEmpty) return false;
    final holder = holderOfCall(c);
    if ((_by[holder] ?? const <XprsIdentity>[])
        .any((e) => e.type == type && e.value == v)) {
      // Known already: only the time moves.
      return note(holder, type, v, evidence: XprsIdEvidence.observed);
    }
    final key = '$c|$type|$v';
    final now = nowMs();
    final since = _seenSince[key];
    if (since == null) {
      if (_seenSince.length >= _seenMax) {
        _seenSince.remove(_seenSince.keys.first);
      }
      _seenSince[key] = now;
      return false;
    }
    if (now - since < stableAfter.inMilliseconds) return false;
    _seenSince.remove(key);
    return noteForCall(c, type, v, evidence: XprsIdEvidence.observed, via: type);
  }

  /// Another identity of whoever goes by [callsign], best first.
  List<String> reachCall(String callsign, String wanted,
          {XprsIdEvidence min = XprsIdEvidence.relayed}) =>
      reach(callType(callsign), callsign, wanted, min: min);

  // ── What a person says of themselves (XPRS.md 6.3.3) ────────────────────

  /// The mark on an identity that came from the holder's own statement, as
  /// opposed to one this station worked out.
  static const String said = 'said';

  /// `holder|type` -> `ts` of the newest statement of that kind.
  Map<String, int> _saidTs = {};

  /// [holder] stated, in a packet their key signed at [tsMs], that their
  /// identities of kind [idtype] are [data] (comma-separated; `-` withdraws
  /// the kind), to be told on as far as [scope].
  ///
  /// The newest statement of a kind replaces that kind: what an earlier one
  /// stated and this one does not is gone. What this station learned by
  /// itself (an address it saw, a derived callsign) is not the holder's to
  /// withdraw and stays. An older statement than the one held is ignored.
  /// A kind this station does not know is kept as written. Returns whether
  /// anything changed.
  bool stated(String holder, String idtype, String data,
      {required int tsMs, String scope = ''}) {
    final h = holder.trim();
    final type = idtype.trim().toLowerCase();
    if (h.isEmpty || isUnclaimed(h) || type.isEmpty) return false;
    final key = _k(h, type);
    if (tsMs <= (_saidTs[key] ?? 0)) return false;
    _saidTs[key] = tsMs;
    _write(
        'INSERT INTO said(holder,type,ts) VALUES(?,?,?) '
        'ON CONFLICT(holder,type) DO UPDATE SET ts=excluded.ts',
        [h, type, tsMs]);

    final want = <String>[];
    if (data.trim() != '-') {
      for (final raw in data.split(',')) {
        final v = XprsIdType.normalise(type, raw);
        // A Telegram group is a group's identity, an account a person's:
        // neither claims the other's (XPRS.md 6.3.3, 10.1).
        if (type == XprsIdType.telegram &&
            XprsIdType.isTelegramGroup(v) != h.startsWith('X5')) {
          continue;
        }
        if (v.isNotEmpty && !want.contains(v)) want.add(v);
        if (want.length >= perType) break;
      }
    }
    var changed = false;
    final list = _by[h];
    if (list != null) {
      for (final id in List.of(list)) {
        if (id.type == type && id.via == said && !want.contains(id.value)) {
          _drop(h, list, id);
          changed = true;
        }
      }
      if (list.isEmpty) _by.remove(h);
    }
    for (final v in want) {
      final was = of(h, type: type).where((e) => e.value == v).firstOrNull;
      if (was == null || was.via != said || was.scope != scope) changed = true;
      note(h, type, v,
          evidence: XprsIdEvidence.signed, via: said, scope: scope);
      // An identity already signed another way keeps its evidence; the mark
      // and the scope are the statement's.
      final now = of(h, type: type).where((e) => e.value == v).firstOrNull;
      if (now != null && now.via != said) {
        now.via = said;
        _put(h, now);
      }
    }
    if (watchers.isNotEmpty) _tell();
    return changed;
  }

  /// What whoever goes by [callsign] stated of themselves, by kind, in the
  /// order the kinds were first learned: for a screen on this device, which
  /// received each statement within its scope. Empty for somebody who
  /// stated nothing.
  Map<String, List<String>> saidByCall(String callsign) {
    final out = <String, List<String>>{};
    for (final e in of(holderOfCall(callsign))) {
      if (e.via == said) out.putIfAbsent(e.type, () => []).add(e.value);
    }
    return out;
  }

  /// What [holder] stated of themselves that may be told to somebody at
  /// [reach] (`local`, `regional` or `global`): the identities whose scope
  /// admits it. An identity nobody stated has no scope and is never told.
  List<XprsIdentity> tellable(String holder, {required String reach}) => [
        for (final e in of(holder))
          if (e.via == said && _admits(e.scope, reach)) e
      ];

  /// 9.11: no scope is global; `local` goes nowhere past earshot;
  /// `regional` or country codes stop short of the whole network.
  static bool _admits(String scope, String reach) {
    final s = scope.trim().toLowerCase();
    if (s.isEmpty || s == 'global') return true;
    if (reach == 'local') return true;
    if (reach == 'regional') return s != 'local';
    return false;
  }

  // ── Reading ─────────────────────────────────────────────────────────────

  /// What [holder] has, the strongest evidence first and, within it, the
  /// one seen last. [type] narrows it; [min] leaves out weaker evidence.
  List<XprsIdentity> of(String holder,
      {String? type, XprsIdEvidence min = XprsIdEvidence.relayed}) {
    final list = _by[holder.trim()];
    if (list == null) return const [];
    final out = [
      for (final e in list)
        if ((type == null || e.type == type) && e.evidence.index >= min.index)
          e
    ];
    out.sort((a, b) {
      final c = b.evidence.index.compareTo(a.evidence.index);
      return c != 0 ? c : b.lastMs.compareTo(a.lastMs);
    });
    return out;
  }

  /// The values of one type [holder] has, best first.
  List<String> valuesOf(String holder, String type,
          {XprsIdEvidence min = XprsIdEvidence.relayed}) =>
      [for (final e in of(holder, type: type, min: min)) e.value];

  /// Who has [type]:[value], the strongest claim first. Several when it is
  /// contested; a caller that needs one takes the first and knows it may be
  /// one of several.
  List<String> holders(String type, String value,
      {XprsIdEvidence min = XprsIdEvidence.relayed, bool people = false}) {
    final v = XprsIdType.normalise(type, value);
    final hs = _index[_k(type, v)];
    if (hs == null) return const [];
    final rows = <(String, XprsIdentity)>[];
    for (final h in hs) {
      if (people && isUnclaimed(h)) continue;
      for (final e in _by[h] ?? const <XprsIdentity>[]) {
        if (e.type == type && e.value == v && e.evidence.index >= min.index) {
          rows.add((h, e));
        }
      }
    }
    rows.sort((a, b) {
      final c = b.$2.evidence.index.compareTo(a.$2.evidence.index);
      return c != 0 ? c : b.$2.lastMs.compareTo(a.$2.lastMs);
    });
    return [for (final r in rows) r.$1];
  }

  // ── Whose account it is, proven from both sides (XPRS.md 6.3.3) ──────────

  /// `type|value` to the key the account itself named.
  Map<String, String> _named = {};
  static const int maxNamed = 20000;

  /// The account [type]:[value], speaking on its own network, named the person
  /// [holder]. Only for a caller who knows it was the account: a session of it,
  /// or its own signed or authenticated words. Counts while [holder] states the
  /// account too, so the two may come in either order.
  void named(String type, String value, String holder) {
    final v = XprsIdType.normalise(type, value), h = holder.trim();
    if (v.isEmpty || h.isEmpty || isUnclaimed(h) || _named[_k(type, v)] == h) return;
    _named.remove(_k(type, v));
    _named[_k(type, v)] = h;
    if (_named.length > maxNamed) {
      final old = _named.keys.first;
      _named.remove(old);
      _write('DELETE FROM named WHERE k=?', [old]);
    }
    _write('INSERT OR REPLACE INTO named(k,holder,ts) VALUES(?,?,?)', [_k(type, v), h, nowMs()]);
    _tell();
  }

  /// The person proven to be behind the account [type]:[value], or null. What
  /// others claim changes nothing about it.
  String? ownerOf(String type, String value) {
    final v = XprsIdType.normalise(type, value);
    final h = _named[_k(type, v)];
    if (h == null) return null;
    final states = _by[h]?.any((e) =>
            e.type == type && e.value == v && e.evidence.index >= XprsIdEvidence.signed.index) ??
        false;
    return states ? h : null;
  }

  /// The person (npub) who has [type]:[value], or null. The strongest claim
  /// when there are several.
  String? personWith(String type, String value,
      {XprsIdEvidence min = XprsIdEvidence.relayed}) {
    final hs = holders(type, value, min: min, people: true);
    return hs.isEmpty ? null : hs.first;
  }

  // ── Who holds a callsign (XPRS.md 6.4.2) ────────────────────────────────
  //
  // An issued callsign has no arithmetic tie to a key, and a derived one
  // (`X1` to `X4`, `X6`) only proves its characters are a prefix of the key:
  // four of them are forged in about a million tries (XPRS.md 3). So every
  // callsign with a key is held by lease:
  //
  //   A callsign belongs to ONE key, for a year after that key was last
  //   heard under it. While that lease runs, any other key using the
  //   callsign is an impostor. After a year of silence the callsign is
  //   free, and the next key to claim it holds it. A key holds one callsign
  //   of each of its own kinds (one `X1`): claiming another gives up the
  //   first. Issued callsigns ride on an `X1` key, any number of them.
  //
  // `X5` is not leased: a group has a founding, not a key (10.1).
  //
  // hub1 (xprs_primary.dart) is the primary source: what it says of a
  // holder wins over every other archive and over what this station heard.
  //
  // Every time here is when THIS STATION heard something, on its own clock.
  // The date a packet carries (`ts:`) is whatever its author wrote: a forger
  // can date a packet to before the real holder ever spoke, and counted, that
  // would buy seniority with a lie. A packet dated last year and first heard
  // today is a day old here.

  /// How long a callsign stays its holder's after the holder was last heard.
  static const Duration leaseFor = Duration(days: 365);

  /// How much later an activity must be to be written to the store again.
  static const int _leaseStepMs = 24 * 60 * 60 * 1000;

  Map<String, XprsLease> _leases = {};
  final Map<String, int> _leaseSaved = {};

  int leasesTaken = 0,
      leasesRefused = 0,
      leasesExpired = 0,
      leasesMoved = 0,
      leasesSeeded = 0;

  /// This station IS the primary directory (hub1): it goes by what it heard
  /// and never defers to anybody, so the reference cannot be argued away.
  /// Set by the host from the archive's own name.
  bool selfIsPrimary = false;

  /// The archive standing in for hub1 while it is gone (XprsCanonical), or
  /// null.
  String? Function()? standIn;

  /// On hub1 alone: the archives it named, which recorded new callsigns while
  /// it was away. What they heard and hub1 has no holder for is taken over
  /// with the date they heard it first (6.4.2); every other line of theirs
  /// stays testimony.
  Set<String> Function()? deputies;

  /// When hub1 first heard [callsign], as its keys file says: what orders its
  /// stand-ins.
  int? primarySinceMs(String callsign) => _primary[_leaseKey(callsign)]?.sinceMs;

  /// Whether [callsign] is held by lease: every callsign with a key, which
  /// is all of them but a group's (`X5`).
  static bool isLeased(String callsign) {
    final c = callsign.trim();
    if (c.isEmpty) return false;
    return !(c.length >= 2 &&
        (c.codeUnitAt(0) | 0x20) == 0x78 /* x */ &&
        c.codeUnitAt(1) == 0x35 /* 5 */);
  }

  /// [callsign] as a lease is keyed: whole, uppercase, no device suffix.
  static String _leaseKey(String callsign) =>
      XprsIdType.normalise(callType(callsign), callsign);

  /// The kind of callsign a key holds one of: `X1`, `X2`, `X3`, `X4`, `X6`.
  /// Null for an issued callsign, of which a key may hold any number.
  static String? _kindOf(String c) =>
      callType(c) == XprsIdType.callsign ? c.substring(0, 2) : null;

  /// npub -> the callsign it holds of each kind (`X1` -> `X1WATT`).
  Map<String, Map<String, String>> _heldBy = {};

  void _index1(String c, String holder) {
    final k = _kindOf(c);
    if (k != null) _heldBy.putIfAbsent(holder, () => {})[k] = c;
  }

  // leaseHolder is asked per packet (the archive's key resolver): its answer
  // is kept until anything about leases or testimony changes, or the minute
  // turns (a lease can lapse by time alone).
  final Map<String, String?> _holderMemo = {};
  int _memoMinute = 0;
  void _changed() {
    _holderMemo.clear();
    _tell();
  }

  /// Told when a statement or the holder of a callsign changed: whoever waits
  /// to learn who somebody is (XprsIndex). Cheap and never throwing.
  final Set<void Function()> watchers = {};
  void _tell() {
    for (final w in watchers.toList()) {
      w();
    }
  }

  /// The key [npub] claims [callsign], in an identity packet it signed and
  /// this station heard NOW (or this station's own). Returns what became of
  /// the claim: [XprsClaim.derived] for a group, which is not leased.
  ///
  /// A derived callsign must come from the key by arithmetic (XPRS.md 3);
  /// that is the minimum, and the lease decides among the keys that pass.
  XprsClaim claimCallsign(String npub, String callsign) {
    if (!isLeased(callsign)) return XprsClaim.derived;
    final c = _leaseKey(callsign);
    final who = npub.trim();
    if (c.isEmpty || !who.startsWith('npub1')) return XprsClaim.refused;
    if (callType(c) == XprsIdType.callsign) {
      try {
        if (!NostrCrypto.callsignMatchesKey(c, NostrCrypto.decodeNpub(who))) {
          leasesRefused++;
          return XprsClaim.refused;
        }
      } catch (_) {
        return XprsClaim.refused;
      }
    }
    final now = nowMs();
    final held = _leases[c];
    // Somebody else holds it by what hub1 says, by what this station heard,
    // or by what its archivers agree they heard first: this key is the
    // impostor.
    final holder = leaseHolder(c);
    if (holder != null && holder != who) {
      leasesRefused++;
      return XprsClaim.refused;
    }
    if (held != null && held.holder == who) {
      _touchLease(c, held, now);
      return XprsClaim.held;
    }
    if (held != null) leasesExpired++;
    // One callsign of each kind per key: this one replaces the other.
    final kind = _kindOf(c);
    if (kind != null) {
      final was = _heldBy[who]?[kind];
      if (was != null && was != c && _leases[was]?.holder == who) {
        _leases.remove(was);
        _leaseSaved.remove(was);
        _write('DELETE FROM leases WHERE callsign=?', [was]);
        leasesMoved++;
      }
    }
    final lease = XprsLease(who, now, now);
    _leases[c] = lease;
    _index1(c, who);
    _saveLease(c, lease);
    _changed();
    leasesTaken++;
    return XprsClaim.taken;
  }

  /// Is [callsign] held by a key other than [npub]? The Profile screen asks
  /// it of the person's own callsigns: a key made offline may have picked
  /// one somebody already holds, and the archives refuse what it signs
  /// under it (6.4.2).
  bool heldByAnother(String callsign, String npub) {
    final h = leaseHolder(callsign);
    return h != null && npub.isNotEmpty && h != npub;
  }

  /// The way out for [npub] when another key holds [wearing], a callsign
  /// its key derives: the next longer label of the same key that nobody
  /// else holds (`X1QPZR` to `X1QPZR8`, XPRS.md 3.0.1), or null when
  /// [wearing] is not contested, is not derived, or no longer label is free.
  String? longerLabel(String wearing, String npub) {
    final c = _leaseKey(wearing);
    if (callType(c) != XprsIdType.callsign || c.startsWith('X5')) return null;
    if (!heldByAnother(c, npub)) return null;
    final String hex;
    try {
      hex = NostrCrypto.decodeNpub(npub.trim());
      if (!NostrCrypto.callsignMatchesKey(c, hex)) return null;
    } catch (_) {
      return null;
    }
    final kind = c.substring(0, 2);
    for (var n = c.length - 1; n <= NostrCrypto.kMaxCallsignLength; n++) {
      final l = '$kind${NostrCrypto.deriveCallsign(hex, length: n)}';
      if (!heldByAnother(l, npub)) return l;
    }
    return null;
  }

  /// The key that holds [callsign] now, or null when nobody does.
  ///
  /// What hub1 says, first ([primaryHolder]); then this station's own
  /// observation, unless the archives it relies on AGREE on a holder they
  /// heard before this station heard anybody ([agreedHolder]). A station
  /// that was not there takes the word of the ones that were; a station
  /// that was there first is not talked out of it, except by hub1.
  String? leaseHolder(String callsign) {
    if (!isLeased(callsign)) return null;
    final c = _leaseKey(callsign);
    final now = nowMs();
    final minute = now ~/ 60000;
    if (minute != _memoMinute) {
      _memoMinute = minute;
      _holderMemo.clear();
    }
    if (_holderMemo.containsKey(c)) return _holderMemo[c];
    final out = _holderNow(c, now);
    if (_holderMemo.length >= 4096) _holderMemo.remove(_holderMemo.keys.first);
    _holderMemo[c] = out;
    return out;
  }

  String? _holderNow(String c, int now) {
    if (!selfIsPrimary) {
      final p = primaryHolder(c);
      if (p != null) return p;
      // hub1 says nothing of it and is gone: the archive standing in for it
      // answers in its place (6.4.2, XprsCanonical).
      final s = standIn?.call();
      final l = s == null ? null : _witness[c]?[s];
      if (l != null && now - l.lastMs <= leaseFor.inMilliseconds) return l.holder;
    }
    final own = _leases[c];
    final live = own != null && now - own.lastMs <= leaseFor.inMilliseconds;
    final agreed = agreedHolder(c);
    if (agreed != null &&
        (!live || (agreed.holder != own.holder && agreed.sinceMs < own.sinceMs))) {
      return agreed.holder;
    }
    return live ? own.holder : null;
  }

  // ── What archivers witnessed (the agreement between stations) ───────────
  //
  // A fresh station has heard nothing, and a history replay teaches it
  // nothing here: a replayed packet is only as old as its own word. So who
  // held a callsign before this station arrived is learned from the
  // archivers that were there, in their directory (XprsDirectory keyLine):
  // the key each heard holding the callsign, and when it first and last
  // heard it.
  //
  // One archiver may lie. A holder is taken from testimony only when MOST of
  // the archivers that say anything about the callsign name the same key
  // (with one archiver, its word: it is the one this station chose). Among
  // those that agree, the holder's seniority is the MEDIAN of their first
  // hearings, so a single early date does not move it.

  /// callsign -> archiver -> what it said.
  Map<String, Map<String, XprsLease>> _witness = {};
  static const int _witnessCalls = 8192;
  static const int _witnessPerCall = 8;

  /// callsign -> what hub1 said. Kept apart from the other archives: it is
  /// not one vote among several, and its listing names every holder.
  Map<String, XprsLease> _primary = {};

  /// Callsigns hub1 is believed about, at most: its listing's own cap.
  static const int primaryMax = 50000;

  /// How hub1's testimony is filed in the `witness` table: a name no
  /// archive can have, so nothing but [witnessPrimary] writes it.
  static const String _primaryRow = '!primary';

  int witnessed = 0, primaryWitnessed = 0;

  /// hub1 says it heard [npub] holding [callsign] from [sinceMs] to
  /// [lastMs]. Only for testimony that came signed by hub1 (its listing,
  /// named by its signed announcement): the caller checked that.
  void witnessPrimary(String callsign, String npub,
      {required int sinceMs, required int lastMs}) {
    if (!isLeased(callsign)) return;
    final c = _leaseKey(callsign);
    final who = npub.trim();
    final now = nowMs();
    const skew = 24 * 60 * 60 * 1000;
    if (c.isEmpty || !who.startsWith('npub1')) return;
    if (sinceMs <= 0 || sinceMs > lastMs + skew || lastMs > now + skew) return;
    final was = _primary.remove(c);
    if (_primary.length >= primaryMax) {
      final gone = _primary.keys.first;
      _primary.remove(gone);
      _write('DELETE FROM witness WHERE callsign=? AND archiver=?',
          [gone, _primaryRow]);
    }
    _primary[c] = XprsLease(who, sinceMs, lastMs);
    primaryWitnessed++;
    if (was != null &&
        was.holder == who &&
        was.sinceMs == sinceMs &&
        was.lastMs == lastMs) {
      return;
    }
    _changed();
    _write(
        'INSERT INTO witness(callsign,archiver,holder,since_ms,last_ms) '
        'VALUES(?,?,?,?,?) ON CONFLICT(callsign,archiver) DO UPDATE SET '
        'holder=excluded.holder, since_ms=excluded.since_ms, '
        'last_ms=excluded.last_ms',
        [c, _primaryRow, who, sinceMs, lastMs]);
  }

  /// The holder hub1 names for [callsign], while what it said is live.
  String? primaryHolder(String callsign) {
    final l = _primary[_leaseKey(callsign)];
    if (l == null || nowMs() - l.lastMs > leaseFor.inMilliseconds) return null;
    return l.holder;
  }

  /// How many callsigns hub1 named (for the status).
  int get primaryCount => _primary.length;

  /// [archiver] says, in its directory, that it heard [npub] holding
  /// [callsign] from [sinceMs] to [lastMs] (its own clock). A time in the
  /// future, or an order that cannot be, is not testimony.
  void witness(String archiver, String callsign, String npub,
      {required int sinceMs, required int lastMs}) {
    if (!isLeased(callsign)) return;
    final c = _leaseKey(callsign);
    final a = archiver.trim().toUpperCase().split('-').first;
    final who = npub.trim();
    final now = nowMs();
    const skew = 24 * 60 * 60 * 1000;
    if (c.isEmpty || a.isEmpty || !who.startsWith('npub1')) return;
    if (sinceMs <= 0 || sinceMs > lastMs + skew || lastMs > now + skew) return;
    _changed();
    var by = _witness.remove(c); // re-insert: touched now
    by ??= {};
    if (_witness.length >= _witnessCalls) {
      final gone = _witness.keys.first;
      _witness.remove(gone);
      _write('DELETE FROM witness WHERE callsign=?', [gone]);
    }
    _witness[c] = by;
    if (!by.containsKey(a) && by.length >= _witnessPerCall) {
      final gone = by.keys.first;
      by.remove(gone);
      _write('DELETE FROM witness WHERE callsign=? AND archiver=?', [c, gone]);
    }
    final was = by[a];
    by[a] = XprsLease(who, sinceMs, lastMs);
    witnessed++;
    if (selfIsPrimary && (deputies?.call().contains(a) ?? false)) {
      final own = _leases[c];
      if (own == null || now - own.lastMs > leaseFor.inMilliseconds) {
        final l = _leases[c] = XprsLease(who, sinceMs, lastMs);
        _index1(c, who);
        _saveLease(c, l);
      }
    }
    // The same words again are not written again: a directory is read
    // every time it changes, and most of its lines have not.
    if (was != null &&
        was.holder == who &&
        was.sinceMs == sinceMs &&
        was.lastMs == lastMs) {
      return;
    }
    _write(
        'INSERT INTO witness(callsign,archiver,holder,since_ms,last_ms) '
        'VALUES(?,?,?,?,?) ON CONFLICT(callsign,archiver) DO UPDATE SET '
        'holder=excluded.holder, since_ms=excluded.since_ms, '
        'last_ms=excluded.last_ms',
        [c, a, who, sinceMs, lastMs]);
  }

  /// The holder the archivers agree on for [callsign], with the median of
  /// their first hearings as its seniority, or null: nobody said anything,
  /// what they said has lapsed, or they do not agree.
  XprsLease? agreedHolder(String callsign) {
    final by = _witness[_leaseKey(callsign)];
    if (by == null || by.isEmpty) return null;
    final now = nowMs();
    final live = [
      for (final l in by.values)
        if (now - l.lastMs <= leaseFor.inMilliseconds) l
    ];
    if (live.isEmpty) return null;
    final votes = <String, List<XprsLease>>{};
    for (final l in live) {
      votes.putIfAbsent(l.holder, () => []).add(l);
    }
    String? best;
    for (final e in votes.entries) {
      if (best == null || e.value.length > votes[best]!.length) best = e.key;
    }
    final said = votes[best]!;
    // Most of those who spoke: a tie is no agreement.
    if (said.length * 2 <= live.length) return null;
    final firsts = [for (final l in said) l.sinceMs]..sort();
    final lasts = [for (final l in said) l.lastMs]..sort();
    return XprsLease(best!, firsts[firsts.length ~/ 2], lasts.last);
  }

  /// What THIS station heard itself, for its own directory: the live leases,
  /// newest activity first. Never what an archiver told it: testimony
  /// repeated as testimony would let one voice count many times.
  List<XprsLease> ownLeases({int max = primaryMax}) {
    final now = nowMs();
    final out = <XprsLease>[];
    for (final e in _leases.entries) {
      if (now - e.value.lastMs > leaseFor.inMilliseconds) continue;
      out.add(XprsLease(e.value.holder, e.value.sinceMs, e.value.lastMs)
        ..callsign = e.key);
    }
    out.sort((a, b) => b.lastMs.compareTo(a.lastMs));
    return out.length > max ? out.sublist(0, max) : out;
  }

  /// The lease on [callsign] as it stands, live or lapsed, or null.
  XprsLease? leaseOf(String callsign) => _leases[_leaseKey(callsign)];

  /// The callsign of kind [kind] (`X1`) that [npub] holds here, or null.
  String? heldOfKind(String npub, String kind) {
    final c = _heldBy[npub.trim()]?[kind];
    return c != null && _leases[c]?.holder == npub.trim() ? c : null;
  }

  /// The weekly pass (XprsArchive.lastHeardByCallsign): the newest time
  /// this station's archive heard each callsign, on its own clock. A lease
  /// takes the newer of what it has and what the archive says, so the year
  /// counts from the last time the callsign was heard. The archive holds no
  /// packet signed by another key (it drops them as forged), so whatever it
  /// heard under the callsign was the holder or unsigned. Returns how many
  /// leases moved.
  int heardAt(Map<String, int> lastHeardMs) {
    var moved = 0;
    final now = nowMs();
    for (final e in lastHeardMs.entries) {
      final c = _leaseKey(e.key);
      final l = _leases[c];
      if (l == null) continue;
      final t = e.value > now ? now : e.value;
      if (t <= l.lastMs) continue;
      // Back after its lease lapsed, with nobody having taken the callsign
      // meanwhile: held afresh from then.
      if (t - l.lastMs > leaseFor.inMilliseconds) l.sinceMs = t;
      l.lastMs = t;
      _saveLease(c, l);
      moved++;
    }
    if (moved > 0) _changed();
    return moved;
  }

  /// Once, on the first start that leases derived callsigns: every
  /// callsign this record already ties to a key by arithmetic or by
  /// signature is given to the key heard earliest, so nobody becomes the
  /// first claimant by accident on the day of the update. One callsign of
  /// each kind per key: the one heard last. Nothing already leased moves.
  int seedFromIdentities() {
    final best = <String, (String, XprsIdentity)>{};
    for (final h in _by.entries) {
      if (isUnclaimed(h.key) || !h.key.startsWith('npub1')) continue;
      for (final id in h.value) {
        if (id.type != XprsIdType.callsign ||
            id.evidence.index < XprsIdEvidence.signed.index ||
            !isLeased(id.value)) {
          continue;
        }
        final was = best[id.value];
        if (was == null || id.firstMs < was.$2.firstMs) {
          best[id.value] = (h.key, id);
        }
      }
    }
    // One per kind per key: keep the one this station heard last.
    final perKey = <String, (String, XprsIdentity)>{};
    for (final e in best.entries) {
      final kind = _kindOf(e.key);
      if (kind == null) continue;
      final k = '${e.value.$1}|$kind';
      final was = perKey[k];
      if (was == null || e.value.$2.lastMs > was.$2.lastMs) {
        perKey[k] = (e.key, e.value.$2);
      }
    }
    var n = 0;
    for (final e in perKey.entries) {
      final c = e.value.$1;
      if (_leases.containsKey(c)) continue;
      final holder = e.key.substring(0, e.key.lastIndexOf('|'));
      if (heldOfKind(holder, _kindOf(c)!) != null) continue;
      try {
        if (!NostrCrypto.callsignMatchesKey(c, NostrCrypto.decodeNpub(holder))) {
          continue;
        }
      } catch (_) {
        continue;
      }
      final id = e.value.$2;
      final l = XprsLease(holder, id.firstMs, id.lastMs);
      _leases[c] = l;
      _index1(c, holder);
      _saveLease(c, l);
      n++;
    }
    leasesSeeded += n;
    if (n > 0) _changed();
    return n;
  }

  void _touchLease(String c, XprsLease l, int now) {
    if (now <= l.lastMs) return;
    // A holder back after its lease lapsed, with nobody having taken the
    // callsign meanwhile, holds it afresh from now.
    if (now - l.lastMs > leaseFor.inMilliseconds) {
      l.sinceMs = now;
      _changed();
    }
    l.lastMs = now;
    // Memory has the time; the store gets it once a day at most.
    if (now - (_leaseSaved[c] ?? 0) >= _leaseStepMs) _saveLease(c, l);
  }

  void _saveLease(String c, XprsLease l) {
    _leaseSaved[c] = l.lastMs;
    _write(
        'INSERT INTO leases(callsign,holder,since_ms,last_ms) VALUES(?,?,?,?) '
        'ON CONFLICT(callsign) DO UPDATE SET holder=excluded.holder, '
        'since_ms=excluded.since_ms, last_ms=excluded.last_ms',
        [c, l.holder, l.sinceMs, l.lastMs]);
  }

  /// Every person whose key SIGNED for the issued callsign [callsign]
  /// (6.4.2), the first to do so first. Any of them may sign as it; none
  /// outranks another. Empty for a callsign a key derives: that has one
  /// key, by arithmetic.
  List<String> signersOfLicence(String callsign) {
    if (callType(callsign) != XprsIdType.licence) return const [];
    final v = XprsIdType.normalise(XprsIdType.licence, callsign);
    final hs = _index[_k(XprsIdType.licence, v)];
    if (hs == null) return const [];
    final rows = <(String, int)>[];
    for (final h in hs) {
      if (isUnclaimed(h)) continue;
      for (final e in _by[h] ?? const <XprsIdentity>[]) {
        if (e.type == XprsIdType.licence &&
            e.value == v &&
            e.evidence.index >= XprsIdEvidence.signed.index) {
          rows.add((h, e.firstMs));
        }
      }
    }
    rows.sort((a, b) => a.$2.compareTo(b.$2));
    return [for (final r in rows) r.$1];
  }

  /// More than one key holds [type]:[value] (6.4.2: an issued callsign has
  /// no arithmetic tie to any key, so two may announce it and both verify).
  bool contested(String type, String value) =>
      holders(type, value, people: true).length > 1;

  /// Another identity of whoever has [type]:[value]: "the Reticulum identity
  /// of the station whose callsign is X3PTZM". Through the person when there
  /// is one, else through the keyless record. Best first.
  List<String> reach(String type, String value, String wanted,
      {XprsIdEvidence min = XprsIdEvidence.relayed}) {
    final out = <String>[];
    for (final h in holders(type, value)) {
      for (final v in valuesOf(h, wanted, min: min)) {
        if (!out.contains(v)) out.add(v);
      }
    }
    return out;
  }

  /// A time this record keeps for a pass that runs rarely (the weekly
  /// last-heard pass), or 0. Read from the store; 0 without one.
  int markOf(String name) {
    final db = _db;
    if (db == null) return _marks[name] ?? 0;
    try {
      final r = db.select('SELECT v FROM marks WHERE name=? LIMIT 1', [name]);
      return r.isEmpty ? 0 : r.first['v'] as int;
    } catch (_) {
      return _marks[name] ?? 0;
    }
  }

  void setMark(String name, int v) {
    _marks[name] = v;
    _write('INSERT OR REPLACE INTO marks(name,v) VALUES(?,?)', [name, v]);
  }

  final Map<String, int> _marks = {};

  /// The lease counts, for the archive status (`/api/xprs/archiver`).
  Map<String, dynamic> leaseStatusJson() => {
        'leases': _leases.length,
        'taken': leasesTaken,
        'refused': leasesRefused,
        'moved': leasesMoved,
        'seeded': leasesSeeded,
        'expired': leasesExpired,
        'fromPrimary': _primary.length,
        'primaryWitnessed': primaryWitnessed,
        'witnessed': witnessed,
        'selfIsPrimary': selfIsPrimary,
      };

  Map<String, dynamic> statusJson() => {
        'holders': _by.length,
        'people': _by.keys.where((h) => !isUnclaimed(h)).length,
        'identities': _by.values.fold<int>(0, (n, l) => n + l.length),
        'noted': noted,
        'evicted': evicted,
        'stored': ready,
      };

  void debugReset() {
    _named.clear();
    _flushTimer?.cancel();
    _flushTimer = null;
    _pending.clear();
    _by.clear();
    _index.clear();
    _saidTs.clear();
    _seenSince.clear();
    _addressChecked.clear();
    _lastFlushMs = 0;
    _leases.clear();
    _leaseSaved.clear();
    _heldBy.clear();
    _holderMemo.clear();
    _memoMinute = 0;
    _witness.clear();
    _primary.clear();
    _marks.clear();
    selfIsPrimary = false;
    witnessed = primaryWitnessed = 0;
    leasesTaken = leasesRefused = leasesExpired = 0;
    leasesMoved = leasesSeeded = 0;
    noted = evicted = 0;
    nowMs = () => DateTime.now().millisecondsSinceEpoch;
  }
}
