/*
 * The groups this station administers -- their keys (docs/XPRS.md section 26).
 *
 * "A closed group holds a keypair, so it gets a callsign like anything else.
 * The admin is whoever holds the matching private key. THAT KEY BELONGS TO THE
 * GROUP, NOT TO THE PERSON, which is the property everything else in this
 * section rests on: an admin hands the group on by handing over the group's
 * key, and never has to share the private key of their own callsign to do it."
 *
 * So this is a second key store, deliberately separate from the profile's own
 * nsec. `xprsProfileScalar()` is documented as the one implementation of "which
 * key signs XPRS", and it stays that -- for the STATION. A group signs as
 * itself, and [scalarFor] is that key.
 *
 * It lives in a profile store, encrypted in an encrypted profile, because a
 * group's private key is exactly as sensitive as the profile's own: section
 * 26.6 says a leaked one is permanent, cannot be rotated (the callsign derives
 * from it), and its holder is indistinguishable from the admin.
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

  /// Mint a group: a keypair, and the `X5` callsign that key produces.
  ///
  /// There is no registry and no creation ceremony (26.1) -- a group "exists
  /// once somebody generates a key and says so", and saying so is the
  /// `t:identity` the caller airs next.
  ///
  /// [callsign] picks one of the keys [candidates] offered, so the person
  /// creates the group whose callsign they chose; one not in the pool (or
  /// none) mints a fresh key as before. Either way the pool is spent.
  ///
  /// [prefix] `X6` mints a collection's key instead (plan-collections §2b.1):
  /// the same store, because that key is exactly as sensitive and belongs to
  /// the collection as a group's belongs to the group.
  ///
  /// [pair]: a key minted already (off the isolate that draws: a curve
  /// operation there pauses the screen).
  XprsOwnGroup? create(
      {String nick = '', String? callsign, String prefix = 'X5', NostrKeyPair? pair}) {
    final db = _db;
    if (db == null) return null;
    final want = callsign?.trim().replaceFirst('#', '').toUpperCase();
    final kp = pair ?? (want == null ? null : _candidates[want]) ??
        NostrCrypto.generateKeyPair();
    _candidates.clear();
    final call = '$prefix${NostrCrypto.deriveCallsign(kp.publicKeyHex)}';
    final now = DateTime.now().millisecondsSinceEpoch;
    // A collision means somebody already holds a group whose key produced
    // these characters. Section 26.1: the group is its full public key, and
    // two groups wearing the same characters are two groups -- but this
    // station cannot hold both under one id, so try again for a new key.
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

  /// Keys minted for a group not created yet, by their callsign: what
  /// [candidates] offered. Memory only and bounded, never written to the
  /// store, so a callsign nobody picked leaves nothing behind (26.6: a group
  /// key is exactly as sensitive as a profile's).
  final Map<String, NostrKeyPair> _candidates = {};

  /// [count] callsigns a new group could have, each from a key minted now and
  /// held until [create] picks one or the next call replaces the pool. The
  /// callsign derives from the key (26.1), so choosing a callsign means
  /// choosing among keys; none collides with a group already held here.
  ///
  /// With [more], the pool is kept and [count] new ones are added (only those
  /// are returned): a person turning through callsigns gets fresh ones for as
  /// long as they like, and can still go back to and create any shown before.
  /// No limit: the pool lives in memory only, a few hundred bytes a key, and
  /// a new dialog (a call without [more]) starts it afresh.
  List<String> candidates(int count, {bool more = false}) {
    if (!more) _candidates.clear();
    final db = _db;
    if (db == null) return const [];
    final n = count.clamp(1, 64);
    final fresh = <String>[];
    for (var tries = 0; fresh.length < n && tries < n * 4; tries++) {
      final kp = NostrCrypto.generateKeyPair();
      final call = 'X5${NostrCrypto.deriveCallsign(kp.publicKeyHex)}';
      if (_candidates.containsKey(call)) continue;
      if (db.select('SELECT 1 FROM xprs_groups WHERE callsign = ? LIMIT 1', [call])
          .isNotEmpty) {
        continue;
      }
      _candidates[call] = kp;
      fresh.add(call);
    }
    return fresh;
  }

  /// Put one key minted elsewhere into the pool [candidates] fills, so
  /// [create] can pick it by its callsign. The host's callsign search mints
  /// its keys on a worker isolate (the app's docs/performance.md 8.1) and
  /// offers only the one the person chose, instead of asking [candidates]
  /// for thousands of keys on the caller's isolate. Memory only, like the
  /// rest of the pool; a new dialog (a call to [candidates] without `more`)
  /// clears it. Returns the key's `X5` callsign, or null when no store is
  /// open or a group already held here wears that callsign.
  String? offer(NostrKeyPair kp) {
    final db = _db;
    if (db == null) return null;
    final call = 'X5${NostrCrypto.deriveCallsign(kp.publicKeyHex)}';
    if (db.select('SELECT 1 FROM xprs_groups WHERE callsign = ? LIMIT 1', [call])
        .isNotEmpty) {
      return null;
    }
    _candidates[call] = kp;
    return call;
  }

  /// The private scalar this group signs with, or null when we do not hold it
  /// -- i.e. we are a member or a bystander rather than the admin.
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

  /// The npub for a group we hold, so its `t:identity` can carry `k:`.
  String? npubFor(String callsign) {
    final rows = _db?.select(
        'SELECT npub FROM xprs_groups WHERE callsign = ?',
        [callsign.trim().toUpperCase()]);
    if (rows == null || rows.isEmpty) return null;
    return (rows.first['npub'] ?? '').toString();
  }

  /// The name we gave a group we hold, so a later announcement keeps it.
  /// One indexed row; empty when we hold no such group.
  String nickFor(String callsign) {
    final rows = _db?.select(
        'SELECT nick FROM xprs_groups WHERE callsign = ?',
        [callsign.trim().toUpperCase()]);
    if (rows == null || rows.isEmpty) return '';
    return (rows.first['nick'] ?? '').toString();
  }

  /// A new name for a group this station administers ([XprsGroupOps.rename]
  /// announces it). False when we hold no key for [callsign].
  bool setNick(String callsign, String nick) {
    final db = _db;
    final c = callsign.trim().toUpperCase();
    if (db == null || !holdsKey(c)) return false;
    db.execute('UPDATE xprs_groups SET nick = ? WHERE callsign = ?', [nick, c]);
    return true;
  }

  /// Whether this station holds the group's PRIVATE key, i.e. administers
  /// it. One indexed row. [npubFor] is no answer to this: a member keeps the
  /// group's public key too ([rememberGroupKey]), with an empty nsec.
  bool holdsKey(String callsign) {
    final rows = _db?.select(
        "SELECT 1 FROM xprs_groups WHERE callsign = ? AND nsec != ''",
        [callsign.trim().toUpperCase()]);
    return rows != null && rows.isNotEmpty;
  }

  /// Every group this station administers.
  List<XprsOwnGroup> mine() {
    final rows = _db?.select(
        "SELECT callsign, npub, nick, created FROM xprs_groups "
        "WHERE nsec != '' AND callsign LIKE 'X5%' ORDER BY created DESC");
    if (rows == null) return const [];
    return [
      for (final r in rows)
        XprsOwnGroup(
          (r['callsign'] ?? '').toString(),
          (r['npub'] ?? '').toString(),
          (r['nick'] ?? '').toString(),
          (r['created'] as int?) ?? 0,
        )
    ];
  }

  /// Remember a group's PUBLIC key for a group we are a member of (no private
  /// key). Insert-or-ignore, so it never clobbers an admin row's `nsec`, and
  /// the callsign derives from the key (26.1) so the npub is stable per row.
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

  /// The stored acts for one group, oldest first -- the wires `XprsGroups`
  /// replays to rebuild the roster at startup.
  List<String> actsFor(String callsign) {
    final rows = _db?.select(
        'SELECT wire FROM xprs_group_acts WHERE callsign = ? ORDER BY ts ASC',
        [callsign.trim().toUpperCase()]);
    if (rows == null) return const [];
    return [for (final r in rows) (r['wire'] ?? '').toString()];
  }

  /// Every X5 group this station keeps state for -- administered OR a member of.
  List<String> followedGroups() {
    final rows = _db?.select(
        "SELECT callsign FROM xprs_groups WHERE callsign LIKE 'X5%' "
        "UNION SELECT DISTINCT callsign FROM xprs_group_acts WHERE callsign LIKE 'X5%'");
    if (rows == null) return const [];
    return [for (final r in rows) (r['callsign'] ?? '').toString()];
  }

  /// Hand the group on: section 26.6's succession is handing over the key, and
  /// dropping our copy is the half of that we can actually do. The previous
  /// holder keeping a copy is named there as a cost with no protocol answer.
  bool forget(String callsign) {
    final db = _db;
    if (db == null) return false;
    final c = callsign.trim().toUpperCase();
    db.execute('DELETE FROM xprs_groups WHERE callsign = ?', [c]);
    db.execute('DELETE FROM xprs_group_acts WHERE callsign = ?', [c]);
    return true;
  }
}
