/*
 * Closed groups: who belongs, who may act (docs/XPRS.md section 26).
 *
 * A group is a station. It holds a keypair, so it gets an `X5` callsign and
 * announces itself with the ordinary `t:identity` -- there is no group packet,
 * no registry and no creation ceremony (26.1). Everything else is one type:
 *
 *   t:moderate f:<signer> d:<group> ts:<when> grant:<calls> [role:mod|sub]
 *                                             [until:<when>] [since:<when>]
 *                                             [revoke:<calls>] [r:<id> hide:message]
 *
 * `f:` is always the signer and `d:` is always the group the act concerns, so
 * an admin's act and a moderator's act have the same shape and differ only in
 * who signed (26.3).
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

import 'xprs_archive.dart';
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

  /// The group signing as itself: `f:` equals `d:`. The admin is whoever holds
  /// the group's private key (26.1).
  admin,
}

/// One `t:moderate` act, kept so the replay can be redone when a later act
/// voids part of the record.
class _Act {
  _Act(this.id, this.signer, this.ts, this.grant, this.revoke, this.role,
      this.until, this.since, this.hideRef, this.hide, this.accept, this.leave,
      {this.edit = '', this.remove = '', this.text = '', this.state = ''});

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

  /// False when we hold no key for the group. Section 26.7: a client that
  /// cannot verify FAILS OPEN -- it shows everything and says so, because a
  /// closed group whose announcements have not arrived must look broken rather
  /// than empty.
  final bool verified;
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

  /// Every group this station has heard an act for. Discovery, in the sense
  /// section 26 allows one: there is no directory and no registry, so what a
  /// station knows is exactly what has reached it. Groups it administers are
  /// added by whoever holds the keys, not from here.
  Iterable<String> get known => _acts.keys;

  /// Fires with a group's callsign whenever its record moved, so a screen can
  /// redraw on the packet rather than on a timer. A roster changes when an act
  /// arrives and at no other time -- polling it would be work per tick to
  /// discover that nothing happened (docs/performance.md 8.7).
  Stream<String> get changes => _changes.stream;
  final StreamController<String> _changes = StreamController<String>.broadcast();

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
  /// its signature does not stand up.
  bool offer(XprsPacket p, {int? nowMs}) {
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
    final state = xprsVerify(p, keyResolver?.call(signer));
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
    );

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
    if (list.any((a) => a.id == act.id)) return true; // heard it already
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
    _nextChange.remove(group);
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
    final list = _parked.remove(call.trim().toUpperCase());
    if (list == null) return;
    _parkedCount -= list.length;
    for (final p in list) {
      unverified--;
      offer(p);
    }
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
      if (me.isEmpty || !_acts.containsKey(group)) return false;
      final role = rosterOf(group).roles[me];
      return role == XprsRole.member ||
          role == XprsRole.mod ||
          role == XprsRole.admin;
    }
    // A group whose record we already keep is ours outright.
    if (_acts.containsKey(group)) return true;
    if (me.isEmpty) return false;
    // Named in the act, or speaking in it — an invitation, a revocation, or
    // our own acceptance coming back.
    if ((p['f'] ?? '').trim().toUpperCase() == me) return true;
    return _calls(p['grant']).contains(me) || _calls(p['revoke']).contains(me);
  }

  /// The groups [me] belongs to (member, moderator or admin), from the acts
  /// held. Rosters are cached, so this is a lookup per known group.
  List<String> memberGroups(String me) {
    final m = me.trim().toUpperCase();
    if (m.isEmpty) return const [];
    return [
      for (final g in _acts.keys)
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
      if (p == null || p.type != 'moderate') continue;
      if (offer(p)) n++;
    }
    return n;
  }

  /// [hydrate] without checking signatures on this isolate: each batch's
  /// verdicts are worked out on the crypto worker first ([xprsWarmVerdict]),
  /// so [offer]'s check is a lookup. Sliced as well, for a verdict the worker
  /// shed. Checked here, a few hundred acts held the main isolate for
  /// seconds at every launch (17% of its first half minute on TANK2,
  /// 2026-12-13, performance.md 8.41).
  Future<int> hydrateSliced(List<String> wires, {int sliceMs = 10, int batch = 64}) async {
    var n = 0;
    final slice = Stopwatch()..start();
    for (var i = 0; i < wires.length; i += batch) {
      final acts = <XprsPacket>[
        for (final w in wires.skip(i).take(batch))
          if (XprsPacket.parse(w) case final p? when p.type == 'moderate') p,
      ];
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
    _cache.remove(group);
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
        role == XprsRole.admin;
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
    final role = r.roles[callsign.trim().toUpperCase()] ?? XprsRole.none;
    if (role == XprsRole.mod || role == XprsRole.admin) return true;
    return role == XprsRole.member && !r.closed;
  }

  /// Whether a post [callsign] dated [tsMs] is the group's to show: they
  /// were a member then (10.4), and the group was open then or they held
  /// authority (10.4.2). One replay of the record as it stood at that moment.
  bool postStands(String group, String callsign, int tsMs) {
    final g = group.trim().toUpperCase();
    final c = callsign.trim().toUpperCase();
    if (g.isEmpty || c.isEmpty) return false;
    if (c == g) return true;
    final r = _replay(g, tsMs, true, upTo: tsMs);
    final role = r.roles[c] ?? XprsRole.none;
    if (role == XprsRole.mod || role == XprsRole.admin) return true;
    return role == XprsRole.member && !r.closed;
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
    if (c == g) return XprsRole.admin;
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
    // No act held at all is a record this station knows to be incomplete:
    // 10.7 fails open and says so, rather than showing the group empty.
    if (acts.isEmpty) return XprsRoster({}, {}, false);

    // PASS A -- what the admin voided. "The admin can void a moderator's
    // record": `revoke:X since:T` withdraws X and everything they did from T.
    // Only the group signing as itself can do this, and that test needs no
    // roster, so it can be settled before the walk.
    final voids = <String, int>{};
    for (final a in acts) {
      if (a.signer != group || a.since == null) continue;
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
    // 10.10: a station is the group of its own open rooms; only an `X5` is a
    // closed group with a member list (26).
    final openRooms = !group.startsWith('X5');

    for (final a in live) {
      final isAdmin = a.signer == group;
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
      final modGrant =
          !isAdmin && isMod && a.role != 'mod' && a.role != 'sub';
      // 10.5: a grant with `until:` stands until then; one already past it
      // grants nothing, and the roster is recomputed when it lapses.
      final lapsed = a.until != null && a.until! <= now;
      if (a.grant.isNotEmpty &&
          a.until != null &&
          !lapsed &&
          (nextChange == 0 || a.until! < nextChange)) {
        nextChange = a.until!;
      }
      if (a.grant.isNotEmpty && !lapsed && (isAdmin || modGrant)) {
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
      if (a.accept.isNotEmpty) {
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
    for (final c in suspended.keys) {
      roles[c] = XprsRole.none;
    }
    roles[group] = XprsRole.admin;

    if (upTo == null) {
      if (nextChange != 0) {
        _nextChange[group] = nextChange;
      } else {
        _nextChange.remove(group);
      }
    }
    return XprsRoster(
        roles,
        hidden,
        haveKey,
        {for (final e in offered.entries) e.key: e.value.id},
        moderation,
        away,
        {for (final e in offered.entries) e.key: e.value.role},
        closedSince,
        {for (final e in offered.entries) e.key: e.value.ts});
  }

  /// The tree the `role:sub` listings make (26.2): each listed group mapped
  /// to the group that lists it, over every record this station keeps.
  ///
  /// Built from the cached rosters, so it costs a map walk per group and
  /// runs when a screen asks, never per packet. The rules that keep a
  /// listing from becoming a weapon are applied in [treeOf].
  Map<String, String> parents() => treeOf({
        for (final g in _acts.keys)
          g: [
            for (final e in rosterOf(g).roles.entries)
              if (e.value == XprsRole.sub) e.key,
          ],
      });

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
    };
  }

  void clear() {
    _acts.clear();
    _parked.clear();
    _parkedCount = 0;
    _cache.clear();
    _nextChange.clear();
    accepted = 0;
    rejected = 0;
    unverified = 0;
  }
}
