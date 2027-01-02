/*
 * Closed groups: who belongs, who may act (docs/XPRS.md section 26).
 *
 * A group has no key (XPRS.md 10.1). A person founds it by signing its first
 * `t:identity` with their own key, and the `X5` is derived from that founding
 * (xprs_group_chain.dart). Its admin is whoever the chain of handovers has
 * reached (10.6), and an act counts as the admin's only when it is signed by
 * that admin's key and one of the group's chosen archivers recorded it
 * (10.6.1). Everything else is one type:
 *
 *   t:moderate f:<signer> d:<group> ts:<when> grant:<calls> [role:mod|sub]
 *                                             [until:<when>] [since:<when>]
 *                                             [revoke:<calls>] [r:<id> hide:message]
 *
 * `f:` is always the signer and `d:` is always the group the act concerns, so
 * an admin's act and a moderator's act have the same shape and differ only in
 * who signed (10.3).
 *
 * WHY THE ROSTER IS MATERIALISED, not replayed per message. The question this
 * answers -- "may this callsign post in this group?" -- is asked once per
 * inbound packet, and a replay is O(every act ever). That is exactly the shape
 * docs/performance.md section 8.7 calls "a cheap call in a hot loop IS the
 * drain". So the replay runs when an ACT arrives (rare) and the answer is a map
 * lookup (hot). The only other trigger is an `until:` falling due, which is
 * known in advance and checked without work.
 */
import 'dart:async';
import 'dart:typed_data';

import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart' show NostrCrypto;

import '../people/xprs_people.dart';
import 'xprs_archive.dart';
import 'xprs_group_act.dart' show xprsGroupNickShown;
import 'xprs_group_chain.dart';
import 'xprs_id.dart';
import '../receive/core_state.dart';
import 'xprs_packet.dart';
import 'xprs_sig.dart';
import 'xprs_vocab.dart';

/// What a callsign is in a group, at a moment.
enum XprsRole {
  /// Not granted, or revoked. Section 26.7: this decides DISPLAY, nothing else.
  none,

  /// Offered a place and has not answered (26.3.1). A grant naming a person
  /// confers nothing until they sign an acceptance, so this is NOT membership
  /// -- but it is not absence either, and reporting it as absence would hide
  /// the admin's act. The distinction is the person's own doing.
  invited,

  /// Granted, no role word.
  member,

  /// `role:mod` -- may revoke and hide, may NOT appoint (26.3).
  mod,

  /// `role:sub` -- a group listed as part of this one (26.2). Listing confers
  /// no authority and membership does not travel down.
  sub,

  /// The admin the group's chain has reached (XPRS.md 10.6).
  admin,
}

/// A group identity packet after the founding, signed by an admin (10.1):
/// what it says of the group's name and chosen archivers.
class _Ident {
  _Ident(this.id, this.keyHex, this.ts, this.nick, this.hold, this.pictured);
  final String id;
  final String keyHex;
  final int ts;
  final String? nick;
  final List<String>? hold;

  /// It says what the group's picture is (`file:`, `-` for none).
  final bool pictured;
  final Set<String> carriers = {};
}

/// One `t:moderate` act, kept so the replay can be redone when a later act
/// voids part of the record.
class _Act {
  _Act(this.id, this.signer, this.ts, this.grant, this.revoke, this.role,
      this.until, this.since, this.hideRef, this.hide, this.accept, this.leave,
      {this.edit = '', this.remove = '', this.text = '', this.state = '',
      this.signerKey = ''});

  /// The key the act verified under, hex: what the chain of admins compares
  /// (10.6). A callsign is a label; the admin is a key.
  final String signerKey;

  /// The stations it reached this one from (XPRS.md 10.6.1: an act counts
  /// as the admin's once one of the group's chosen archivers served it).
  final Set<String> carriers = {};

  /// `state:closed` / `state:open` -- whether the group takes new posts
  /// (XPRS.md 10.4.2). Empty for any other act.
  final String state;

  /// Section 5 identifier -- breaks a tie when two acts share a `ts:` (26.4).
  final String id;
  final String signer;
  final int ts;
  final List<String> grant;
  final List<String> revoke;

  /// `mod`, `sub`, or empty for an ordinary member.
  final String role;
  final int? until;
  final int? since;
  final String hideRef;

  /// The `hide:` word itself. `r:` alone is NOT a hide: 26.3 writes the act as
  /// `r:<id> hide:message`, and 26.3.1 reuses `r:` for something else entirely
  /// -- naming the grant an acceptance consents to. Keying the hide set off
  /// `r:` therefore hid a message every time somebody joined a group.
  final String hide;

  /// `accept:member` / `accept:mod` -- the member consenting, signed by them
  /// (26.3.1). `hideRef` carries the `r:` naming the grant accepted.
  final String accept;

  /// `leave:group` -- the member going, signed by them.
  final String leave;

  /// `edit:<id>` -- a moderator's replacement of somebody's publication, the
  /// §5 identifier of the ORIGINAL (XPRS.md 10.4.1, 7.8.1). The replacement
  /// text is [text].
  final String edit;

  /// `remove:message` with `r:` (kept in [hideRef]) naming the target -- a
  /// moderator's removal, which destroys the text (10.4.1, 7.8.2).
  final String remove;

  /// The replacement words of an [edit], from `m:`.
  final String text;
}

/// A moderator's or the admin's edit or removal of somebody else's publication
/// (XPRS.md 10.4.1), as the replay found it: signed, in force at its own `ts:`,
/// not voided. Whether it BINDS the publication's author is a question about
/// the author's role at that moment, which only the holder of the original can
/// ask ([XprsGroups.roleAt]).
class XprsModeration {
  const XprsModeration(this.id, this.kind, this.target, this.signer,
      this.signerRole, this.tsMs, this.text);

  /// Section 5 identifier of the act itself.
  final String id;

  /// `edit` or `remove`.
  final String kind;

  /// The §5 identifier of the publication it acts on: the original, always.
  final String target;
  final String signer;

  /// What the signer was at that moment: [XprsRole.mod] or [XprsRole.admin].
  final XprsRole signerRole;
  final int tsMs;

  /// The replacement words, for an `edit`.
  final String text;
}

/// The answer for one group at one moment.
class XprsRoster {
  XprsRoster(this.roles, this.hidden, this.verified,
      [this.offers = const {},
      this.moderation = const [],
      this.away = const {},
      this.offerRoles = const {},
      this.closedSince = 0,
      this.offerTs = const {}]);

  /// callsign → the `ts:` (epoch ms) of the pending offer in [offers]. An
  /// acceptance dated before its grant answers nothing (26.4), so it is
  /// never stamped earlier than this, whatever this device's clock says.
  final Map<String, int> offerTs;

  /// The `ts:` (epoch ms) of the act that closed the group to new posts, or
  /// 0 while it is open (XPRS.md 10.4.2): only its admin and its moderators
  /// post in a closed group.
  final int closedSince;
  bool get closed => closedSince > 0;

  /// callsign → the role the pending offer in [offers] carries
  /// ([XprsRole.mod] or [XprsRole.member]), so the invitee answers with the
  /// right word (26.3.1).
  final Map<String, XprsRole> offerRoles;

  /// Who an open room has sent away (XPRS.md 10.10): callsign -> the end of a
  /// suspension in epoch ms, or 0 for "until the admin lifts it". A closed
  /// group reads [roles] instead; an open room has no roster, so a revocation
  /// is the only thing that says somebody may not post.
  final Map<String, int> away;

  /// The edits and removals of other people's publications that are in force,
  /// oldest first (XPRS.md 10.4.1).
  final List<XprsModeration> moderation;

  final Map<String, XprsRole> roles;

  /// callsign → section 5 identifier of the grant that is waiting on them.
  ///
  /// 26.3.1 binds an acceptance to a SPECIFIC offer with `r:`, so a person
  /// cannot sign an acceptance at all without knowing which grant they are
  /// accepting. Without this the rule is unusable from outside this class:
  /// the invitee can see they are `invited` and has no way to say yes.
  final Map<String, String> offers;

  /// Section 5 identifiers a moderator asked clients not to display.
  final Set<String> hidden;

  /// False when the group's founding or its chosen archivers are not known
  /// (XPRS.md 10.6.2, 10.7): a client that cannot verify FAILS OPEN -- it
  /// shows everything and says so, because a closed group whose record has
  /// not arrived must look broken rather than empty.
  final bool verified;

  /// The admin's callsign now, empty when not known (10.6).
  String admin = '';

  /// The handover still waiting on its acceptance (10.6): the grant's
  /// identifier and who it names; null when none.
  ({String id, String to, int ts})? handover;
}

class XprsGroups {
  XprsGroups._();
  static final XprsGroups instance = XprsGroups._();

  /// Section 26.4: "A `ts:` more than a few minutes in the future is
  /// discarded, or a rogue moderator would win every disagreement for ever by
  /// dating a packet to 2030."
  static const int _futureSlackMs = 5 * 60 * 1000;

  /// Section 26.4: "An `until:` more than a year past its own `ts:` is
  /// discarded for the same reason."
  static const int _maxUntilMs = 366 * 24 * 60 * 60 * 1000;

  /// Section 26.2: "Five levels, counting the root."
  static const int maxDepth = 5;

  /// Bounds. A roster is cheap; ten thousand of them are not.
  static const int _maxGroups = 64;
  static const int _maxActs = 512;

  final Map<String, List<_Act>> _acts = {};
  final Map<String, XprsRoster> _cache = {};

  /// When the cache for a group stops being true because an `until:` falls
  /// due. 0 = nothing pending, so the common case costs one map read.
  final Map<String, int> _nextChange = {};

  /// Each group's founding (10.1) and the later identity packets of its
  /// admins, which say its name and its chosen archivers.
  final Map<String, XprsFounding> _founding = {};
  final Map<String, List<_Ident>> _idents = {};

  /// Acts and identities known to have been recorded by one of the group's
  /// chosen archivers (10.6.1), by group: kept across restarts by the store
  /// ([onWitnessed]), learned here from who carried them.
  final Map<String, Set<String>> _witnessed = {};

  /// Whether a callsign is one of this install's own names (the person, the
  /// device's station). Our own acts count for us; our station named in a
  /// group's `hold:` makes us one of its witnesses.
  bool Function(String call)? isOurs;

  /// Whether a key (hex) is one of this install's own.
  bool Function(String keyHex)? isOurKey;

  /// The callsign a key goes by, when this station knows it: the founder's,
  /// before the founder has signed an act here.
  String? Function(String keyHex)? callForKey;

  /// Whether a packet that came from [carrier] (an internet source address)
  /// came from station [call]: its known delivery address. Set by the
  /// Reticulum service; a callsign carrier needs no help.
  bool Function(String carrier, String call)? carrierIs;

  /// An act or identity was found recorded by a chosen archiver: keep that.
  void Function(String group, String id)? onWitnessed;

  /// A group identity packet was taken (a founding, or an admin's): keep it.
  void Function(String group, String id, String wire, int ts)? onIdentityKept;

  /// Every group this station has heard a founding or an act for. Discovery,
  /// in the sense section 10 allows one: there is no directory and no
  /// registry, so what a station knows is exactly what has reached it.
  Iterable<String> get known => {..._acts.keys, ..._founding.keys};

  /// The founding of [group], when held.
  XprsFounding? foundingOf(String group) =>
      _founding[group.trim().toUpperCase()];

  /// The group whose admin stated [type]:[value] as the group's own (6.3.3,
  /// 10.1), for example the X5 of a Telegram group. When several groups
  /// state it, the one founded first is the group, as the oldest order wins
  /// between witnesses (10.6.2): everybody who holds the same foundings
  /// names the same group. Null when no group with a held founding does.
  String? statingGroup(String type, String value) {
    String? best;
    var bestTs = 0;
    for (final h in XprsPeople.instance
        .holders(type, value, min: XprsIdEvidence.signed)) {
      if (!h.startsWith('X5')) continue;
      final f = _founding[h];
      if (f == null) continue;
      if (best == null ||
          f.tsMs < bestTs ||
          (f.tsMs == bestTs && h.compareTo(best) < 0)) {
        best = h;
        bestTs = f.tsMs;
      }
    }
    return best;
  }

  /// Fires with a group's callsign whenever its record moved, so a screen can
  /// redraw on the packet rather than on a timer. A roster changes when an act
  /// arrives and at no other time -- polling it would be work per tick to
  /// discover that nothing happened (docs/performance.md 8.7).
  Stream<String> get changes => _changes.stream;
  final StreamController<String> _changes = StreamController<String>.broadcast();

  /// Its admin stated what group [group] is on another network (6.3.3), as
  /// [statingGroup] reads it: a change of its record like any other.
  void noteStated(String group) {
    if (_changes.hasListener) _changes.add(group.trim().toUpperCase());
  }

  int accepted = 0;
  int rejected = 0;
  int unverified = 0;

  /// The callsign→key map, injected the way `XprsArchive.keyResolver` is, so
  /// this file needs no node. Section 26 rests entirely on signatures: an act
  /// nobody can verify must not move a roster, or a stranger could grant
  /// themselves whatever they liked by writing the group's callsign in `f:`.
  Uint8List? Function(String baseCallsign)? keyResolver;

  /// Called for every verified `t:moderate` act, so the persistence layer can
  /// keep it (and the group's key). Injected the way [keyResolver] is, so this
  /// class stays a pure replay engine that knows nothing about storage.
  void Function(String group, String id, String wire, int ts)? onActVerified;

  /// Feed one `t:moderate`. Returns false when the packet is not one, or when
  /// its signature does not stand up. [carrier]: the station it came from,
  /// which makes it witnessed when that is one of the group's chosen
  /// archivers (10.6.1).
  bool offer(XprsPacket p, {int? nowMs, String carrier = ''}) {
    if (p.type != 'moderate') return false;
    final group = (p['d'] ?? '').trim().toUpperCase();
    final signer = (p['f'] ?? '').trim().toUpperCase();
    final ts = xprsParseTs(p['ts']);
    if (group.isEmpty || signer.isEmpty || ts == null) {
      rejected++;
      return false;
    }
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    if (ts > now + _futureSlackMs) {
      rejected++; // dated into the future to win every disagreement
      return false;
    }
    // VERIFY, or it is not an act. `unverified` (we hold no key yet) is kept
    // apart from `forged` on purpose: the first is an ordinary bootstrap state
    // that resolves when the group's `t:identity` arrives, the second is a lie.
    // Neither may change a roster, but only one of them is anybody's fault.
    final signerPub = _signerKey(signer, group, p);
    final state = xprsVerify(p, signerPub);
    if (state != XprsSigState.verified) {
      if (state == XprsSigState.forged) {
        rejected++;
      } else {
        unverified++;
        _park(signer, p);
      }
      return false;
    }

    var until = xprsParseTs(p['until']);
    if (until != null && until - ts > _maxUntilMs) until = null;

    final act = _Act(
      xprsIdentifier(p),
      signer,
      ts,
      _calls(p['grant']),
      _calls(p['revoke']),
      (p['role'] ?? '').trim().toLowerCase(),
      until,
      xprsParseTs(p['since']),
      (p['r'] ?? '').trim(),
      (p['hide'] ?? '').trim().toLowerCase(),
      (p['accept'] ?? '').trim().toLowerCase(),
      (p['leave'] ?? '').trim().toLowerCase(),
      edit: (p['edit'] ?? '').trim().toLowerCase(),
      remove: (p['remove'] ?? '').trim().toLowerCase(),
      text: p['m'] ?? '',
      state: _state(p['state']),
      signerKey: signerPub == null ? '' : HEX.encode(signerPub),
    );
    final via = _base(carrier);
    if (via.isNotEmpty) act.carriers.add(via);

    final list = _acts.putIfAbsent(group, () {
      if (_acts.length >= _maxGroups) {
        // Drop the group whose record is oldest. Deliberately crude: a station
        // holding sixty-four rosters is already far past what a phone is for.
        final oldest = _acts.entries.reduce((a, b) =>
            (a.value.isEmpty ? 0 : a.value.last.ts) <=
                    (b.value.isEmpty ? 0 : b.value.last.ts)
                ? a
                : b);
        _forget(oldest.key);
      }
      return <_Act>[];
    });
    for (final a in list) {
      if (a.id != act.id) continue;
      // Heard it already; but heard now from a chosen archiver, it counts.
      if (via.isNotEmpty && a.carriers.add(via)) _witnessChanged(group, a.id);
      return true;
    }
    list.add(act);
    if (list.length > _maxActs) {
      // Section 26.5: "losing a grant is safe and losing a revocation is not",
      // so shed a grant before a revocation when the record has to be cut.
      // Only a plain grant: shedding a `leave:` would readmit somebody, and
      // a `state:` or an acceptance is not a grant either (10.5).
      final i = list.indexWhere((a) =>
          a.grant.isNotEmpty &&
          a.revoke.isEmpty &&
          a.accept.isEmpty &&
          a.leave.isEmpty &&
          a.state.isEmpty);
      list.removeAt(i >= 0 ? i : 0);
    }
    accepted++;
    // Durable: hand the verified act to the store so a restart replays a full
    // roster from the group's own record, not the general archive (which never
    // kept a cellular member's key binding).
    onActVerified?.call(group, act.id, p.encode(), ts);
    _cache.remove(group);
    _nickMemo.remove(group);
    _rev++;
    _nextChange.remove(group);
    _noteWitnessed(group, act.id, act.carriers, signer);
    if (_changes.hasListener) _changes.add(group);
    // And onto the wapp bus. This stream's own doc says polling it "would be
    // work per tick to discover that nothing happened" — and the chat wapp
    // polled hal_xprs_groups every 30 seconds anyway, because nothing carried
    // the change to a wapp. Group membership is a core feature every wapp can
    // use, so it gets a core topic.
    CoreState.instance.changed(CoreState.groups);
    // 10.4.1: a removal that passed the role check at its moment destroys the
    // text for the people who honour it, the archive included (7.8.2).
    if (act.remove == 'message' && act.hideRef.isNotEmpty) {
      for (final m in rosterOf(group).moderation) {
        if (m.id == act.id && m.kind == 'remove') {
          XprsArchive.instance.purgeModerated(group, m.target);
        }
      }
    }
    return true;
  }

  /// Acts that arrived before their signer's key, waiting for [keyLearned].
  /// A member's acceptance (26.3.1) is signed by the MEMBER, and an admin
  /// that has not yet heard that station's `t:identity` could not check it:
  /// the act was counted unverified and dropped, so the admin never saw the
  /// member join until a restart replayed the archive. Bounded, oldest out;
  /// losing one costs only that wait again.
  final Map<String, List<XprsPacket>> _parked = {};

  /// Asked to fetch the key of a station whose act was parked. Injected the
  /// way [keyResolver] is; the caller throttles (section 18.1's `q:identity`).
  void Function(String signer)? onUnknownSigner;
  static const int _maxParked = 64;
  int _parkedCount = 0;

  void _park(String signer, XprsPacket p) {
    final list = _parked.putIfAbsent(signer, () => <XprsPacket>[]);
    final id = xprsIdentifier(p);
    if (list.any((q) => xprsIdentifier(q) == id)) return;
    list.add(p);
    _parkedCount++;
    onUnknownSigner?.call(signer);
    while (_parkedCount > _maxParked && _parked.isNotEmpty) {
      final first = _parked.entries.first;
      first.value.removeAt(0);
      _parkedCount--;
      if (first.value.isEmpty) _parked.remove(first.key);
    }
  }

  /// A key for [call] was learned just now: offer again the acts it signed
  /// that could not be checked when they arrived.
  void keyLearned(String call) {
    _nickMemo.clear(); // who founded a group may have a callsign now
    final list = _parked.remove(call.trim().toUpperCase());
    if (list == null) return;
    _parkedCount -= list.length;
    for (final p in list) {
      unverified--;
      offer(p);
    }
  }

  static String _base(String c) => NostrCrypto.bareCallsign(c.trim().toUpperCase());

  /// The key [signer] signed [p] for [group] with: what this station knows
  /// it by, else an admin's key the group's chain names that [p] verifies
  /// under (the founding carries the founder's in `k:`, 10.1), so a member
  /// or a witness that never met the admin still checks the admin's acts.
  Uint8List? _signerKey(String signer, String group, XprsPacket p) {
    final known = keyResolver?.call(signer);
    if (known != null) return known;
    if (!_founding.containsKey(group)) return null;
    final links = chainOf(group)?.links ?? const <ChainLink>[];
    for (final l in links.reversed) {
      if (l.keyHex.isEmpty) continue;
      final key = Uint8List.fromList(HEX.decode(l.keyHex));
      if (xprsVerify(p, key) == XprsSigState.verified) return key;
    }
    return null;
  }

  /// A group's identity packet (XPRS.md 10.1): its founding, signed by the
  /// founder's own `k:` and deriving the callsign, or a later one signed by
  /// whoever was admin at its moment. A group has no key, so nothing here
  /// binds the `X5` to `k:`. False when it is neither, or does not verify.
  bool offerIdentity(XprsPacket p, {String carrier = ''}) {
    if (p.type != 'identity') return false;
    final g = (p['f'] ?? '').trim().toUpperCase();
    if (!g.startsWith('X5')) return false;
    final k = (p['k'] ?? '').trim();
    final ts = xprsParseTs(p['ts']);
    if (!k.startsWith('npub1') || ts == null) return false;
    String hex;
    try {
      hex = NostrCrypto.decodeNpub(k);
      if (hex.length != 64) return false;
      if (xprsVerify(p, Uint8List.fromList(HEX.decode(hex))) !=
          XprsSigState.verified) {
        rejected++;
        return false;
      }
    } catch (_) {
      return false;
    }
    final id = xprsIdentifier(p);
    final via = _base(carrier);
    final f = XprsFounding.of(p, id);
    if (f != null) {
      final had = _founding[g];
      // Two foundings wearing one callsign are two groups; this station
      // keeps the older, the same one everywhere.
      if (had != null && (had.id == id || had.tsMs < f.tsMs)) return true;
      _founding[g] = f;
      // The founder's acts that came first could not be checked: the
      // founding names the key (10.1).
      if (had == null) {
        final founder = _founderCall(g, hex);
        if (founder.isNotEmpty) scheduleMicrotask(() => keyLearned(founder));
      }
    } else {
      final list = _idents.putIfAbsent(g, () => <_Ident>[]);
      for (final i in list) {
        if (i.id != id) continue;
        if (via.isNotEmpty && i.carriers.add(via)) _witnessChanged(g, id);
        return true;
      }
      final i = _Ident(id, hex, ts, p['nick'], xprsNamesArchives(p) ? xprsHoldOf(p) : null, p.has('file'));
      if (via.isNotEmpty) i.carriers.add(via);
      list.add(i);
      if (list.length > 16) list.removeAt(0);
      if (via.isNotEmpty && _carriedBy(via, holdOf(g))) _markWitnessed(g, id);
    }
    onIdentityKept?.call(g, id, p.encode(), ts);
    _cache.remove(g);
    _nickMemo.remove(g);
    _rev++;
    if (_changes.hasListener) _changes.add(g);
    CoreState.instance.changed(CoreState.groups);
    return true;
  }

  /// The group's chosen archivers now (10.1, 10.6.1): the founding's
  /// `hold:`, or the newest an admin of its moment changed it to with the
  /// witnesses then in force recording it.
  List<String> holdOf(String group) {
    final g = group.trim().toUpperCase();
    final f = _founding[g];
    if (f == null) return const [];
    final idents = _idents[g];
    if (idents == null || idents.isEmpty) return f.hold;
    final chain = _chainOf(g, f.hold);
    var hold = f.hold;
    for (final i in [...idents]..sort((a, b) => a.ts - b.ts)) {
      if (i.hold == null) continue;
      if (i.keyHex != chain.adminAt(i.ts).keyHex) continue;
      if (!_witnessedUnder(g, i.id, i.carriers, hold, ours: isOurKey?.call(i.keyHex) ?? false)) {
        continue;
      }
      hold = i.hold!;
    }
    return hold;
  }

  /// The group's name now: the newest `nick:` its admins gave it. Kept
  /// until something about this group changes: a wapp's group list asks it for
  /// every group at every refresh, and resolving the chain each time is work
  /// redone forever (performance.md 3.2). It used to be forgotten with every
  /// roster built, so one list after a start worked out each name again.
  String nickOf(String group) {
    final g = group.trim().toUpperCase();
    final hit = _nickMemo[g];
    if (hit != null) return hit;
    final nick = _nickNow(g);
    if (_nickMemo.length >= 4096) _nickMemo.clear();
    _nickMemo[g] = nick;
    return nick;
  }

  /// When [group]'s identity last said anything (ms), 0 when never.
  int identityAt(String group) {
    final g = group.trim().toUpperCase();
    var at = _founding[g]?.tsMs ?? 0;
    for (final i in _idents[g] ?? const <_Ident>[]) {
      if (i.ts > at) at = i.ts;
    }
    return at;
  }

  /// The identities that show [group] as it is now: its founding (10.1),
  /// the newest one that gave it its name, and the newest that said its
  /// picture. What a reader needs to draw a folder it only knows from its
  /// group's listing.
  List<String> namedBy(String group) {
    final g = group.trim().toUpperCase();
    final f = _founding[g];
    if (f == null) return const [];
    final nick = nickOf(g);
    _Ident? named, pictured;
    for (final i in _idents[g] ?? const <_Ident>[]) {
      if (nick != f.nick && i.nick == nick && (named == null || i.ts > named.ts)) {
        named = i;
      }
      if (i.pictured && (pictured == null || i.ts > pictured.ts)) pictured = i;
    }
    return {
      f.id,
      if (named != null) named.id,
      if (pictured != null) pictured.id,
    }.toList();
  }

  final Map<String, String> _nickMemo = {};

  String _nickNow(String g) {
    final f = _founding[g];
    if (f == null) return '';
    var nick = f.nick;
    final idents = _idents[g];
    if (idents == null || idents.isEmpty) return nick;
    final hold = holdOf(g);
    final chain = _chainOf(g, hold);
    for (final i in [...idents]..sort((a, b) => a.ts - b.ts)) {
      if (i.nick == null || i.keyHex != chain.adminAt(i.ts).keyHex) continue;
      if (!_witnessedUnder(g, i.id, i.carriers, hold, ours: isOurKey?.call(i.keyHex) ?? false)) {
        continue;
      }
      nick = i.nick!;
    }
    return nick;
  }

  /// Whether this install is the admin of [group] now (XPRS.md 10.6): the
  /// chain has reached one of our keys.
  bool administers(String group) {
    final g = group.trim().toUpperCase();
    if (!g.startsWith('X5')) return false;
    final c = chainOf(g);
    return c != null && (isOurKey?.call(c.admin.keyHex) ?? false);
  }

  /// Every group this install is the admin of now, newest founding first,
  /// each with its name as a screen shows it ([nickOf] is the wire form).
  List<({String call, String nick, int founded})> administered() {
    final out = [
      for (final g in _founding.keys)
        if (administers(g))
          (
            call: g,
            nick: xprsGroupNickShown(nickOf(g)),
            founded: _founding[g]!.tsMs
          )
    ]..sort((a, b) => b.founded - a.founded);
    return out;
  }

  /// Whether this station is one of [group]'s chosen archivers.
  bool witnessFor(String group) =>
      holdOf(group).any((h) => isOurs?.call(h) ?? false);

  bool _witnessedUnder(String g, String id, Set<String> carriers,
      List<String> hold, {bool ours = false}) {
    if (ours) return true;
    if (_witnessed[g]?.contains(id) ?? false) return true;
    if (hold.any((h) => isOurs?.call(h) ?? false)) return true;
    return carriers.any((c) => _carriedBy(c, hold));
  }

  /// Whether [carrier] (a callsign, or the address a packet came from over
  /// the internet) is one of the stations in [hold].
  bool _carriedBy(String carrier, List<String> hold) =>
      hold.contains(carrier) ||
      hold.any((h) => carrierIs?.call(carrier, h) ?? false);

  bool _actWitnessed(String g, _Act a, List<String> hold) =>
      _witnessedUnder(g, a.id, a.carriers, hold,
          ours: isOurs?.call(a.signer) ?? false);

  void _markWitnessed(String g, String id) {
    if (_witnessed.putIfAbsent(g, () => <String>{}).add(id)) {
      onWitnessed?.call(g, id);
    }
  }

  void _noteWitnessed(String g, String id, Set<String> carriers, String signer) {
    final hold = holdOf(g);
    if (carriers.any((c) => _carriedBy(c, hold))) _markWitnessed(g, id);
  }

  void _witnessChanged(String g, String id) {
    final hold = holdOf(g);
    final list = _acts[g];
    final a = list == null ? null : [for (final x in list) if (x.id == id) x];
    final carriers = a == null || a.isEmpty
        ? (_idents[g]?.firstWhere((i) => i.id == id).carriers ?? const <String>{})
        : a.first.carriers;
    if (!carriers.any((c) => _carriedBy(c, hold))) return;
    _markWitnessed(g, id);
    _cache.remove(g);
    _nickMemo.remove(g);
    _rev++;
    _nextChange.remove(g);
    if (_changes.hasListener) _changes.add(g);
    CoreState.instance.changed(CoreState.groups);
  }

  /// The chain of admins of [g] (10.6) under [hold] as its witnesses.
  XprsChain _chainOf(String g, List<String> hold, {int? upTo}) {
    final f = _founding[g]!;
    return XprsChain.resolve(f, [
      for (final a in _acts[g] ?? const <_Act>[])
        ChainAct(
          id: a.id,
          signer: a.signer,
          signerKey: a.signerKey,
          tsMs: a.ts,
          grant: a.grant,
          role: a.role,
          accept: a.accept,
          ref: a.hideRef,
          witnessed: _actWitnessed(g, a, hold),
        )
    ], founderCall: _founderCall(g, f.keyHex), upTo: upTo);
  }

  /// The callsign the founder goes by: what this station knows the key as,
  /// else the `f:` of an act that key signed here, else the person's
  /// callsign the key derives (XPRS.md 3.0).
  String _founderCall(String g, String keyHex) {
    final known = callForKey?.call(keyHex);
    if (known != null && known.isNotEmpty) return known;
    for (final a in _acts[g] ?? const <_Act>[]) {
      if (a.signerKey == keyHex && a.signer.isNotEmpty) return a.signer;
    }
    try {
      return 'X1${NostrCrypto.deriveCallsign(keyHex)}';
    } catch (_) {
      return '';
    }
  }

  /// The chain of admins of [group] as this station holds it, or null when
  /// its founding is not held.
  XprsChain? chainOf(String group) {
    final g = group.trim().toUpperCase();
    if (!_founding.containsKey(g)) return null;
    return _chainOf(g, holdOf(g));
  }

  /// Whether this station, as one of the group's chosen archivers, refuses
  /// to record [p] (XPRS.md 10.6.1): an act of authority not signed by the
  /// admin the chain has reached (or a moderator of the moment, for what a
  /// moderator may do), a handover that does not name the newest link, an
  /// acceptance of a handover nobody offered, or an admin's act dated more
  /// than a few minutes from now. False for anything this station is no
  /// witness for, and for a member's own acceptance or leaving.
  bool refusesAsWitness(XprsPacket p, {int? nowMs}) {
    if (p.type != 'moderate') return false;
    final g = (p['d'] ?? '').trim().toUpperCase();
    if (!g.startsWith('X5') || !_founding.containsKey(g)) return false;
    final hold = holdOf(g);
    if (!hold.any((h) => isOurs?.call(h) ?? false)) return false;
    final signer = _base(p['f'] ?? '');
    final pub = _signerKey(signer, g, p);
    // An act this witness cannot check is not recorded: what it records is
    // what every client takes as the group's (10.6.1).
    if (pub == null) return true;
    final key = HEX.encode(pub);
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final ts = xprsParseTs(p['ts']) ?? 0;
    final chain = _chainOf(g, hold);
    final accept = (p['accept'] ?? '').trim().toLowerCase();
    final ref = (p['r'] ?? '').trim();
    if (accept == 'admin') {
      final h = chain.pending;
      return h == null || h.to != signer || h.id != ref;
    }
    if (accept.isNotEmpty || (p['leave'] ?? '').trim().isNotEmpty) return false;
    final role = (p['role'] ?? '').trim().toLowerCase();
    if (key == chain.admin.keyHex) {
      if ((ts - now).abs() > _futureSlackMs) return true;
      if (role == 'admin') {
        return _calls(p['grant']).length != 1 || ref != chain.admin.id;
      }
      return false;
    }
    // Not the admin: a moderator's act, under 10.3 and 10.4.
    final r = rosterOf(g, nowMs: now);
    if (r.roles[signer] != XprsRole.mod) return true;
    return role == 'mod' || role == 'sub' || role == 'admin';
  }

  /// The groups this station belongs to or administers, each with the chosen
  /// archivers to ask for its record (10.6.1), never ourselves.
  List<({String group, String peer})> witnessPairs(String me) {
    final out = <({String group, String peer})>[];
    final up = parents();
    // A folder listed under one of ours is asked for before its founding is
    // held: that founding is one of the things its archivers hand back.
    for (final g in {...known, ...up.keys}) {
      final r = rosterOf(g);
      final role = r.roles[_base(me)];
      final mine = role == XprsRole.member ||
          role == XprsRole.mod ||
          role == XprsRole.admin ||
          role == XprsRole.invited ||
          _underOurs(g, _base(me), up, invited: true);
      if (!mine) continue;
      for (final h in keptWith(g, up: up)) {
        if (isOurs?.call(h) ?? false) continue;
        out.add((group: g, peer: h));
      }
    }
    return out;
  }

  /// The archivers that keep [group]: its own chosen ones (10.1 `hold:`),
  /// or, for a folder whose founding is not here yet, its group's, which
  /// hand that founding back with the rest.
  List<String> keptWith(String group, {Map<String, String>? up}) {
    var g = group.trim().toUpperCase();
    var hold = holdOf(g);
    if (hold.isNotEmpty) return hold;
    final tree = up ?? parents();
    for (var d = 0; hold.isEmpty && d < maxDepth; d++) {
      final p = tree[g];
      if (p == null) break;
      hold = holdOf(p);
      g = p;
    }
    return hold;
  }

  /// Whether this station keeps [group] as [keptWith] names its archivers:
  /// one of its chosen ones, or of its group's for a folder that names none.
  bool keeps(String group) =>
      keptWith(group).any((h) => isOurs?.call(h) ?? false);

  /// The folders (10.2, listed `role:sub`) under any of [roots], at every
  /// depth. They keep their messages where their group does, so whoever
  /// reads a group asks the same archivers for them.
  List<String> foldersUnder(Iterable<String> roots) {
    final up = parents();
    if (up.isEmpty) return const [];
    final top = {for (final r in roots) r.trim().toUpperCase()};
    final out = <String>[];
    for (final c in up.keys) {
      var p = up[c];
      for (var d = 0; p != null && d < maxDepth; d++) {
        if (top.contains(p)) {
          out.add(c);
          break;
        }
        p = up[p];
      }
    }
    return out;
  }

  /// Whether [call] reads [group] as a folder of a group they are in (or,
  /// with [invited], invited to): what a witness asks before serving a
  /// folder's record to them.
  bool inFolderOf(String group, String call, {bool invited = false}) =>
      _underOurs(group.trim().toUpperCase(), _base(call), parents(),
          invited: invited);

  /// Whether [group] is a folder (10.2, listed `role:sub`) somewhere under a
  /// group [me] is in, as [up] (from [parents]) draws the tree. A folder
  /// keeps its messages with the archivers its group chose, so whoever is in
  /// the group reads it from them; nobody is invited folder by folder.
  bool _underOurs(String group, String me, Map<String, String> up,
      {bool invited = false}) {
    var g = up[group];
    for (var depth = 0; g != null && depth < maxDepth; depth++) {
      final role = rosterOf(g).roles[me];
      if (role == XprsRole.member ||
          role == XprsRole.mod ||
          role == XprsRole.admin ||
          (invited && role == XprsRole.invited)) {
        return true;
      }
      g = up[g];
    }
    return false;
  }

  /// Does this `t:moderate` belong to a group THIS station is part of?
  ///
  /// A group act is addressed to the group, never to a person, so the funnel's
  /// "is it for us" test says no to every one of them — and with the archiver
  /// off, the record of a group you belong to was thrown away as somebody
  /// else's chatter. Section 26.4 replays that record from the packets and
  /// nothing else, so a station that keeps none of them forgets every group it
  /// was ever in the moment it restarts.
  bool concernsUs(XprsPacket p, String selfBase) {
    final group = (p['d'] ?? '').trim().toUpperCase();
    if (group.isEmpty) return false;
    final me = selfBase.trim().toUpperCase();
    if (p.type != 'moderate') {
      // Traffic addressed to a group we are IN is our own mail: the group is
      // the addressee, so the funnel's person-shaped test never matches it,
      // and a room whose messages are not kept has no history to show and
      // nothing to replay to anybody who asks.
      if (me.isEmpty || !known.contains(group)) return false;
      final role = rosterOf(group).roles[me];
      return role == XprsRole.member ||
          role == XprsRole.mod ||
          role == XprsRole.admin ||
          // A folder of a group we are in or invited to: asked of its
          // archivers like the group ([witnessPairs]), so kept like it.
          _underOurs(group, me, parents(), invited: true);
    }
    // A group whose record we already keep is ours outright.
    if (_acts.containsKey(group) || _founding.containsKey(group)) return true;
    if (me.isEmpty) return false;
    // Named in the act, or speaking in it — an invitation, a revocation, or
    // our own acceptance coming back.
    if ((p['f'] ?? '').trim().toUpperCase() == me) return true;
    return _calls(p['grant']).contains(me) || _calls(p['revoke']).contains(me);
  }

  /// The groups [me] belongs to (member, moderator or admin), from the acts
  /// held. Rosters are cached, so this is a lookup per known group.
  /// The groups holding an act that names [me] (an invitation, a handover)
  /// whatever its standing here: one not yet confirmed by the group's
  /// witnesses (10.6.1) is asked of them, so the person sees the offer.
  List<String> namingGroups(String me) {
    final m = _base(me);
    if (m.isEmpty) return const [];
    return [
      for (final e in _acts.entries)
        if (e.value.any((a) => a.grant.contains(m))) e.key
    ];
  }

  List<String> memberGroups(String me) {
    final m = me.trim().toUpperCase();
    if (m.isEmpty) return const [];
    return [
      for (final g in known)
        if (switch (rosterOf(g).roles[m]) {
          XprsRole.member || XprsRole.mod || XprsRole.admin => true,
          _ => false,
        })
          g
    ];
  }

  /// Replay the acts this station already holds (26.4).
  ///
  /// The roster lives in memory, so without this a restart loses every group —
  /// which reads as "the group vanished" rather than as "we forgot", and is
  /// exactly the failure a signed, replayable record is supposed to prevent.
  /// The packets are signed, so nothing is trusted that was not checked; this
  /// costs one indexed query and no airtime, like `rebindFromArchive`.
  int hydrate(List<String> wires) {
    var n = 0;
    for (final w in wires) {
      final p = XprsPacket.parse(w);
      if (p == null) continue;
      if (p.type == 'identity') {
        if (offerIdentity(p)) n++;
      } else if (p.type == 'moderate') {
        if (offer(p)) n++;
      }
    }
    return n;
  }

  /// What the store kept as recorded by a chosen archiver (10.6.1), given
  /// back at start.
  void witnessedFromStore(String group, Iterable<String> ids) {
    final g = group.trim().toUpperCase();
    _witnessed.putIfAbsent(g, () => <String>{}).addAll(ids);
    _cache.remove(g);
    _nickMemo.remove(g);
    _rev++;
  }

  /// [hydrate] without checking signatures on this isolate: each batch's
  /// verdicts are worked out on the crypto worker first ([xprsWarmVerdict]),
  /// so [offer]'s check is a lookup. Sliced as well, for a verdict the worker
  /// shed. Checked here, a few hundred acts held the main isolate for
  /// seconds at every launch (17% of its first half minute on TANK2,
  /// 2026-12-13, performance.md 8.41).
  /// The key a group's own identity names: it is signed with it (10.1).
  static Uint8List? _ownKeyOf(XprsPacket p) {
    try {
      final hex = NostrCrypto.decodeNpub((p['k'] ?? '').trim());
      return hex.length == 64 ? Uint8List.fromList(HEX.decode(hex)) : null;
    } catch (_) {
      return null;
    }
  }

  Future<int> hydrateSliced(List<String> wires, {int sliceMs = 10, int batch = 64}) async {
    var n = 0;
    final slice = Stopwatch()..start();
    for (var i = 0; i < wires.length; i += batch) {
      final all = [
        for (final w in wires.skip(i).take(batch))
          if (XprsPacket.parse(w) case final p?) p,
      ];
      // The founding first: what the acts are judged against (10.1). Its
      // signature is checked on the crypto worker as those of the acts are: one
      // for each group, on the thread that draws, was three seconds of every
      // start on a phone with 28 groups (stall gate, 2026-12-29).
      final said = [for (final p in all) if (p.type == 'identity') p];
      await Future.wait([for (final p in said) xprsWarmVerdict(p, _ownKeyOf(p))]);
      for (final p in said) {
        if (offerIdentity(p)) n++;
        if (slice.elapsedMilliseconds >= sliceMs) {
          await Future<void>.delayed(Duration.zero);
          slice.reset();
        }
      }
      final acts = [for (final p in all) if (p.type == 'moderate') p];
      final resolve = keyResolver;
      if (resolve != null) {
        await Future.wait([
          for (final p in acts)
            if (resolve((p['f'] ?? '').trim().toUpperCase()) case final k
                when !xprsVerdictKnown(p, k))
              xprsWarmVerdict(p, k),
        ]);
      }
      for (final p in acts) {
        if (offer(p)) n++;
        if (slice.elapsedMilliseconds >= sliceMs) {
          await Future<void>.delayed(Duration.zero);
          slice.reset();
        }
      }
    }
    return n;
  }

  /// Drop the in-memory record of one group. The caller is responsible for
  /// the archive too, or a restart replays what was just forgotten.
  void forget(String group) => _forget(group.trim().toUpperCase());

  void _forget(String group) {
    _acts.remove(group);
    _founding.remove(group);
    _idents.remove(group);
    _witnessed.remove(group);
    _cache.remove(group);
    _nickMemo.remove(group);
    _rev++;
    _nextChange.remove(group);
  }

  /// 10.4.2 takes two of the values `state:` has (11.7); any other is a
  /// device's condition and says nothing about a group.
  static String _state(String? v) {
    final s = (v ?? '').trim().toLowerCase();
    return s == 'closed' || s == 'open' ? s : '';
  }

  static List<String> _calls(String? v) {
    if (v == null || v.isEmpty) return const [];
    return v
        .split(',')
        .map((c) => c.trim().toUpperCase())
        .where((c) => c.isNotEmpty)
        .toList();
  }

  /// The roster as it stands now. O(1) unless an act arrived or an `until:`
  /// fell due since the last call.
  XprsRoster rosterOf(String group, {int? nowMs, bool haveKey = true}) {
    final g = group.trim().toUpperCase();
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final due = _nextChange[g] ?? 0;
    final cached = _cache[g];
    if (cached != null && (due == 0 || now < due)) return cached;
    final built = _replay(g, now, haveKey);
    _cache[g] = built;
    _rev++;
    return built;
  }

  /// Section 26.7: membership decides DISPLAY and nothing else, and a client
  /// that cannot verify fails open.
  bool mayPost(String group, String callsign,
      {int? nowMs, bool haveKey = true}) {
    final r = rosterOf(group, nowMs: nowMs, haveKey: haveKey);
    if (!r.verified) return true; // fail open, and say so elsewhere
    final role = r.roles[callsign.trim().toUpperCase()] ?? XprsRole.none;
    // 26.3.1: invited is not membership -- a pending grant "confers no right
    // to post". 26.2: a listed subgroup is not a member of its parent.
    return role == XprsRole.member ||
        role == XprsRole.mod ||
        role == XprsRole.admin ||
        _folderMember(group, callsign.trim().toUpperCase(), role);
  }

  /// The newest act on [group]'s record: its `ts:` (epoch ms) and section 5
  /// identifier, what a groups index names beside the member count it
  /// counted (12.9.7). Null when the record is empty.
  ({int ts, String id})? newestAct(String group) {
    final acts = _acts[group.trim().toUpperCase()];
    if (acts == null || acts.isEmpty) return null;
    var best = acts.first;
    for (final a in acts) {
      if (a.ts > best.ts || (a.ts == best.ts && a.id.compareTo(best.id) < 0)) {
        best = a;
      }
    }
    return (ts: best.ts, id: best.id);
  }

  /// How many of [group]'s acts are dated at or before [ts]: two moments
  /// with the same count see the same record, so a caller judging many
  /// posts (postStands) replays once per count, not once per post.
  int actsUpTo(String group, int ts) {
    final acts = _acts[group.trim().toUpperCase()];
    if (acts == null) return 0;
    var n = 0;
    for (final a in acts) {
      if (a.ts <= ts) n++;
    }
    return n;
  }

  /// Whether [callsign] may post to [group] NOW: a member of it, and, while
  /// the group is closed to new posts (XPRS.md 10.4.2), one of its
  /// moderators or its admin. What a station asks before it writes there.
  /// [mayPost] stays the question of membership alone (who reads a group's
  /// files does not change when it closes).
  bool mayPostNow(String group, String callsign,
      {int? nowMs, bool haveKey = true}) {
    final r = rosterOf(group, nowMs: nowMs, haveKey: haveKey);
    if (!r.verified) return true; // fail open (10.7)
    final c = callsign.trim().toUpperCase();
    final role = r.roles[c] ?? XprsRole.none;
    if (role == XprsRole.mod || role == XprsRole.admin) return true;
    return (role == XprsRole.member || _folderMember(group, c, role)) &&
        !r.closed;
  }

  /// A folder (10.2) is written in by whoever is in its group: nobody is
  /// let into it folder by folder. Somebody the folder itself put out
  /// (any role of their own there) is judged by that.
  bool _folderMember(String group, String c, XprsRole role) =>
      role == XprsRole.none &&
      _underOurs(group.trim().toUpperCase(), c, parents());

  /// Whether a post [callsign] dated [tsMs] is the group's to show: they
  /// were a member then (10.4), and the group was open then or they held
  /// authority (10.4.2). One replay of the record as it stood at that moment.
  bool postStands(String group, String callsign, int tsMs) {
    final g = group.trim().toUpperCase();
    final c = callsign.trim().toUpperCase();
    if (g.isEmpty || c.isEmpty) return false;
    // A station's open rooms: the station is their admin (10.10). A group
    // has no key, so nothing signs as an `X5`.
    if (c == g && !g.startsWith('X5')) return true;
    final r = _replay(g, tsMs, true, upTo: tsMs);
    final role = r.roles[c] ?? XprsRole.none;
    if (role == XprsRole.mod || role == XprsRole.admin) return true;
    return (role == XprsRole.member || _folderMember(g, c, role)) && !r.closed;
  }

  /// What [callsign] was in [group] at [tsMs] (XPRS.md 10.4: authority is
  /// judged at the moment of the act, and 10.4.1 compares two roles at the
  /// moment of a moderator's act). Replays the record as it stood then, so it
  /// is a walk over the acts, asked when a wapp judges a moderation act and
  /// never per packet. [XprsRole.none] for somebody the record does not know.
  XprsRole roleAt(String group, String callsign, int tsMs) {
    final g = group.trim().toUpperCase();
    final c = callsign.trim().toUpperCase();
    if (g.isEmpty || c.isEmpty) return XprsRole.none;
    if (c == g) return g.startsWith('X5') ? XprsRole.none : XprsRole.admin;
    final r = _replay(g, tsMs, true, upTo: tsMs);
    return r.roles[c] ?? XprsRole.none;
  }

  /// The edits and removals in force for [group], oldest first.
  List<XprsModeration> moderationOf(String group, {bool haveKey = true}) =>
      rosterOf(group, haveKey: haveKey).moderation;

  /// Replay the record. Three passes, and they exist so that two
  /// implementations reach the same answer from the same packets (26.4).
  XprsRoster _replay(String group, int now, bool haveKey, {int? upTo}) {
    final acts = _acts[group] ?? const <_Act>[];
    final founding = _founding[group];
    // 10.10: a station is the group of its own open rooms; only an `X5` is a
    // closed group with a member list and a chain of admins (10.1, 10.6).
    final openRooms = !group.startsWith('X5');
    // No record held at all is a record this station knows to be incomplete:
    // 10.7 fails open and says so, rather than showing the group empty.
    if (acts.isEmpty && founding == null) return XprsRoster({}, {}, false);

    // The chain of admins (10.6), and with it who the admin was at the
    // moment of each act. An act is the admin's when it is signed by that
    // admin's key and one of the chosen archivers recorded it (10.6.1).
    final hold = openRooms ? const <String>[] : holdOf(group);
    final chain = founding == null ? null : _chainOf(group, hold, upTo: upTo);
    bool adminAct(_Act a) {
      if (openRooms) return a.signer == group;
      if (chain == null || a.signerKey.isEmpty) return false;
      return a.signerKey == chain.adminAt(a.ts).keyHex &&
          _actWitnessed(group, a, hold);
    }

    // PASS A -- what the admin voided. "The admin can void a moderator's
    // record": `revoke:X since:T` withdraws X and everything they did from T.
    // Only the admin can do this, and that test needs no roster, so it can
    // be settled before the walk.
    final voids = <String, int>{};
    for (final a in acts) {
      if (a.since == null || !adminAct(a)) continue;
      for (final c in a.revoke) {
        final at = a.since!;
        final prev = voids[c];
        if (prev == null || at < prev) voids[c] = at;
      }
    }

    // PASS B -- drop what was voided, then order. Newest wins per signer, and
    // where two acts share a `ts:` the smaller identifier stands, so a tie
    // breaks the same way everywhere.
    final live = <_Act>[];
    for (final a in acts) {
      final from = voids[a.signer];
      if (from != null && a.ts >= from) continue;
      // The record as it stood at a moment: what an act's authority is judged
      // against (10.4), and what [roleAt] asks for.
      if (upTo != null && a.ts > upTo) continue;
      live.add(a);
    }
    live.sort((x, y) {
      if (x.ts != y.ts) return x.ts - y.ts;
      // A grant and its OWN acceptance can share a ts (both signed in the same
      // second — a self-grant on group creation does exactly this). 26.4 says
      // membership begins at the acceptance's ts "if the grant was in force at
      // that moment", and a same-ts grant IS in force, so the grant must be
      // walked first or the acceptance finds no offer and is dropped. So on a
      // shared ts every acceptance walks after everything else: a TOTAL
      // order, the same walk everywhere. (Ordering only the grant-acceptance
      // PAIR, with the id deciding the rest, was not one: three same-second
      // acts could sort the acceptance before its grant, and did on the
      // ESP32's qsort.) The id rule still decides every other tie.
      final xa = x.accept.isNotEmpty ? 1 : 0, ya = y.accept.isNotEmpty ? 1 : 0;
      if (xa != ya) return xa - ya;
      // 10.4: "the smaller identifier stands". The walk lets the act walked
      // LAST stand, so a tie walks the larger identifier first.
      return y.id.compareTo(x.id);
    });

    // PASS C -- walk in order. Authority is judged AT THE MOMENT OF THE ACT,
    // so the roles accumulated so far are exactly the right ones to test
    // against: a moderator's revoke counts if they held role:mod then,
    // whatever their status now.
    final roles = <String, XprsRole>{};
    final hidden = <String>{};
    final moderation = <XprsModeration>[];
    final suspended = <String, int>{}; // callsign -> until
    final away = <String, int>{}; // 10.10: sent away from an open room
    var closedSince = 0; // 10.4.2: the newest state act that counts decides
    // Offers awaiting an acceptance: callsign -> the grant that made them.
    final offered = <String, ({String id, XprsRole role, int ts})>{};
    var nextChange = 0;
    // Who the chain has made admin so far in the walk: the founder, then
    // each admin from their acceptance on; the one before keeps a member's
    // place (10.6).
    var link = 0;
    void advance(int ms) {
      if (chain == null) return;
      while (link + 1 < chain.links.length && chain.links[link + 1].fromMs <= ms) {
        final was = chain.links[link].call;
        link++;
        if (was.isNotEmpty && roles[was] == XprsRole.admin) {
          roles[was] = XprsRole.member;
        }
        final now0 = chain.links[link].call;
        if (now0.isNotEmpty) {
          roles[now0] = XprsRole.admin;
          offered.remove(now0);
        }
      }
    }
    if (chain != null && chain.links.first.call.isNotEmpty) {
      roles[chain.links.first.call] = XprsRole.admin;
    }

    for (final a in live) {
      advance(a.ts);
      final isAdmin = adminAct(a);
      final signerRole = roles[a.signer] ?? XprsRole.none;
      // A moderator suspended at this moment holds no authority in it (10.4).
      final away0 = suspended[a.signer];
      final isMod = isAdmin ||
          (signerRole == XprsRole.mod && (away0 == null || away0 <= a.ts));
      // A member's own accept/leave needs no authority -- it is about
      // themselves and nobody else. Everything below the authority gate is an
      // act upon OTHERS, which is what authority is for.
      final selfAct = a.accept.isNotEmpty || a.leave.isNotEmpty;
      if (!isAdmin && !isMod && !selfAct) continue;

      // 10.3: a moderator may grant MEMBERSHIP (accepting somebody who asked
      // to join), revoke and hide; only the admin appoints moderators and
      // lists folders. A moderator's grant never touches somebody who
      // already holds a place, so it cannot demote a moderator to invited.
      final modGrant = !isAdmin &&
          isMod &&
          a.role != 'mod' &&
          a.role != 'sub' &&
          a.role != 'admin';
      // 10.5: a grant with `until:` stands until then; one already past it
      // grants nothing, and the roster is recomputed when it lapses.
      final lapsed = a.until != null && a.until! <= now;
      if (a.grant.isNotEmpty &&
          a.until != null &&
          !lapsed &&
          (nextChange == 0 || a.until! < nextChange)) {
        nextChange = a.until!;
      }
      // A handover (`role:admin`) is the chain's, read above (10.6).
      if (a.grant.isNotEmpty && !lapsed && a.role != 'admin' && (isAdmin || modGrant)) {
        final sub = a.role == 'sub';
        final role = a.role == 'mod' ? XprsRole.mod : XprsRole.member;
        for (final c in a.grant) {
          final holds = roles[c] == XprsRole.member ||
              roles[c] == XprsRole.mod ||
              roles[c] == XprsRole.admin;
          if (openRooms && !sub && role == XprsRole.member) {
            // 10.10: in a station's open rooms a grant without `role:` makes
            // somebody an ordinary visitor again: it lifts a revocation, ends
            // a moderator's role or withdraws an appointment not yet
            // accepted. It admits nobody to anything, so it is no invitation,
            // and only the admin's counts. (TANK2's station dismissed a
            // moderator so, and the person's phone asked them at every start
            // to join a "group" that was a station.)
            if (!isAdmin) continue;
            roles.remove(c);
            offered.remove(c);
            suspended.remove(c);
            away.remove(c);
            continue;
          }
          if (modGrant && holds) continue;
          if (holds && !sub) {
            // 10.3: the admin's grant to somebody who already holds a place
            // changes their role, never their place. A plain grant to a
            // moderator takes the role away at once -- like a removal, it
            // needs no consent. `role:mod` to a member is an offer that waits
            // on `accept:mod` while they stay a member and keep posting.
            if (role == XprsRole.mod && roles[c] == XprsRole.member) {
              offered[c] = (id: a.id, role: role, ts: a.ts);
            } else if (role == XprsRole.member && roles[c] == XprsRole.mod) {
              roles[c] = XprsRole.member;
              offered.remove(c);
            }
            continue;
          }
          if (sub) {
            // 26.2/26.3.1: a subgroup is a keypair, not a person. A listing
            // "confers nothing", so asking it to consent would be ceremony.
            roles[c] = XprsRole.sub;
            suspended.remove(c);
            continue;
          }
          // 26.3.1: a grant naming a PERSON is an offer. It confers nothing
          // until they sign an acceptance, so record the offer and wait.
          offered[c] = (id: a.id, role: role, ts: a.ts);
          roles[c] = XprsRole.invited;
          suspended.remove(c);
          // 10.10: in an open room the ADMIN's grant makes somebody an
          // ordinary visitor again, so it also lifts a revocation; a
          // moderator's does not.
          if (isAdmin) away.remove(c);
        }
      }

      // The member answering (26.3.1), signed by themselves -- so `isAdmin`
      // and `isMod` are irrelevant here and the authority test above must not
      // have skipped it.
      if (a.accept.isNotEmpty && a.accept != 'admin') {
        final o = offered[a.signer];
        // Bound to a SPECIFIC offer: `r:` names the grant accepted, so a
        // withdrawn grant cannot be accepted after the fact and a stray
        // acceptance names nothing.
        if (o != null && o.id == a.hideRef && a.ts >= o.ts) {
          // The offered role is what is granted; `accept:mod` on a member's
          // offer confers nothing more, and a moderator's offer answered with
          // `accept:member` is the role declined.
          roles[a.signer] = o.role == XprsRole.mod && a.accept == 'mod'
              ? XprsRole.mod
              : XprsRole.member;
          offered.remove(a.signer);
        }
      }

      // Leaving is the member's alone and takes no `r:`. What it leaves behind
      // is the point: a signed record that they went.
      if (a.leave.isNotEmpty) {
        roles.remove(a.signer);
        offered.remove(a.signer);
        suspended.remove(a.signer);
      }
      // Everything below acts upon OTHERS. A member's acceptance or leaving
      // got past the gate above for its own sake only: whatever else the
      // same packet says is not theirs to say (10.3, 10.4.1).
      if (!isMod) continue;
      for (final c in a.revoke) {
        if (a.until != null) {
          // A suspension is a revocation with an end. Past its moment it
          // lapses and the grant it interrupted stands again.
          if (a.until! > now) {
            suspended[c] = a.until!;
            away[c] = a.until!;
            if (nextChange == 0 || a.until! < nextChange) nextChange = a.until!;
          } else {
            away.remove(c);
          }
        } else {
          roles.remove(c);
          suspended.remove(c);
          // A grant already revoked cannot be accepted afterwards (10.4).
          offered.remove(c);
          away[c] = 0;
        }
      }
      if (a.hide.isNotEmpty && a.hideRef.isNotEmpty) hidden.add(a.hideRef);
      // 10.4.2: the walk is in order of ts, and only the admin and a
      // moderator of that moment got past the authority gate above.
      if (a.state == 'closed' && isMod) {
        closedSince = a.ts;
      } else if (a.state == 'open' && isMod) {
        closedSince = 0;
      }
      // 10.4.1: an edit or a removal of somebody's publication. The authority
      // gate above already dropped anyone who was neither the admin nor a
      // moderator AT THIS MOMENT, and the void in PASS A dropped a moderator
      // the admin withdrew from this moment on.
      if (a.edit.isNotEmpty && a.text.isNotEmpty) {
        moderation.add(XprsModeration(a.id, 'edit', a.edit, a.signer,
            isAdmin ? XprsRole.admin : XprsRole.mod, a.ts, a.text));
      } else if (a.remove == 'message' && a.hideRef.isNotEmpty) {
        moderation.add(XprsModeration(a.id, 'remove', a.hideRef, a.signer,
            isAdmin ? XprsRole.admin : XprsRole.mod, a.ts, ''));
      }
    }
    advance(upTo ?? now);
    for (final c in suspended.keys) {
      roles[c] = XprsRole.none;
    }
    String admin = '';
    if (openRooms) {
      roles[group] = XprsRole.admin;
      admin = group;
    } else if (chain != null) {
      admin = chain.adminAt(upTo ?? now).call;
      if (admin.isNotEmpty) roles[admin] = XprsRole.admin;
    }

    if (upTo == null) {
      if (nextChange != 0) {
        _nextChange[group] = nextChange;
      } else {
        _nextChange.remove(group);
      }
    }
    // 10.6.2: a group with no founding held or no chosen archiver has no
    // confirmed admin; the client fails open and says so (10.7).
    final verified = openRooms ? haveKey : (founding != null && hold.isNotEmpty);
    return XprsRoster(
        roles,
        hidden,
        verified,
        {for (final e in offered.entries) e.key: e.value.id},
        moderation,
        away,
        {for (final e in offered.entries) e.key: e.value.role},
        closedSince,
        {for (final e in offered.entries) e.key: e.value.ts})
      ..admin = admin
      ..handover = chain?.pending;
  }

  /// The tree the `role:sub` listings make (26.2): each listed group mapped
  /// to the group that lists it, over every record this station keeps.
  ///
  /// Built from the cached rosters, so it costs a map walk per group and
  /// runs when a screen asks, never per packet. The rules that keep a
  /// listing from becoming a weapon are applied in [treeOf].
  Map<String, String> parents() {
    // Asked per packet by the folder rules: drawn again only when a roster
    // was rebuilt or dropped since.
    final memo = _parentsMemo;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (memo != null &&
        _parentsRev == _rev &&
        !_nextChange.values.any((d) => d != 0 && d <= now)) {
      return memo;
    }
    final tree = treeOf({
      for (final g in _acts.keys)
        g: [
          for (final e in rosterOf(g).roles.entries)
            if (e.value == XprsRole.sub) e.key,
        ],
    });
    final kept = Map<String, String>.unmodifiable(tree);
    _parentsMemo = kept;
    _parentsRev = _rev;
    return kept;
  }

  /// The group that lists [folder] as its folder (10.2) and the act that
  /// does, newest first: what a reader who knows only the folder needs to
  /// draw it inside its group. Null for a group that is no folder.
  ({String parent, String id})? listingOf(String folder) {
    final f = _base(folder);
    final parent = parents()[f];
    if (parent == null) return null;
    final acts = _acts[parent];
    if (acts == null) return null;
    _Act? best;
    for (final a in acts) {
      if (a.role != 'sub' || !a.grant.contains(f)) continue;
      if (best == null || a.ts > best.ts) best = a;
    }
    return best == null ? null : (parent: parent, id: best.id);
  }

  /// Bumped whenever a roster is rebuilt or dropped ([parents]' memo).
  int _rev = 0;
  Map<String, String>? _parentsMemo;
  int _parentsRev = -1;

  /// Pure half of [parents]: [listings] maps a group to the groups it lists.
  ///
  /// 26.2: "Five levels, counting the root. A client ignores a listing that
  /// would place a group deeper than that", and "a listing that names a
  /// group already in its own ancestry" is ignored too. A group listed by two
  /// parents takes the one whose callsign sorts first, so every station
  /// draws the same tree from the same packets.
  static Map<String, String> treeOf(Map<String, Iterable<String>> listings) {
    final up = <String, String>{};
    for (final p in listings.keys.toList()..sort()) {
      for (final c in listings[p]!) {
        if (c == p) continue;
        up.putIfAbsent(c, () => p);
      }
    }
    // Cycles first, all at once: a listing that closes a loop is ignored, and
    // which one that is must not depend on the order the walk visits them.
    for (final c in up.keys.toList()..sort()) {
      final seen = <String>{c};
      var at = up[c];
      while (at != null) {
        if (!seen.add(at)) {
          up.remove(c);
          break;
        }
        at = up[at];
      }
    }
    // Then depth: a root is level 1, so a group whose chain to its root is
    // longer than four listings is cut loose.
    final out = <String, String>{};
    for (final e in up.entries) {
      var depth = 1;
      String? at = e.key;
      while ((at = up[at]) != null) {
        depth++;
      }
      if (depth <= maxDepth) out[e.key] = e.value;
    }
    return out;
  }

  /// How deep [group] sits in [tree], counting a root as 1 (26.2).
  static int depthIn(Map<String, String> tree, String group) {
    var depth = 1;
    String? at = group.trim().toUpperCase();
    final seen = <String>{};
    while ((at = tree[at]) != null && seen.add(at!)) {
      depth++;
    }
    return depth;
  }

  /// For the diagnostics. Counts, never the roster itself -- a status endpoint
  /// that serialises every member of every group is a page fetch to count.
  Map<String, dynamic> statusJson() => {
        'groups': _acts.length,
        'acts': _acts.values.fold<int>(0, (n, l) => n + l.length),
        'accepted': accepted,
        'rejected': rejected,
        'unverified': unverified,
        // Wired or not. `unverified` counts acts we could not check; this says
        // whether we are ABLE to check any, which is a different fault and the
        // one that hid for a whole release.
        'resolver': keyResolver != null,
      };

  /// One group, in full -- for `/api/xprs/group?d=X5A3F2`.
  Map<String, dynamic> groupJson(String group, {bool haveKey = true}) {
    final g = group.trim().toUpperCase();
    final r = rosterOf(g, haveKey: haveKey);
    return {
      'group': g,
      'verified': r.verified,
      'acts': (_acts[g] ?? const <_Act>[]).length,
      'roles': {
        for (final e in r.roles.entries) e.key: e.value.name,
      },
      'hidden': r.hidden.toList(),
      // What an invitee needs in order to consent (26.3.1).
      'offers': r.offers,
      // Who runs it, by the chain its witnesses recorded (10.6), and who
      // they are.
      'admin': r.admin,
      'handover': r.handover == null
          ? null
          : {'id': r.handover!.id, 'to': r.handover!.to},
      'hold': holdOf(g),
      'chain': [
        for (final l in chainOf(g)?.links ?? const <ChainLink>[])
          {'id': l.id, 'admin': l.call, 'from': l.fromMs},
      ],
    };
  }

  void clear() {
    _acts.clear();
    _founding.clear();
    _idents.clear();
    _witnessed.clear();
    _parked.clear();
    _parkedCount = 0;
    _cache.clear();
    _nickMemo.clear();
    _rev++;
    _nextChange.clear();
    accepted = 0;
    rejected = 0;
    unverified = 0;
  }
}
