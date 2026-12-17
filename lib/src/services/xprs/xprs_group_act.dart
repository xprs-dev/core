/*
 * Composing the packets a group signs (docs/XPRS.md section 26).
 *
 * Pure builders: they take the signer's private scalar and hand back a signed
 * packet. Nothing here airs anything or touches a store, so the composition
 * rules -- which are protocol -- can be tested without a node.
 *
 * A group has no key (XPRS.md 10.1): every act is signed by a person, the
 * admin or a moderator, with their own key and `f:` their own callsign. The
 * group's identity packets carry the signer's key in `k:`.
 */
import 'xprs_group_chain.dart';
import 'xprs_groups.dart';
import 'xprs_packet.dart';
import 'xprs_sig.dart';
import 'xprs_vocab.dart';

class XprsGroupAct {
  /// This device's own LXMF delivery address, set by RnsService. A group's
  /// identity signed by its admin here says that the admin is written to
  /// there (`lx:`, the field a beacon uses for the same thing): any station
  /// can then address the GROUP -- a request to join (10.3) reaches its
  /// admin -- without knowing its roster.
  static String? Function()? ownLx;

  static List<String> _holdList(List<String> hold, String group) => <String>{
        for (final c in hold)
          if (c.trim().isNotEmpty && c.trim().toUpperCase() != group)
            c.trim().toUpperCase(),
      }.take(4).toList();

  /// A group founded (XPRS.md 10.1): its first `t:identity`, signed by the
  /// founder with their own key [npub]/[scalar], naming it and its chosen
  /// archivers [hold]. The `X5` is derived from `k:` and `ts:`, so the
  /// caller learns it from the packet's `f:`. [length]: how many characters
  /// after the prefix (section 3; four by default).
  static XprsPacket? found({
    required String npub,
    required BigInt scalar,
    required List<String> hold,
    String nick = '',
    int length = 4,
    int? nowMs,
  }) {
    if (!npub.startsWith('npub1')) return null;
    // Two groups founded by one key in one second would derive one callsign:
    // the next free second is taken instead (a few at most).
    var at = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    var ts = xprsNowTs(at);
    var g = xprsFoundedCall(npub, ts, length: length);
    for (var i = 0; i < 60 && XprsGroups.instance.foundingOf(g) != null; i++) {
      at += 1000;
      ts = xprsNowTs(at);
      g = xprsFoundedCall(npub, ts, length: length);
    }
    final h = _holdList(hold, g);
    final lx = (ownLx?.call() ?? '').trim().toLowerCase();
    final p = XprsPacket.of({
      't': 'identity', 'f': g, 'ts': ts, 'k': npub,
      'nick': _nick(nick), 'hold': h.isEmpty ? null : h.join(','),
      'lx': lx.length == 32 ? lx : null,
    });
    if (!p.fits) return null;
    return xprsSign(p, scalar);
  }

  /// A later identity of the group, signed by its admin with their own key
  /// (10.1): its name, its chosen archivers and where its admin is written
  /// to now. Null when it does not compose.
  static XprsPacket? identity({
    required String group,
    required String npub,
    required BigInt scalar,
    String nick = '',
    List<String> hold = const [],
    int? nowMs,
  }) {
    final g = group.trim().toUpperCase();
    if (g.isEmpty || !npub.startsWith('npub1')) return null;
    final n = _nick(nick);
    final h = _holdList(hold, g);
    final lx = (ownLx?.call() ?? '').trim().toLowerCase();
    final p = XprsPacket.of({
      't': 'identity', 'f': g, 'ts': xprsNowTs(nowMs), 'k': npub,
      'nick': n, 'hold': h.isEmpty ? null : h.join(','),
      'lx': lx.length == 32 ? lx : null,
    });
    if (!p.fits) return null;
    return xprsSign(p, scalar);
  }

  /// Handing the group on (10.6): `grant:<next> role:admin r:<newest link>`,
  /// signed by the admin. The person named becomes admin when they accept
  /// (`accept:admin`, [accept] with role `admin`).
  static XprsPacket? handover({
    required String group,
    required String signer,
    required String to,
    required String link,
    required BigInt scalar,
    int? nowMs,
  }) {
    final g = group.trim().toUpperCase();
    final n = to.trim().toUpperCase();
    if (g.isEmpty || n.isEmpty || link.trim().isEmpty) return null;
    final p = _moderate(signer, g, nowMs,
        {'r': link.trim(), 'grant': n, 'role': 'admin'});
    if (!p.fits) return null;
    return xprsSign(p, scalar);
  }

  /// `grant:` -- admit members, appoint a moderator, or list a subgroup.
  ///
  /// One packet takes a LIST, "so admitting a dozen people is one packet rather
  /// than a dozen" (26.3). `role:mod` makes a moderator, `role:sub` lists a
  /// subgroup (26.2), and neither makes the ordinary case cost anything.
  ///
  /// Signed by the admin, or by a moderator for membership (10.3), each with
  /// their own key: [signer] is their callsign and [scalar] their key.
  static XprsPacket? grant({
    required String group,
    required List<String> callsigns,
    required BigInt scalar,
    required String signer,
    String role = '',
    String? until,
    int? nowMs,
  }) =>
      _act(
        group: group,
        signer: signer,
        scalar: scalar,
        verb: 'grant',
        callsigns: callsigns,
        role: role,
        until: until,
        nowMs: nowMs,
      );

  /// `revoke:` -- remove somebody, or suspend them with `until:`.
  ///
  /// "A suspension is a revocation with an end." `since:` is the admin voiding
  /// a moderator's whole record from that moment (26.4), which is why it costs
  /// one packet rather than one per act to undo a compromised key.
  ///
  /// [signer] may be a moderator: their act "looks the same but is signed by
  /// them", and the scalar passed must match.
  static XprsPacket? revoke({
    required String group,
    required List<String> callsigns,
    required BigInt scalar,
    required String signer,
    String? until,
    String? since,
    int? nowMs,
  }) =>
      _act(
        group: group,
        signer: signer,
        scalar: scalar,
        verb: 'revoke',
        callsigns: callsigns,
        until: until,
        since: since,
        nowMs: nowMs,
      );

  /// The member consenting (26.3.1), signed by THEM.
  ///
  /// `r:` names the grant being accepted, so the acceptance is evidence of a
  /// specific offer rather than a floating assertion -- and a grant that was
  /// withdrawn cannot be accepted after the fact.
  static XprsPacket? accept({
    required String group,
    required String member,
    required String grantId,
    required BigInt scalar,
    String role = 'member',
    int? nowMs,
  }) {
    final g = group.trim().toUpperCase();
    final m = member.trim().toUpperCase();
    final r = grantId.trim();
    if (g.isEmpty || m.isEmpty || r.isEmpty) return null;
    final r0 = role.trim().toLowerCase();
    final word = r0 == 'mod' || r0 == 'admin' ? r0 : 'member';
    final p = XprsPacket.of({
      't': 'moderate', 'f': m, 'd': g, 'ts': xprsNowTs(nowMs), 'r': r,
      'accept': word,
    });
    return xprsSign(p, scalar);
  }

  /// The member going (26.3.1), signed by them. No `r:` -- leaving is theirs
  /// alone and needs nobody's agreement. What it leaves behind is a signed
  /// record that they went, rather than a silence somebody could explain any
  /// way they liked.
  static XprsPacket? leave({
    required String group,
    required String member,
    required BigInt scalar,
    int? nowMs,
  }) {
    final g = group.trim().toUpperCase();
    final m = member.trim().toUpperCase();
    if (g.isEmpty || m.isEmpty) return null;
    final p = XprsPacket.of({
      't': 'moderate', 'f': m, 'd': g, 'ts': xprsNowTs(nowMs),
      'leave': 'group',
    });
    return xprsSign(p, scalar);
  }

  /// `r:<id> hide:message` -- "asks clients not to display the packet named in
  /// `r:`; it cannot unsend anything, because nothing on a radio can" (26.3).
  /// A moderator may do this, so [signer] and [scalar] may be theirs.
  static XprsPacket? hide({
    required String group,
    required String messageId,
    required BigInt scalar,
    required String signer,
    int? nowMs,
  }) {
    final g = group.trim().toUpperCase();
    final id = messageId.trim();
    if (g.isEmpty || id.isEmpty) return null;
    final p = _moderate(signer, g, nowMs, {'r': id, 'hide': 'message'});
    return xprsSign(p, scalar);
  }

  /// The group closed to new posts, or opened again (XPRS.md 10.4.2):
  /// `state:closed` / `state:open`, signed by the group (its admin) or by a
  /// moderator as themselves ([signer]).
  static XprsPacket? state({
    required String group,
    required bool closed,
    required BigInt scalar,
    required String signer,
    int? nowMs,
  }) {
    final g = group.trim().toUpperCase();
    if (g.isEmpty) return null;
    final p = _moderate(
        signer, g, nowMs, {'state': closed ? 'closed' : 'open'});
    return xprsSign(p, scalar);
  }

  /// A moderator's (or the admin's) replacement of somebody's publication
  /// (XPRS.md 10.4.1): `edit:<id> m:<text>` under `t:moderate`, so the packet
  /// can never be taken for the author's own. [messageId] is the ORIGINAL's §5
  /// identifier. Null when it does not fit one packet: a moderation edit
  /// carries only words and is not split.
  static XprsPacket? moderateEdit({
    required String group,
    required String messageId,
    required String text,
    required BigInt scalar,
    required String signer,
    int? nowMs,
  }) {
    final g = group.trim().toUpperCase();
    final id = messageId.trim().toLowerCase();
    if (g.isEmpty || id.isEmpty || text.trim().isEmpty) return null;
    final p = _moderate(signer, g, nowMs, {'edit': id, 'm': text});
    final signed = xprsSign(p, scalar);
    return signed.fits ? signed : null;
  }

  /// A moderator's removal (XPRS.md 10.4.1): `r:<id> remove:message`. It asks
  /// every holder to destroy the text of every version, and nobody can undo it.
  static XprsPacket? moderateRemove({
    required String group,
    required String messageId,
    required BigInt scalar,
    required String signer,
    int? nowMs,
  }) {
    final g = group.trim().toUpperCase();
    final id = messageId.trim().toLowerCase();
    if (g.isEmpty || id.isEmpty) return null;
    final p = _moderate(signer, g, nowMs, {'r': id, 'remove': 'message'});
    return xprsSign(p, scalar);
  }

  static XprsPacket? _act({
    required String group,
    required String signer,
    required BigInt scalar,
    required String verb,
    required List<String> callsigns,
    String role = '',
    String? until,
    String? since,
    int? nowMs,
  }) {
    final g = group.trim().toUpperCase();
    final calls = callsigns
        .map((c) => c.trim().toUpperCase())
        .where((c) => c.isNotEmpty)
        .toSet()
        .toList();
    if (g.isEmpty || calls.isEmpty) return null;

    final p = _moderate(signer, g, nowMs, {
      verb: calls.join(','),
      'role': role,
      'until': until,
      'since': since,
    });
    // A roster act that does not fit is not sent short: the callsign list is
    // the payload, and a truncated list is a different act. The caller splits.
    if (!p.fits) return null;
    return xprsSign(p, scalar);
  }

  /// `t:moderate f:<signer> d:<group> ts:` and then [rest], in its order.
  static XprsPacket _moderate(
          String signer, String g, int? nowMs, Map<String, String?> rest) =>
      XprsPacket.of({
        't': 'moderate',
        'f': signer.trim().toUpperCase(),
        'd': g,
        'ts': xprsNowTs(nowMs),
        ...rest,
      });

  /// `nick:` is a `nick` (section 4.3): no spaces, and short enough to leave
  /// room for the signature. A group's name is typed as words ("Book club"),
  /// so a space travels as `_` and [xprsGroupNickShown] reads it back (10.1);
  /// `-` stays a dash, as in `lisboa-net`.
  static String _nick(String v) {
    final s = v.trim().replaceAll(RegExp(r'\s+'), '_');
    return s.length > 24 ? s.substring(0, 24) : s;
  }
}

/// A group's `nick:` as people read it: `_` is the space its admin typed
/// (XPRS.md 10.1). Only for a group's name -- a person's nick is shown as sent.
String xprsGroupNickShown(String wire) => wire.replaceAll('_', ' ').trim();
