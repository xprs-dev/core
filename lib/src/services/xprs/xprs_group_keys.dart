/*
 * Collections' keys, and every closed group's record (XPRS.md 10.11, 10).
 *
 * A COLLECTION holds a keypair, because its archive is signed (10.11): its
 * private key lives here, in a profile store, encrypted in an encrypted
 * profile, apart from the profile's own nsec.
 *
 * A GROUP has no key (10.1): it is founded by a person and run by the chain
 * of admins its chosen archivers record (10.6). What this store keeps of a
 * group is its record: its founding and its admins' identity packets and its
 * `t:moderate` acts (xprs_group_acts), and which of them a chosen archiver
 * recorded (xprs_group_witnessed), so a restart replays the same roster.
 */
import 'package:hex/hex.dart';

import '../../storage/store_db.dart';
import 'package:reticulum/reticulum.dart';

/// A group this station holds the key for.
class XprsOwnGroup {
  const XprsOwnGroup(this.callsign, this.npub, this.nick, this.createdMs);

  /// The `X5` callsign, derived from the key (section 26.1).
  final String callsign;
  final String npub;

  /// The readable name `t:identity` carries in `nick:`, shown only when the
  /// signature verifies (section 9.3.1).
  final String nick;
  final int createdMs;
}

class XprsGroupKeys {
  XprsGroupKeys._();
  static final XprsGroupKeys instance = XprsGroupKeys._();

  ZxSqlDb? _db;

  bool get ready => _db != null;

  void init(String path) {
    close();
    final db = openStoreDb(path);
    db.execute('''
      CREATE TABLE IF NOT EXISTS xprs_groups(
        callsign TEXT PRIMARY KEY,
        npub     TEXT NOT NULL,
        nsec     TEXT NOT NULL,
        nick     TEXT NOT NULL DEFAULT '',
        created  INTEGER NOT NULL
      )''');
    // A group we are only a MEMBER of gets a row here too (npub set, nsec
    // empty), and its signed acts are kept in their own table -- so the roster
    // (26.4) is rebuilt from THIS store on restart, not scavenged from the
    // general archive where a cellular member's key binding never lands. One
    // durable home per X5 group, like a chat conversation's own store.
    db.execute('''
      CREATE TABLE IF NOT EXISTS xprs_group_acts(
        callsign TEXT NOT NULL,
        id       TEXT NOT NULL,
        wire     TEXT NOT NULL,
        ts       INTEGER NOT NULL,
        PRIMARY KEY(callsign, id)
      )''');
    // The acts and identities of a group one of its chosen archivers
    // recorded (XPRS.md 10.6.1): only those count as its admin's.
    db.execute('''
      CREATE TABLE IF NOT EXISTS xprs_group_witnessed(
        callsign TEXT NOT NULL,
        id       TEXT NOT NULL,
        PRIMARY KEY(callsign, id)
      )''');
    _db = db;
  }

  void close() {
    try {
      _db?.dispose();
    } catch (_) {
      // A store that will not close must not stop the next profile opening.
    }
    _db = null;
  }

  /// Mint a collection's key and the `X6` callsign it produces (10.11,
  /// plan-collections §2b.1). [pair]: a key minted already (off the isolate
  /// that draws: a curve operation there pauses the screen). A group is not
  /// made here: it has no key (10.1, XprsGroupOps.create).
  XprsOwnGroup? create({String nick = '', String prefix = 'X6', NostrKeyPair? pair}) {
    final db = _db;
    if (db == null || prefix != 'X6') return null;
    final kp = pair ?? NostrCrypto.generateKeyPair();
    final call = '$prefix${NostrCrypto.deriveCallsign(kp.publicKeyHex)}';
    final now = DateTime.now().millisecondsSinceEpoch;
    if (db.select('SELECT 1 FROM xprs_groups WHERE callsign = ? LIMIT 1', [call])
        .isNotEmpty) {
      return null;
    }
    db.execute(
        'INSERT INTO xprs_groups(callsign, npub, nsec, nick, created) '
        'VALUES(?,?,?,?,?)',
        [call, kp.npub, kp.nsec, nick.trim(), now]);
    return XprsOwnGroup(call, kp.npub, nick.trim(), now);
  }

  /// The private scalar a collection this station holds signs with, or null.
  BigInt? scalarFor(String callsign) {
    final db = _db;
    if (db == null) return null;
    final rows = db.select(
        'SELECT nsec FROM xprs_groups WHERE callsign = ? LIMIT 1',
        [callsign.trim().toUpperCase()]);
    if (rows.isEmpty) return null;
    try {
      var d = BigInt.zero;
      for (final b in HEX.decode(NostrCrypto.decodeNsec(
          (rows.first['nsec'] ?? '').toString()))) {
        d = (d << 8) | BigInt.from(b);
      }
      return d;
    } catch (_) {
      return null;
    }
  }

  /// The nsec of a key we hold (a collection's `X6` signs its archive with
  /// it, plan-collections §2b.1), or null.
  String? nsecFor(String callsign) {
    final rows = _db?.select(
        "SELECT nsec FROM xprs_groups WHERE callsign = ? AND nsec != ''",
        [callsign.trim().toUpperCase()]);
    if (rows == null || rows.isEmpty) return null;
    return (rows.first['nsec'] ?? '').toString();
  }

  /// The npub of a collection we hold, so its `t:identity` can carry `k:`.
  String? npubFor(String callsign) {
    final rows = _db?.select(
        'SELECT npub FROM xprs_groups WHERE callsign = ?',
        [callsign.trim().toUpperCase()]);
    if (rows == null || rows.isEmpty) return null;
    return (rows.first['npub'] ?? '').toString();
  }

  /// Whether this station holds a collection's private key. One indexed row.
  bool holdsKey(String callsign) {
    final rows = _db?.select(
        "SELECT 1 FROM xprs_groups WHERE callsign = ? AND nsec != ''",
        [callsign.trim().toUpperCase()]);
    return rows != null && rows.isNotEmpty;
  }

  /// Remember a collection's PUBLIC key (no private key). Insert-or-ignore,
  /// so it never clobbers an owner's row.
  void rememberGroupKey(String callsign, String npub) {
    final db = _db;
    final c = callsign.trim().toUpperCase();
    final k = npub.trim();
    if (db == null || c.isEmpty || k.isEmpty) return;
    db.execute(
        "INSERT OR IGNORE INTO xprs_groups(callsign, npub, nsec, nick, created)"
        " VALUES(?,?,'','',?)",
        [c, k, DateTime.now().millisecondsSinceEpoch]);
  }

  /// Keep one verified `t:moderate` act for a group, deduped by its section 5
  /// id. This is the roster's durable record (26.4).
  void putAct(String callsign, String id, String wire, int ts) {
    final db = _db;
    final c = callsign.trim().toUpperCase();
    if (db == null || c.isEmpty || id.isEmpty || wire.isEmpty) return;
    db.execute(
        'INSERT OR IGNORE INTO xprs_group_acts(callsign, id, wire, ts) '
        'VALUES(?,?,?,?)',
        [c, id, wire, ts]);
  }

  /// One act or identity of [callsign] a chosen archiver recorded (10.6.1).
  void putWitnessed(String callsign, String id) {
    final c = callsign.trim().toUpperCase();
    if (c.isEmpty || id.isEmpty) return;
    _db?.execute(
        'INSERT OR IGNORE INTO xprs_group_witnessed(callsign, id) VALUES(?,?)',
        [c, id]);
  }

  /// What a chosen archiver of [callsign] was found to have recorded.
  List<String> witnessedFor(String callsign) {
    final rows = _db?.select(
        'SELECT id FROM xprs_group_witnessed WHERE callsign = ? LIMIT 4096',
        [callsign.trim().toUpperCase()]);
    if (rows == null) return const [];
    return [for (final r in rows) (r['id'] ?? '').toString()];
  }

  /// The stored record of one group, oldest first -- the wires `XprsGroups`
  /// replays to rebuild the roster at startup: its identities and acts.
  List<String> actsFor(String callsign) {
    final rows = _db?.select(
        'SELECT wire FROM xprs_group_acts WHERE callsign = ? ORDER BY ts ASC',
        [callsign.trim().toUpperCase()]);
    if (rows == null) return const [];
    return [for (final r in rows) (r['wire'] ?? '').toString()];
  }

  /// One packet of [callsign]'s record by its section 5 identifier.
  String? actWire(String callsign, String id) {
    final rows = _db?.select(
        'SELECT wire FROM xprs_group_acts WHERE callsign = ? AND id = ?',
        [callsign.trim().toUpperCase(), id]);
    if (rows == null || rows.isEmpty) return null;
    return (rows.first['wire'] ?? '').toString();
  }

  /// The oldest [limit] packets of [callsign]'s record: its founding is the
  /// first (10.1), without reading the whole record.
  List<String> firstOf(String callsign, {int limit = 8}) {
    final rows = _db?.select(
        'SELECT wire FROM xprs_group_acts WHERE callsign = ? ORDER BY ts ASC LIMIT ?',
        [callsign.trim().toUpperCase(), limit]);
    if (rows == null) return const [];
    return [for (final r in rows) (r['wire'] ?? '').toString()];
  }

  /// Every X5 group this station keeps a record for.
  List<String> followedGroups() {
    final rows = _db?.select(
        "SELECT DISTINCT callsign FROM xprs_group_acts WHERE callsign LIKE 'X5%'");
    if (rows == null) return const [];
    return [for (final r in rows) (r['callsign'] ?? '').toString()];
  }

  /// Forget a group's record, or a collection and its key, on this station.
  bool forget(String callsign) {
    final db = _db;
    if (db == null) return false;
    final c = callsign.trim().toUpperCase();
    db.execute('DELETE FROM xprs_groups WHERE callsign = ?', [c]);
    db.execute('DELETE FROM xprs_group_acts WHERE callsign = ?', [c]);
    db.execute('DELETE FROM xprs_group_witnessed WHERE callsign = ?', [c]);
    return true;
  }
}
