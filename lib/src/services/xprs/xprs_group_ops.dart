/*
 * xprs_group_ops.dart — doing something about a closed group (XPRS 26.3).
 *
 * Composing an act, moving our OWN roster with it, and putting it on a bearer
 * are three steps that must happen together and in that order, and getting the
 * order wrong is not visible in a screenshot: skip the middle one and the admin
 * is the last station in the world to know what it just decided, because a
 * station never hears its own packet back through the funnel.
 *
 * So they live here once, and both callers — the settings page a person taps
 * and the HTTP API a test drives — go through the same door. `XprsGroupAct`
 * stays pure (it composes and signs, nothing else) and `XprsGroups` stays a
 * replay of packets, so neither of them needs to know a publisher exists.
 */
import 'dart:async';
import 'dart:math' show max;

import 'package:reticulum/reticulum.dart';
import '../media/media_fetch.dart';
import '../media/media_preview.dart';
import 'xprs_archive.dart';
import 'xprs_catchup.dart';
import 'xprs_group_act.dart';
import 'xprs_group_keys.dart';
import 'xprs_groups.dart';
import 'xprs_packet.dart';
import 'xprs_profiles.dart';
import 'xprs_publisher.dart';
import 'xprs_sig.dart';
import 'xprs_vocab.dart';

/// What an attempt did. A refusal is never silent: every caller shows the
/// reason, because "nothing happened" is the failure mode section 26 is
/// hardest to debug through.
class XprsGroupOpResult {
  const XprsGroupOpResult.ok(this.wire) : error = null;
  const XprsGroupOpResult.failed(this.error) : wire = null;

  final String? wire;
  final String? error;
  bool get ok => error == null;
}

/// Somebody other than this person who acts in a group with their own key:
/// a bot this station runs (XPRS.md 3.3). [me] is its callsign.
typedef XprsGroupSigner = ({BigInt scalar, String me, String npub});

class XprsGroupOps {
  XprsGroupOps._();

  /// [d] as a signer: its callsign [me] and the npub of its key.
  static XprsGroupSigner signer(BigInt d, String me) => (
        scalar: d,
        me: me.trim().toUpperCase(),
        npub: NostrCrypto.encodeNpub(_hex(XprsCrypto.publicKeyXOnly(d))),
      );

  /// The archivers a new group names in `hold:` (XPRS.md 10.1): set by the
  /// host to the person's chosen archivers.
  static List<String> Function()? chosenArchivers;

  /// Found a group and announce it (XPRS.md 10.1): its first `t:identity`,
  /// signed with this person's own key, naming it [nick] and its chosen
  /// archivers ([hold], or the person's own). The `X5` is derived from the
  /// founding, so there is nothing to choose. No group key is made or kept.
  /// Null without a profile.
  ///
  /// With [as], the group is founded by that signer (a bot): its key is the
  /// founder's, and this station's own archiver witnesses it beside the
  /// chosen ones, since the signer is not this device.
  static ({String callsign, String nick})? create(
      {String nick = '', List<String>? hold, XprsGroupSigner? as}) {
    final scalar = as?.scalar ?? xprsProfileScalar();
    var npub = as?.npub;
    if (npub == null) {
      final pub = xprsProfilePubXonly();
      if (pub != null) npub = NostrCrypto.encodeNpub(_hex(pub));
    }
    if (scalar == null || npub == null) return null;
    final witnesses = hold ??
        [
          ...?chosenArchivers?.call(),
          if (as != null && XprsArchive.instance.archiverName.isNotEmpty)
            XprsArchive.instance.archiverName.trim().toUpperCase(),
        ];
    final p = XprsGroupAct.found(
        npub: npub,
        scalar: scalar,
        nick: nick,
        hold: witnesses.toSet().toList());
    if (p == null) return null;
    final g = (p['f'] ?? '').toUpperCase();
    final name = xprsGroupName(nick);
    // A name too long to go beside `hold:` and `lx:` is said whole in an
    // identity of its own, dated after the founding second (10.1).
    final whole = (p['nick'] ?? '') == name
        ? null
        : XprsGroupAct.named(
            group: g,
            npub: npub,
            scalar: scalar,
            nick: name,
            nowMs: (xprsParseTs(p['ts']) ?? 0) + 1000);
    for (final q in [p, ?whole]) {
      // A station never hears itself: our own record takes it now.
      XprsGroups.instance.offerIdentity(q);
      XprsArchive.instance.admit(q, bearer: 'local', own: true);
      unawaited(_air(q));
    }
    return (callsign: g, nick: name);
  }

  static String _hex(List<int> b) =>
      b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

  /// This person, when they are the admin of [group] now: their callsign,
  /// key and npub.
  /// Whether [as] is the admin of [group] now.
  static bool signerAdministers(String group, XprsGroupSigner as) =>
      _asAdmin(group, as: as) != null;

  static XprsGroupSigner? _asAdmin(String group, {XprsGroupSigner? as}) {
    final g = group.trim().replaceFirst('#', '').toUpperCase();
    if (as != null) {
      // The signer is admin when the chain has reached its key.
      final admin = XprsGroups.instance.chainOf(g)?.admin.keyHex;
      final mine = _hex(XprsCrypto.publicKeyXOnly(as.scalar));
      return admin != null && admin.toLowerCase() == mine ? as : null;
    }
    if (!XprsGroups.instance.administers(g)) return null;
    final d = xprsProfileScalar();
    final pub = xprsProfilePubXonly();
    final me = XprsArchive.instance.selfCallsign.trim().toUpperCase();
    if (d == null || pub == null || me.isEmpty) return null;
    return (scalar: d, me: me, npub: NostrCrypto.encodeNpub(_hex(pub)));
  }

  /// Hand [group] on to [to] (XPRS.md 10.6): the admin's handover naming the
  /// newest link of the chain. [to] becomes admin when they accept.
  static XprsGroupOpResult handOver(String group, String to) {
    final g = group.trim().replaceFirst('#', '').toUpperCase();
    final a = _asAdmin(g);
    final chain = XprsGroups.instance.chainOf(g);
    if (a == null || chain == null) {
      return XprsGroupOpResult.failed('only the admin of $g can do that');
    }
    return _finish(XprsGroupAct.handover(
        group: g,
        signer: a.me,
        to: to,
        link: chain.admin.id,
        scalar: a.scalar));
  }

  /// Take [group] on (XPRS.md 10.6): this person accepting the handover
  /// that names them.
  static XprsGroupOpResult takeOver(String group) {
    final g = group.trim().replaceFirst('#', '').toUpperCase();
    final me = XprsArchive.instance.selfCallsign.trim().toUpperCase();
    final h = XprsGroups.instance.chainOf(g)?.pending;
    if (h == null || h.to != NostrCrypto.bareCallsign(me)) {
      return const XprsGroupOpResult.failed('no handover names you');
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    return _selfAct((scalar) => XprsGroupAct.accept(
        group: g,
        member: me,
        grantId: h.id,
        scalar: scalar,
        role: 'admin',
        nowMs: h.ts > now ? h.ts : now));
  }

  /// A folder inside [parent]: a subgroup (10.2). "A subgroup is not a new
  /// kind of thing": its own founding, its own `X5` callsign, its own roster,
  /// and a `grant:<X5> role:sub` signed by the parent's admin that lists it.
  /// The admin founds the folder and stays its admin, which is 10.2's
  /// "ordinary case"; it names the parent's chosen archivers.
  ///
  /// Null when we do not administer [parent], when the parent already sits
  /// at the fifth level (10.2: a deeper listing is ignored by every client,
  /// so minting one would make a folder nobody can see), or when nothing
  /// could be minted. Membership does not travel down: who is offered a
  /// place in the folder is the caller's to say, with [grant].
  static ({String callsign, String nick})? createFolder(
      String parent,
      {String nick = '', XprsGroupSigner? as}) {
    final p = parent.trim().replaceFirst('#', '').toUpperCase();
    if (_asAdmin(p, as: as) == null) return null;
    if (XprsGroups.depthIn(XprsGroups.instance.parents(), p) >=
        XprsGroups.maxDepth) {
      return null;
    }
    final g = create(nick: nick, hold: XprsGroups.instance.holdOf(p), as: as);
    if (g == null) return null;
    final listed = grant(p, [g.callsign], role: 'sub', as: as);
    if (!listed.ok) {
      // A folder no parent lists is a stray group under a name nobody chose.
      forget(g.callsign);
      return null;
    }
    return g;
  }

  /// Now, but in a later second than anything [g]'s identity said: of two
  /// in one second a reader keeps the first (a topic renamed and given an
  /// icon together lost the icon), and one in the founding's second derives
  /// the callsign too and would be taken for a second founding (10.1).
  static String _afterLast(String g) =>
      xprsNowTs(max(DateTime.now().millisecondsSinceEpoch,
          XprsGroups.instance.identityAt(g) + 1000));

  /// A group's name, changed by its admin: the `nick:` of the group's
  /// `t:identity` (6.3.2, 10.1), signed with the admin's own key, which `k:`
  /// names. A folder is a group (10.2), so this renames a folder too.
  ///
  /// The picture goes out with it, as the name goes out with the picture
  /// ([setPicture]): a decoration states every field it has.
  static XprsGroupOpResult rename(String group, String nick,
      {XprsGroupSigner? as}) {
    final g = group.trim().replaceFirst('#', '').toUpperCase();
    final a = _asAdmin(g, as: as);
    if (a == null) {
      return XprsGroupOpResult.failed('only the admin of $g can do that');
    }
    // A group's name is a `name` (4.3, 10.1): words, accents kept.
    final n = xprsGroupName(nick);
    if (n.isEmpty) return const XprsGroupOpResult.failed('a group needs a name');
    final wires = XprsPublisher.composeDecoration(
      call: g,
      nick: n,
      groupName: true,
      fileToken: XprsProfiles.instance.pictureFor(g)?.token ?? '',
      about: '',
      ts: _afterLast(g),
      signingKey: a.scalar,
      key: a.npub,
    );
    if (wires.isEmpty) {
      return const XprsGroupOpResult.failed('the act did not compose or fit');
    }
    final airs = <Future<void>>[];
    for (final w in wires) {
      final p = XprsPacket.parse(w);
      if (p == null) continue;
      XprsGroups.instance.offerIdentity(p);
      XprsProfiles.instance.own(g, p); // a station never hears itself
      airs.add(_air(p));
    }
    unawaited(Future.wait(airs).then((_) => XprsArchive.instance.flushNow()));
    return XprsGroupOpResult.ok(wires.first);
  }

  /// Another identity of [group] (6.3.3 applied to the group, 10.1): the
  /// identities of kind [idtype] are [values] (empty withdraws the kind),
  /// for example the Telegram group it is (`telegram`, `TG1234567890H`).
  /// Signed by the admin with their own key, `k:` naming it.
  static XprsGroupOpResult stateIdentity(
      String group, String idtype, List<String> values,
      {XprsGroupSigner? as}) {
    final g = group.trim().replaceFirst('#', '').toUpperCase();
    final a = _asAdmin(g, as: as);
    if (a == null) {
      return XprsGroupOpResult.failed('only the admin of $g can do that');
    }
    final w = XprsPublisher.composeIdentityStatement(
      call: g,
      idtype: idtype,
      values: values,
      ts: xprsNowTs(),
      signingKey: a.scalar,
      key: a.npub,
    );
    final p = w == null ? null : XprsPacket.parse(w);
    if (p == null) {
      return const XprsGroupOpResult.failed('the act did not compose or fit');
    }
    XprsGroups.instance.offerIdentity(p);
    XprsProfiles.instance.own(g, p); // a station never hears itself
    unawaited(_air(p).then((_) => XprsArchive.instance.flushNow()));
    return XprsGroupOpResult.ok(w!);
  }

  /// A group's picture (6.3.2 applied to the group's `t:identity`, 10.1).
  /// [token] is `file:<sha>.<ext>` of a thumbnail already in the media
  /// archive, or empty to take the picture back with `file:-`. Signed by the
  /// admin with their own key, so only the admin can say it.
  ///
  /// The name goes out with it every time: a decoration states every field
  /// it has (6.3.2), so a picture announced without the name would read as
  /// the name being cleared.
  static XprsGroupOpResult setPicture(String group, String token,
      {XprsGroupSigner? as}) {
    final g = group.trim().replaceFirst('#', '').toUpperCase();
    final a = _asAdmin(g, as: as);
    if (a == null) {
      return XprsGroupOpResult.failed('only the admin of $g can do that');
    }
    final t = token.trim();
    if (t.isNotEmpty) {
      final ref = MediaRef.parse(t);
      final meta = ref == null
          ? null
          : MediaFetch.instance.archive?.call()?.getMeta(ref.sha256);
      // performance.md 8.17: a picture is at most 8 KiB, so the packet lane
      // carries it across a public hub. A reference to anything larger would
      // ask every member to fetch it.
      if (meta == null || meta.size > kAvatarMaxBytes) {
        return const XprsGroupOpResult.failed('not a picture this station holds');
      }
    }
    final wires = XprsPublisher.composeDecoration(
      call: g,
      // The name its admin gave it last, though no witness recorded it yet
      // (10.6.1): [nickOf] would say the one before, and take the name back.
      nick: XprsProfiles.instance.nickFor(g) ??
          XprsGroups.instance.nickOf(g),
      groupName: true,
      fileToken: t,
      about: '',
      ts: _afterLast(g),
      signingKey: a.scalar,
      key: a.npub,
    );
    if (wires.isEmpty) {
      return const XprsGroupOpResult.failed('the act did not compose or fit');
    }
    final airs = <Future<void>>[];
    for (final w in wires) {
      final p = XprsPacket.parse(w);
      if (p == null) continue;
      // Our own screens see it now: a station never hears itself.
      XprsGroups.instance.offerIdentity(p);
      XprsProfiles.instance.own(g, p);
      airs.add(_air(p));
    }
    // The archive is where the picture is read back from after a restart,
    // and it writes every 20 s. Flushing on an act somebody just tapped is
    // performance.md 8.12's rule: measured here, a restart inside that
    // window came back without the picture.
    unawaited(Future.wait(airs).then((_) => XprsArchive.instance.flushNow()));
    return XprsGroupOpResult.ok(wires.first);
  }

  /// An act about somebody (10.3): grant, or revoke. Signed by the admin, or
  /// by a moderator for what a moderator may do, each with their own key.
  static XprsGroupOpResult grant(String group, List<String> calls,
      {String role = '', String until = '', XprsGroupSigner? as}) {
    // 10.3: a moderator grants membership with their own key (accepting
    // somebody who asked to join); appointing is the admin's alone.
    final mod = as == null ? _asModerator(group) : null;
    if (mod != null && role != 'mod' && role != 'sub') {
      return _finish(XprsGroupAct.grant(
          group: group,
          callsigns: calls,
          scalar: mod.scalar,
          role: role,
          until: until,
          signer: mod.me));
    }
    return _adminAct(
        group,
        (scalar, me) => XprsGroupAct.grant(
            group: group,
            callsigns: calls,
            scalar: scalar,
            signer: me,
            role: role,
            until: until),
        as: as);
  }

  static XprsGroupOpResult revoke(String group, List<String> calls,
      {String until = '', String since = '', XprsGroupSigner? as}) {
    // A moderator revokes with their own key (10.3); `since:` voids a
    // moderator's record and is the admin's alone.
    final mod = as == null ? _asModerator(group) : null;
    if (mod != null && since.isEmpty) {
      return _finish(XprsGroupAct.revoke(
          group: group,
          callsigns: calls,
          scalar: mod.scalar,
          until: until,
          signer: mod.me));
    }
    return _adminAct(
        group,
        (scalar, me) => XprsGroupAct.revoke(
            group: group,
            callsigns: calls,
            scalar: scalar,
            signer: me,
            until: until,
            since: since),
        as: as);
  }

  /// Close [group] to new posts, or open it again (XPRS.md 10.4.2), signed
  /// by the admin or a moderator with their own key.
  static XprsGroupOpResult setClosed(String group, bool closed) {
    final mod = _asModerator(group);
    if (mod != null) {
      return _finish(XprsGroupAct.state(
          group: group, closed: closed, scalar: mod.scalar, signer: mod.me));
    }
    return _adminAct(
        group,
        (scalar, me) => XprsGroupAct.state(
            group: group, closed: closed, scalar: scalar, signer: me));
  }

  /// This station acting as a MODERATOR of [group] -- not its admin, and
  /// only while its role is `mod` now.
  static ({BigInt scalar, String me})? _asModerator(String group) {
    final g = group.trim().replaceFirst('#', '').toUpperCase();
    if (XprsGroups.instance.administers(g)) return null;
    final me = XprsArchive.instance.selfCallsign.trim().toUpperCase();
    if (me.isEmpty || XprsGroups.instance.rosterOf(g).roles[me] != XprsRole.mod) {
      return null;
    }
    final d = xprsProfileScalar();
    return d == null ? null : (scalar: d, me: me);
  }

  /// A moderator's or the admin's act on somebody else's publication (XPRS.md
  /// 10.4.1): [edit] replaces its text, [remove] destroys it.
  ///
  /// Signed by this person with their own key, as the admin or as a
  /// moderator. Anybody else is refused here as every receiver would refuse
  /// it. Whether the act
  /// BINDS the publication's author is the receivers' judgement, made against
  /// the author's role at the act's `ts:`.
  static XprsGroupOpResult moderate(String group, String messageId,
      {String? edit}) {
    final g = group.trim().replaceFirst('#', '').toUpperCase();
    final me = XprsArchive.instance.selfCallsign.trim().toUpperCase();
    final role = XprsGroups.instance.rosterOf(g).roles[me];
    if (!XprsGroups.instance.administers(g) && role != XprsRole.mod) {
      return XprsGroupOpResult.failed(
          'only a moderator or the admin of $g can do that');
    }
    final scalar = xprsProfileScalar();
    final signer = me;
    if (scalar == null) return const XprsGroupOpResult.failed('no profile open');
    final p = edit == null
        ? XprsGroupAct.moderateRemove(
            group: g, messageId: messageId, scalar: scalar, signer: signer)
        : XprsGroupAct.moderateEdit(
            group: g,
            messageId: messageId,
            text: edit,
            scalar: scalar,
            signer: signer);
    return _finish(p);
  }

  /// The member's own half (26.3.1), signed with the PROFILE key — the person
  /// speaking for themselves, not the group speaking about them.
  ///
  /// [grantId] is the section 5 identifier of the offer being accepted. It is
  /// required: consent that names no particular grant is consent to nothing.
  static XprsGroupOpResult accept(String group, String me, String grantId,
      {String role = 'member'}) {
    if (grantId.isEmpty) {
      return const XprsGroupOpResult.failed('no offer to accept');
    }
    // A new member's room is empty until what was said arrives: asked now.
    XprsCatchup.instance.askNow(group);
    // Never dated before the offer it answers: a clock a second ahead of the
    // admin's, and an acceptance made the moment the grant arrived (a request
    // answered, 10.3), dated it before the grant, and every roster dropped it
    // as an answer to nothing (26.4; TANK2, 2026-12-14).
    final now = DateTime.now().millisecondsSinceEpoch;
    final offered = XprsGroups.instance
            .rosterOf(group)
            .offerTs[me.trim().toUpperCase().split('-').first] ??
        0;
    return _selfAct(
        (scalar) => XprsGroupAct.accept(
            group: group,
            member: me,
            grantId: grantId,
            scalar: scalar,
            role: role,
            nowMs: offered > now ? offered : now));
  }

  static XprsGroupOpResult leave(String group, String me) => _selfAct(
      (scalar) => XprsGroupAct.leave(group: group, member: me, scalar: scalar));

  /// Forget a group entirely: its record and its archived acts.
  ///
  /// This is local and it is not a deletion. Section 10 has no packet for
  /// "this group is over" and could not honour one — the record is signed and
  /// held by whoever heard it, which is the point.
  ///
  /// The archive goes too. The roster is replayed from those rows at startup,
  /// so a group forgotten in memory alone reappears on the next launch, which
  /// reads as the delete not having worked.
  static void forget(String group) {
    final g = group.trim().toUpperCase();
    XprsGroups.instance.forget(g);
    XprsArchive.instance.forgetGroup(g);
    XprsGroupKeys.instance.forget(g);
  }

  static XprsGroupOpResult _adminAct(
      String group, XprsPacket? Function(BigInt scalar, String me) compose,
      {XprsGroupSigner? as}) {
    final a = _asAdmin(group, as: as);
    if (a == null) {
      return XprsGroupOpResult.failed('only the admin of $group can do that');
    }
    return _finish(compose(a.scalar, a.me));
  }

  static XprsGroupOpResult _selfAct(
      XprsPacket? Function(BigInt scalar) compose) {
    final d = xprsProfileScalar();
    if (d == null) return const XprsGroupOpResult.failed('no profile open');
    return _finish(compose(d));
  }

  static XprsGroupOpResult _finish(XprsPacket? p) {
    if (p == null) {
      return const XprsGroupOpResult.failed('the act did not compose or fit');
    }
    // Our own roster moves NOW. Waiting for the funnel would mean waiting for
    // a packet that is never coming back.
    XprsGroups.instance.offer(p);
    unawaited(_air(p));
    return XprsGroupOpResult.ok(p.encode());
  }

  static Future<void> _air(XprsPacket p) =>
      XprsPublisher.instance.publishWire(p.encode(), verbatim: true);
}
