/*
 * xprs_group_read — what keeps a closed group's words private (XPRS.md 10.7,
 * 13.11.3: "a group is an address, not a boundary, only `x:` keeps content
 * private").
 *
 * `x:` seals to the addressee's key (6.2), and a group has no key (10.1). So a
 * private group has a READING KEY, which confers no authority and only ever
 * opens and seals posts:
 *
 *   - the admin's device mints it, and a new one whenever somebody leaves or
 *     is removed, so what is said afterwards is closed to them;
 *   - it reaches each member as a sealed message from the ADMIN, signed with
 *     the admin's own key, sealed `nsec:` and `r:` naming the group:
 *     `t:message f:<admin> d:<member> x:<sealed "nsec:... r:<X5>">`, the
 *     `nsec:` line of 11.10. Two parts when it does not fit one packet,
 *     split at the space before `r:` (7.6), so the key is never cut. A member takes it only when its signer was the
 *     group's admin at its `ts:` (the chain, 10.6); nothing else is believed;
 *   - a member seals a post with `x:` to the reading key's public half, and
 *     every holder opens it with the private half (ECDH is symmetric). The
 *     newest key is tried first, then the older ones a member was given, so
 *     the history from before a rotation stays readable to who could read it.
 *
 * PUBLIC OR PRIVATE (10.7.1, as amended). A group is public by default: anyone reads it,
 * members post, and a member is told so by the group with `nsec:-` (the
 * field's "taken back" form, 6.3.2), which is also what lets a member's
 * device know it may post in the clear instead of waiting for a key. Turning
 * a group private mints a reading key and hands it out; turning it public
 * again sends `nsec:-`. A member's device keeps the newest word it was given.
 *
 * The record of authority stays where it was: grants, acceptances and
 * revocations are public (10.7) and signed by the people who made them. Only the words move behind the reading key. Reactions,
 * withdrawals and moderation acts carry no words and stay as they are.
 *
 * Keys live in the profile's encrypted store: a reading key is a secret.
 */
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart';

import '../../storage/store_db.dart';
import '../log_service.dart';
import '../receive/core_state.dart';
import 'xprs_body.dart';
import 'xprs_group_act.dart';
import 'xprs_groups.dart';
import 'xprs_packet.dart';
import 'xprs_vocab.dart' show xprsNowTs;

/// One reading key of one group.
class XprsReadKey {
  const XprsReadKey(this.scalar, this.pubHex, this.nsec, this.ts);
  final BigInt scalar;
  final String pubHex;
  final String nsec;
  final int ts;
}

class XprsGroupRead {
  XprsGroupRead._();
  static final XprsGroupRead instance = XprsGroupRead._();

  /// How many reading keys of one group are kept and handed to a newcomer:
  /// the history a member can read reaches back this many rotations.
  static const int keep = 8;

  ZxSqlDb? _db;
  final Map<String, List<XprsReadKey>> _cache = {};

  /// The station's own callsign (the admin is not sent its own keys) and the
  /// key of a callsign, as the host knows them. Injected so a test needs no
  /// node.
  String Function() self = () => '';

  /// The person's own key and npub: the admin signs what a group's members
  /// are handed with it (XPRS.md 10.7.1). Set by the host.
  BigInt? Function()? adminScalar;
  String? Function()? adminNpub;
  String? Function(String call) keyOf = (_) => null;

  /// Air a wire exactly as given (signed by the group). Injected for tests.
  Future<void> Function(String wire) air = (_) async {};

  /// Whether a change schedules [tend] by itself (off in tests, which call
  /// [tend] when they mean to).
  bool autoTend = true;

  /// Called when a group's reading key arrives or is minted, so a post that
  /// waited for it (XprsKeyWait) can leave.
  void Function(String group)? onKey;

  bool get ready => _db != null;

  void init(String path) {
    close();
    final db = openStoreDb(path);
    db.execute('''
      CREATE TABLE IF NOT EXISTS xprs_group_readkeys(
        grp  TEXT NOT NULL,
        pub  TEXT NOT NULL,
        nsec TEXT NOT NULL,
        ts   INTEGER NOT NULL,
        PRIMARY KEY(grp, pub)
      )''');
    // Public or private, as the admin set it (its own groups) or as the
    // group last told this member (`nsec:-` public, a key private).
    db.execute('''
      CREATE TABLE IF NOT EXISTS xprs_group_mode(
        grp  TEXT PRIMARY KEY,
        mode TEXT NOT NULL,
        ts   INTEGER NOT NULL
      )''');
    // Which member was handed which key: the admin's side only. `-` is the
    // public word.
    db.execute('''
      CREATE TABLE IF NOT EXISTS xprs_group_readsent(
        grp    TEXT NOT NULL,
        member TEXT NOT NULL,
        pub    TEXT NOT NULL,
        PRIMARY KEY(grp, member, pub)
      )''');
    // A key message from somebody this station does not yet know as the
    // group's admin (a handover it has not heard confirmed): held, never
    // shown as words, and taken when the group's record moves. Kept on disk
    // because the admin sends each member its word once.
    db.execute('''
      CREATE TABLE IF NOT EXISTS xprs_group_readheld(
        grp  TEXT NOT NULL,
        sndr TEXT NOT NULL,
        body TEXT NOT NULL,
        ts   INTEGER NOT NULL,
        PRIMARY KEY(grp, sndr, body)
      )''');
    _db = db;
    _modes.clear();
    _watchHeld();
  }

  /// How many held key messages are kept at most (newest win).
  static const int heldMax = 32;
  StreamSubscription<String>? _heldSub;

  /// Listen to the group record only while something is held.
  void _watchHeld() {
    final db = _db;
    if (db == null) return;
    final any = ((db.select('SELECT COUNT(*) AS n FROM xprs_group_readheld LIMIT 1')
                    .first['n'] as int?) ??
                0) >
        0;
    if (!any) {
      unawaited(_heldSub?.cancel());
      _heldSub = null;
      return;
    }
    _heldSub ??= XprsGroups.instance.changes.listen(_retryHeld);
  }

  void _hold(String g, String from, String body, int ts) {
    final db = _db;
    if (db == null) return;
    db.execute(
        'INSERT OR REPLACE INTO xprs_group_readheld(grp, sndr, body, ts) VALUES(?,?,?,?)',
        [g, from, body, ts]);
    db.execute('DELETE FROM xprs_group_readheld WHERE rowid NOT IN '
        '(SELECT rowid FROM xprs_group_readheld ORDER BY ts DESC LIMIT $heldMax)');
    _watchHeld();
  }

  void _retryHeld(String group) {
    final db = _db;
    if (db == null) return;
    final g = _g(group);
    final rows = db.select(
        'SELECT sndr, body, ts FROM xprs_group_readheld WHERE grp = ? ORDER BY ts',
        [g]);
    if (rows.isEmpty) return;
    for (final r in rows) {
      final from = '${r['sndr']}', body = '${r['body']}';
      final ts = r['ts'] as int;
      if (XprsGroups.instance.roleAt(g, from, ts) != XprsRole.admin) continue;
      db.execute(
          'DELETE FROM xprs_group_readheld WHERE grp = ? AND sndr = ? AND body = ?',
          [g, from, body]);
      takeKeyMessage(from, body, tsMs: ts);
    }
    _watchHeld();
  }

  void close() {
    unawaited(_heldSub?.cancel());
    _heldSub = null;
    try {
      _db?.dispose();
    } catch (_) {}
    _db = null;
    _cache.clear();
  }

  static String _g(String group) =>
      group.trim().replaceFirst('#', '').toUpperCase();

  /// The reading keys of [group] this station holds, newest first.
  List<XprsReadKey> keysOf(String group) {
    final g = _g(group);
    final hit = _cache[g];
    if (hit != null) return hit;
    final db = _db;
    if (db == null) return const [];
    final out = <XprsReadKey>[];
    for (final r in db.select(
        'SELECT pub, nsec, ts FROM xprs_group_readkeys WHERE grp = ? '
        'ORDER BY ts DESC LIMIT $keep',
        [g])) {
      final nsec = '${r['nsec']}';
      final d = _scalarOf(nsec);
      if (d == null) continue;
      out.add(XprsReadKey(d, '${r['pub']}', nsec, (r['ts'] as num).toInt()));
    }
    return _cache[g] = out;
  }

  /// The public half posts to [group] are sealed to, or null when this
  /// station has not been given one yet.
  String? currentPubHex(String group) {
    if (isPublic(group)) return null;
    final k = keysOf(group);
    return k.isEmpty ? null : k.first.pubHex;
  }

  /// 'public', 'private', or null when this station has not been told. An
  /// administered group with no word yet is public (the default), unless it
  /// already has reading keys (made before groups could be public).
  String? modeOf(String group) {
    final g = _g(group);
    final db = _db;
    if (db != null) {
      // Kept: the list of groups asks it for each of them at every refresh.
      final kept = _modes.putIfAbsent(g, () {
        final rows = db.select(
            'SELECT mode FROM xprs_group_mode WHERE grp = ? LIMIT 1', [g]);
        return rows.isEmpty ? '' : '${rows.first['mode']}';
      });
      if (kept.isNotEmpty) return kept;
    }
    if (XprsGroups.instance.administers(g)) {
      return keysOf(g).isEmpty ? 'public' : 'private';
    }
    return null;
  }

  /// What the store says of each group asked about; '' for nothing.
  final Map<String, String> _modes = {};

  bool isPublic(String group) => modeOf(group) == 'public';

  /// What a station not running [group] learns from reading it: a member's
  /// post in the clear says the group is public, a sealed one that it is
  /// private. Its members are TOLD (`nsec:-` or a key); somebody outside is
  /// not, and an invitation to a group they have been reading should not say
  /// "join to read". The newest post decides, so an old one heard late does
  /// not undo a switch.
  void noteSeen(String group, {required bool sealed, int? tsMs}) {
    final g = _g(group);
    final db = _db;
    if (db == null || XprsGroups.instance.administers(g)) return;
    final ts = tsMs ?? DateTime.now().millisecondsSinceEpoch;
    final want = sealed ? 'private' : 'public';
    final rows = db.select(
        'SELECT mode, ts FROM xprs_group_mode WHERE grp = ? LIMIT 1', [g]);
    if (rows.isNotEmpty) {
      if ('${rows.first['mode']}' == want) return;
      final at = rows.first['ts'];
      if (at is int && at >= ts) return;
    }
    db.execute(
        'INSERT OR REPLACE INTO xprs_group_mode(grp, mode, ts) VALUES(?,?,?)',
        [g, want, ts]);
    _modes[g] = want;
    // What the group panels show changed: "public: anyone reads".
    CoreState.instance.changed(CoreState.groups);
  }

  void _setMode(String g, String mode) {
    _db?.execute(
        'INSERT OR REPLACE INTO xprs_group_mode(grp, mode, ts) VALUES(?,?,?)',
        [g, mode, DateTime.now().millisecondsSinceEpoch]);
    _modes[g] = mode;
    CoreState.instance.changed(CoreState.groups);
  }

  /// The admin turns [group] private (a reading key, handed to every member)
  /// or public (`nsec:-` to every member). False when this station does not
  /// administer it.
  bool setPrivate(String group, bool private) {
    final g = _g(group);
    final db = _db;
    if (db == null || !XprsGroups.instance.administers(g)) return false;
    if ((modeOf(g) == 'private') == private) return true;
    _setMode(g, private ? 'private' : 'public');
    if (private) {
      // A fresh key: whoever read it in the open must not hold an old one.
      mint(g);
    } else {
      // Every member is told again, whatever they were told before.
      db.execute(
          "DELETE FROM xprs_group_readsent WHERE grp = ? AND pub = '-'", [g]);
    }
    poke();
    return true;
  }

  /// Take a reading key for [group] from its `nsec`. True when it was new.
  bool learn(String group, String nsec, {int? ts}) {
    final db = _db;
    final g = _g(group);
    final d = _scalarOf(nsec.trim());
    if (db == null || g.isEmpty || d == null) return false;
    final pub = _hex(XprsCrypto.publicKeyXOnly(d));
    if (db.select(
        'SELECT 1 FROM xprs_group_readkeys WHERE grp = ? AND pub = ? LIMIT 1',
        [g, pub]).isNotEmpty) {
      return false;
    }
    db.execute(
        'INSERT INTO xprs_group_readkeys(grp, pub, nsec, ts) VALUES(?,?,?,?)',
        [g, pub, nsec.trim(), ts ?? DateTime.now().millisecondsSinceEpoch]);
    _cache.remove(g);
    LogService.instance.add('XPRS: reading key for $g learned');
    onKey?.call(g);
    return true;
  }

  /// A new reading key for a group this station administers.
  XprsReadKey? mint(String group, {int? ts}) {
    final kp = NostrCrypto.generateKeyPair();
    final at = ts ?? DateTime.now().millisecondsSinceEpoch;
    // Strictly newer than any held, so "newest first" names it.
    final held = keysOf(group);
    final when = held.isNotEmpty && held.first.ts >= at ? held.first.ts + 1 : at;
    if (!learn(group, kp.nsec, ts: when)) return null;
    return keysOf(group).first;
  }

  /// Open the words of a post sealed to [p]'s group, given the sender's
  /// public key. Null when no reading key held opens it.
  String? open(XprsPacket p, Uint8List senderPub) {
    final x = p['x'];
    if (x == null) return null;
    final blob = _b64(x);
    if (blob == null) return null;
    for (final k in keysOf(p['d'] ?? '')) {
      final pt = XprsCrypto.decryptFrom(k.scalar, senderPub, blob);
      if (pt == null) continue;
      try {
        return utf8.decode(pt);
      } catch (_) {
        continue; // padding passed by chance under the wrong key
      }
    }
    return null;
  }

  /// A sealed message from a group's admin whose body is a reading key:
  /// taken, and true so the caller hands it to no wapp. [body] is the opened
  /// text, `nsec:<key> r:<X5>`, and [from] its signer; taken only when [from]
  /// was the group's admin at [tsMs] (XPRS.md 10.7.1, 10.6).
  bool takeKeyMessage(String from, String body, {int? tsMs}) {
    final words = body.trim().split(RegExp(r'\s+'));
    if (words.isEmpty || !words.first.startsWith('nsec:')) return false;
    final line = words.first;
    final r = words.skip(1).firstWhere((w) => w.startsWith('r:'),
        orElse: () => '');
    final g = _g(r.isEmpty ? '' : r.substring(2));
    if (!g.startsWith('X5')) return false;
    final at = tsMs ?? DateTime.now().millisecondsSinceEpoch;
    if (XprsGroups.instance.roleAt(g, from, at) != XprsRole.admin) {
      // Not the admin as far as this station knows yet: a handover it has
      // not heard confirmed (10.6). Held, not shown; taken if the record
      // later says they were.
      _hold(g, from.trim().toUpperCase(), body.trim(), at);
      return true;
    }
    final value = line.substring(5).trim();
    if (value == '-') {
      // The group is public: its words travel in the clear, and a post that
      // waited for a key may leave now.
      _setMode(g, 'public');
      LogService.instance.add('XPRS: $g is public');
      onKey?.call(g);
      return true;
    }
    _setMode(g, 'private');
    learn(g, value);
    return true;
  }

  // ── The admin's side ───────────────────────────────────────────────────

  Timer? _debounce;

  /// Look at the groups this station administers soon: a roster moved.
  void poke() {
    if (!autoTend) return;
    _debounce?.cancel();
    _debounce = Timer(const Duration(seconds: 2), () {
      _debounce = null;
      unawaited(tend());
    });
  }

  /// Every group whose key this station holds: a reading key exists, a
  /// member who left or was removed causes a new one, and every member holds
  /// the keys they should. Idempotent: what was handed over is recorded.
  Future<void> tend() async {
    final db = _db;
    if (db == null) return;
    final me = self().trim().toUpperCase().split('-').first;
    final scalar = adminScalar?.call();
    final npub = adminNpub?.call() ?? '';
    if (scalar == null || me.isEmpty) return;
    for (final own in XprsGroups.instance.administered()) {
      final g = own.call;
      final roster = XprsGroups.instance.rosterOf(g);
      final members = <String>{
        for (final e in roster.roles.entries)
          if (e.key != g &&
              e.key != me &&
              (e.value == XprsRole.member ||
                  e.value == XprsRole.mod ||
                  e.value == XprsRole.admin))
            e.key
      };
      if (modeOf(g) == 'public') {
        // Tell each member once that the group is public: their device then
        // posts in the clear rather than waiting for a key.
        var told = false;
        for (final m in members) {
          final memberKey = keyOf(m);
          if (memberKey == null || memberKey.isEmpty) continue;
          if (db.select(
              "SELECT 1 FROM xprs_group_readsent WHERE grp = ? AND member = ? "
              "AND pub = '-' LIMIT 1",
              [g, m]).isNotEmpty) {
            continue;
          }
          final wires = publicMessage(g, m, memberKey, scalar, me);
          if (wires == null) continue;
          db.execute(
              "INSERT OR IGNORE INTO xprs_group_readsent(grp, member, pub) "
              "VALUES(?,?,'-')",
              [g, m]);
          for (final w in wires) {
            await air(w);
          }
          told = true;
        }
        if (told) {
          for (final id in XprsGroupAct.identities(
              group: g, npub: npub, scalar: scalar, nick: own.nick,
              hold: XprsGroups.instance.holdOf(g))) {
            XprsGroups.instance.offerIdentity(id);
            await air(id.encode());
          }
        }
        continue;
      }
      var keys = keysOf(g);
      if (keys.isEmpty) {
        mint(g);
        keys = keysOf(g);
        if (keys.isEmpty) continue;
      }
      // Somebody who was given the current key is no longer a member: what
      // is said from now on is closed to them (10.3: removal needs no
      // acceptance, and leaving is the member's own act).
      final holders = {
        for (final r in db.select(
            'SELECT member FROM xprs_group_readsent WHERE grp = ? AND pub = ? '
            'LIMIT 1000',
            [g, keys.first.pubHex]))
          '${r['member']}'
      };
      if (holders.difference(members).isNotEmpty) {
        LogService.instance.add('XPRS: $g reading key renewed (a member went)');
        mint(g);
        keys = keysOf(g);
      }
      var handed = false;
      for (final m in members) {
        final sent = {
          for (final r in db.select(
              'SELECT pub FROM xprs_group_readsent WHERE grp = ? AND member = ? '
              'LIMIT 64',
              [g, m]))
            '${r['pub']}'
        };
        final memberKey = keyOf(m);
        if (memberKey == null || memberKey.isEmpty) continue;
        // Oldest first, so the newest lands last and is the one in force.
        for (final k in keys.reversed) {
          if (sent.contains(k.pubHex)) continue;
          final wires = keyMessage(g, m, memberKey, k, scalar, me);
          if (wires == null) continue;
          db.execute(
              'INSERT OR IGNORE INTO xprs_group_readsent(grp, member, pub) '
              'VALUES(?,?,?)',
              [g, m, k.pubHex]);
          for (final w in wires) {
            await air(w);
          }
          handed = true;
        }
      }
      // A member who was handed a key may never have heard the group say
      // its name: its `t:identity` went out once, when it was made (10.1).
      // Said again now, so the newcomer's screen reads "Friends", not a
      // callsign.
      if (handed) {
        for (final id in XprsGroupAct.identities(
            group: g, npub: npub, scalar: scalar, nick: own.nick,
            hold: XprsGroups.instance.holdOf(g))) {
          XprsGroups.instance.offerIdentity(id);
          await air(id.encode());
        }
      }
    }
  }

  /// `t:message f:<admin> d:<member> x:<sealed "nsec:... r:<group>">`,
  /// signed and sealed with the admin's own key (10.7.1). Two parts (7.6)
  /// when it does not fit one packet, split at the space; the receiver joins
  /// them.
  static List<String>? keyMessage(String group, String member, String memberKeyHex,
      XprsReadKey key, BigInt adminScalar, String admin) {
    final head = XprsPacket.of(
        {'t': 'message', 'f': admin, 'd': member, 'ts': xprsNowTs()});
    final built = xprsBuildDirect(
      head: head,
      text: 'nsec:${key.nsec} r:$group',
      private: true,
      recipientKeyHex: memberKeyHex,
      signingKey: adminScalar,
    );
    if (!built.ok || built.packets.isEmpty || built.packets.length > 2) {
      return null;
    }
    return [for (final p in built.packets) p.encode()];
  }

  /// `nsec:-`, sealed from the admin: "this group has no reading key, its
  /// words are public".
  static List<String>? publicMessage(String group, String member,
      String memberKeyHex, BigInt adminScalar, String admin) {
    final head = XprsPacket.of(
        {'t': 'message', 'f': admin, 'd': member, 'ts': xprsNowTs()});
    final built = xprsBuildDirect(
      head: head,
      text: 'nsec:- r:$group',
      private: true,
      recipientKeyHex: memberKeyHex,
      signingKey: adminScalar,
    );
    if (!built.ok || built.packets.isEmpty || built.packets.length > 2) {
      return null;
    }
    return [for (final p in built.packets) p.encode()];
  }

  static BigInt? _scalarOf(String nsec) {
    try {
      var d = BigInt.zero;
      for (final b in HEX.decode(NostrCrypto.decodeNsec(nsec))) {
        d = (d << 8) | BigInt.from(b);
      }
      return d == BigInt.zero ? null : d;
    } catch (_) {
      return null;
    }
  }

  static String _hex(Uint8List b) => HEX.encode(b);

  static Uint8List? _b64(String v) {
    try {
      return base64Url.decode(v.padRight((v.length + 3) & ~3, '='));
    } catch (_) {
      return null;
    }
  }
}
