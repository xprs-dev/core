/*
 * What a wapp is told when it asks about XPRS (hal_xprs_history,
 * hal_xprs_groups, hal_xprs_group_roster, hal_xprs_group_moderation): one set
 * of answers for every host that runs wapps -- the app on its screens, a
 * server in a terminal -- each naming who is asking.
 */
import 'dart:async';
import 'dart:convert';

import 'package:reticulum/reticulum.dart' show NostrCrypto;

import '../wapps/wapp_groups_order.dart';
import '../people/xprs_people.dart';
import '../receive/core_state.dart';
import '../receive/wapp_delivery.dart';
import 'xprs_archive.dart';
import 'xprs_copies.dart';
import 'xprs_group_index.dart' show xprsIsOpenGroupName;
import 'xprs_group_read.dart';
import 'xprs_groups.dart';
import 'xprs_open_group_mods.dart';
import 'xprs_origin.dart';
import 'xprs_packet.dart';
import 'xprs_presence.dart';
import 'xprs_profiles.dart';
import 'xprs_public_moderators.dart';
import 'xprs_vocab.dart';

/// What `hal_xprs_history` was asked, read once.
class XprsHistoryAsk {
  int? sinceMs, untilMs;
  String? only, from, room, id;
  XprsKind? kind;
  bool badKind = false;
  List<String>? types, to;
  int limit = 200;

  /// Only what was filed after this place ([XprsArchive.filedSince]); -1 asks
  /// where the archive ends now.
  int? after;

  /// The person is looking: ask the archives for what is new, too.
  bool ask = false;

  XprsHistoryAsk.parse(String json) {
    try {
      final q = jsonDecode(json) as Map<String, dynamic>;
      // One packet by its section 5 identifier: the primary key, so a
      // message's Info page reads its own row and nothing else.
      final i = q['id'];
      if (i is String && i.isNotEmpty) id = i;
      sinceMs = xprsParseTs(q['since'] as String?);
      untilMs = xprsParseTs(q['until'] as String?);
      only = q['only'] as String?;
      // Exactly one author, and every author of one kind: both on the
      // (fromc, pts) index, so "what did this device say" and "which
      // devices does the archive know" are not a scan of the spool.
      from = q['from'] as String?;
      final k = q['kind'];
      if (k is String && k.isNotEmpty) {
        kind = xprsKindFromWord(k);
        badKind = kind == null;
      }
      final t = q['types'];
      if (t is List) types = t.map((e) => e.toString()).toList();
      // Destination list, "" meaning undirected -- so a room asks for the
      // rows it can render instead of sieving the newest N and losing the
      // window to custody re-airs (see XprsArchive.query).
      final d = q['to'];
      if (d is List) to = d.map((e) => e.toString()).toList();
      // One chat room (9.11.1), by the scope its author wrote: a room
      // asks for its own conversation, so a busy Regional cannot fill
      // the window and leave Local looking empty.
      final sc = q['scope'];
      if (sc is String && sc.isNotEmpty) room = sc;
      limit = (q['limit'] as num?)?.toInt() ?? 200;
      after = (q['after'] as num?)?.toInt();
      ask = q['ask'] == true;
    } catch (_) {}
    limit = limit.clamp(1, 200);
  }

  /// The one station whose words are asked for, or '': the cue to fetch what
  /// the archives hold of it (12.6, XprsFetch). A lookup by identifier is a
  /// question about one row already held, never a cue.
  String get about {
    final c = (from ?? only ?? '').trim();
    return id == null &&
            !badKind &&
            (types == null || types!.contains('message')) &&
            xprsAddressesStation(c)
        ? c
        : '';
  }

  /// [reader]: only what may be offered to them (12.1); null is the owner.
  List<Map<String, dynamic>> rows({String? reader}) => badKind
      ? const []
      : XprsArchive.instance.query(
          sinceMs: sinceMs,
          untilMs: untilMs,
          only: only,
          types: types,
          to: to,
          from: from,
          fromKind: kind,
          room: room,
          id: id,
          mailFor: reader,
          limit: limit);
}

/// What a wapp on a person's own device is answered: its rows, and for an ask
/// with `after` a last element `{"next":N,"more":bool,"reset":bool}`, the
/// place to ask from next time. A host that does not know `after` answers the
/// newest rows without it.
List<Map<String, dynamic>> xprsWappAnswer(XprsHistoryAsk q) {
  final after = q.after;
  if (after == null) return xprsWappRows(q.rows());
  final got = XprsArchive.instance
      // A wapp is answered on the thread that draws: three asks of two
      // thousand rows held a phone for 202 ms (TANK2). It asks on while there
      // is `more`.
      .filedSince(after, types: q.types, limit: q.limit, walk: 500);
  return [
    ...xprsWappRows(got.rows),
    {'next': got.next, 'more': got.more, 'reset': got.reset},
  ];
}

/// Archive rows as a wapp reads them: one copy of each message, the packet
/// parsed (XPRS.md 4.10), never the wire.
///
/// `own` in the archive is what this station said or carried. For words of
/// another network (unsigned, 9.11.5) a wapp is told whose they are instead:
/// the reader's when [ownForeign] says their account wrote them (the person
/// of this device by default, `WappDelivery.isOwnForeign`), nobody's
/// otherwise. A station that carried a group in (a gateway bot) was shown
/// everybody's words as its own, and a person's own words from that network
/// read back as somebody else's.
List<Map<String, dynamic>> xprsWappRows(Iterable<Map<String, dynamic>> rows,
        {bool Function(String foreign)? ownForeign}) =>
    [
      for (final r in xprsOneCopyEach(rows.toList()))
        if (XprsPacket.parse('${r['wire'] ?? ''}') case final p)
          {
            for (final e in r.entries)
              if (e.key != 'wire') e.key: e.value,
            if (p != null && XprsOrigin.of(p).isForeign)
              'own': (ownForeign ?? WappDelivery.isOwnForeign)(p['f'] ?? ''),
            if (p != null) ...WappDelivery.carriedFields(p),
            'packet': p?.toJson() ?? const <String, String>{},
          }
    ];

/// The newest [max] acts of moderation a wapp applies to group [g]; `*` is
/// the public rooms (10.10.3), a name an open group (10.10.4).
List<Map<String, Object>> xprsWappModeration(String g, {int max = 150}) {
  final removed = g == '*'
      ? XprsPublicModerators.instance.removed
      : xprsIsOpenGroupName(g)
          ? XprsOpenGroupMods.instance.rosterOf(g).removed
          : null;
  if (removed != null) {
    // Removal only, so every row is one; the newest fit the wapp's buffer.
    final ids = removed.toList();
    return [
      for (final t in ids.sublist(ids.length > max ? ids.length - max : 0))
        {
          'id': '*$t', 'kind': 'remove', 'target': t, 'signer': '', //
          'srole': 'mod', 'ts': 0, 'text': '',
        },
    ];
  }
  return [
    for (final a in XprsGroups.instance.moderationOf(g))
      {
        'id': a.id,
        'kind': a.kind,
        'target': a.target,
        'signer': a.signer,
        'srole': a.signerRole == XprsRole.admin ? 'admin' : 'mod',
        'ts': a.tsMs ~/ 1000,
        'text': a.text,
      },
  ];
}

/// Who is in group [g], as [me] is shown it. [admin]: [me] runs it.
List<Map<String, String>> xprsWappRoster(String g,
    {required String me, required bool admin}) {
  if (xprsIsOpenGroupName(g)) {
    // An open group (XPRS.md 10.10.4) has no members, only the moderators
    // its record names, each with who appointed them (`*` for a moderator of
    // the public rooms): what a dismissal takes with it is read from `by`.
    return [
      for (final e in XprsOpenGroupMods.instance.rosterOf(g).mods.entries)
        {'call': e.key, 'role': 'mod', 'state': 'member', 'by': e.value},
    ];
  }
  final r = XprsGroups.instance.rosterOf(g,
      haveKey: XprsGroups.instance.keyResolver?.call(g) != null);
  final out = <Map<String, String>>[];
  for (final e in r.roles.entries) {
    if (e.key == g) continue; // the group is its own admin (26.1)
    if (e.value == XprsRole.member ||
        e.value == XprsRole.mod ||
        e.value == XprsRole.admin) {
      out.add({
        'call': e.key,
        'role': e.value.name,
        'state': 'member',
        // Asked to moderate and not yet answered (10.3).
        if (r.offerRoles[e.key] == XprsRole.mod) 'offer': 'mod',
      });
    }
  }
  // The admin is whoever the chain of handovers names now (10.6).
  if (admin && me.isNotEmpty) {
    out.removeWhere((m) => m['call'] == me);
    out.insert(0, {'call': me, 'role': 'admin', 'state': 'member'});
  }
  for (final k in r.offers.keys) {
    if (!out.any((m) => m['call'] == k)) {
      out.add({'call': k, 'role': 'invited', 'state': 'invited'});
    }
  }
  // The name each person gave themselves (their verified t:identity), so the
  // panel reads "Bea (X13SUZ)". One keyed read per callsign, cached after; a
  // very large roster stays callsign-only.
  if (out.length <= 300) {
    for (final m in out) {
      final n = XprsProfiles.instance.nickFor(m['call']!);
      if (n != null && n.isNotEmpty) m['nick'] = n;
    }
  }
  return out;
}

/// The closed groups [me] may know of (hal_xprs_groups), theirs first.
/// [mine]: the ones [me] runs, with their names. [followed]: read by name.
/// [only]: when given, no other group is listed.
List<Map<String, dynamic>> xprsWappGroups({
  required String me,
  required Map<String, String> mine,
  required Set<String> followed,
  bool Function(String call)? only,
}) {
  final groups = XprsGroups.instance;
  // Folders (26.2): the group each one is listed under, decided once in the
  // core so every wapp draws the same tree. A folder is listed from the
  // moment its group lists it: its own founding may still be on its way
  // (Embaixada drew 7 of 22, 2026-12-23).
  final tree = groups.parents();
  final calls = <String>{
    ...mine.keys,
    ...groups.known,
    ...tree.keys,
    // And the closed groups only READ here (followed by name, 10.7.1).
    for (final f in followed)
      if (f.startsWith('X5')) f,
  };
  if (only != null) calls.removeWhere((c) => !only(c));
  final out = <Map<String, dynamic>>[];
  for (final c in wappGroupsOursFirst(calls,
      admin: mine.containsKey,
      ours: (c) {
        final r = groups.rosterOf(c);
        return (r.roles[me] ?? XprsRole.none) != XprsRole.none ||
            r.offers.containsKey(me);
      },
      followed: followed.contains,
      parentOf: (c) => tree[c])) {
    final r = groups.rosterOf(c, haveKey: groups.keyResolver?.call(c) != null);
    // The admin is the person the chain of handovers names now (XPRS.md
    // 10.6); `mine` is that answer for this person.
    final held = r.roles[me] ?? XprsRole.none;
    final holds = held == XprsRole.member || held == XprsRole.mod;
    // A member offered the moderator role stays a member while the offer
    // waits (10.3); `offer` says what they are being asked.
    final role = mine.containsKey(c)
        ? XprsRole.admin
        : r.offers.containsKey(me) && !holds
            ? XprsRole.invited
            : held;
    out.add({
      'call': c,
      'nick': (mine[c]?.isNotEmpty ?? false) ? mine[c]! : xprsWappGroupNick(c),
      'role': role.name,
      'admin': mine.containsKey(c),
      'members': r.roles.entries
          .where((e) =>
              e.key != c &&
              (e.value == XprsRole.member ||
                  e.value == XprsRole.mod ||
                  e.value == XprsRole.admin))
          .length,
      'candidates': r.offers.length,
      'verified': r.verified,
      // 10.7.1: anyone reads a public group; a private one is sealed.
      'public': XprsGroupRead.instance.isPublic(c),
      // 10.4.2: closed to new posts (its admin and moderators still post).
      if (r.closed) 'closed': true,
      if (holds && r.offerRoles[me] == XprsRole.mod) 'offer': 'mod',
      // Who runs it (10.6), and a handover waiting: to the admin, whom it
      // names; to the one named, an offer to take it over.
      if (r.admin.isNotEmpty) 'adminCall': r.admin,
      if (r.handover != null && mine.containsKey(c)) 'handover': r.handover!.to,
      if (r.handover?.to == NostrCrypto.bareCallsign(me)) 'offer': 'admin',
      if (tree[c] != null) 'parent': tree[c],
      // The Telegram group it is, as its admin stated (6.3.3, 10.1).
      'telegram': ?XprsPeople.instance.valuesOf(c, XprsIdType.telegram).firstOrNull,
    });
  }
  return out;
}

// A group's readable name travels in its own `t:identity` (`nick:`), so a
// MEMBER can know it. Latched, because the answer stops changing: an identity
// is re-announced every half hour and collapses to one row per callsign. A
// miss is remembered too, with a retry window -- otherwise a group whose
// announcement has not arrived is re-queried on every ask for the life of the
// process, which is the shape docs/performance.md 3.2 calls "work redone
// forever".
final Map<String, ({String nick, int retryAtMs})> _nicks = {};

String xprsWappGroupNick(String call) {
  // The chain's name is in memory and follows a rename; only the archive
  // fallback is latched.
  final named = wappGroupName(call,
      chainNick: XprsGroups.instance.nickOf(call), identityWires: const []);
  if (named.isNotEmpty) return named;
  final now = DateTime.now().millisecondsSinceEpoch;
  final hit = _nicks[call];
  if (hit != null && (hit.nick.isNotEmpty || now < hit.retryAtMs)) {
    return hit.nick;
  }
  // Indexed on (type, fromc), newest first, at most four rows (the archive
  // keeps about that many per callsign). One is quick; a list of groups is a
  // search for each of them, 118 ms on the thread that draws (TANK2, app
  // performance.md 8.69): read on the archive's thread, the name follows with
  // `core.groups`.
  String keep(List<Map<String, dynamic>> rows) {
    final nick = wappGroupName(call, chainNick: '', identityWires: [
      for (final r in rows)
        if (r['wire'] is String) r['wire'] as String,
    ]);
    _nicks[call] =
        (nick: nick, retryAtMs: DateTime.now().millisecondsSinceEpoch + 10 * 1000);
    return nick;
  }

  final a = XprsArchive.instance;
  if (!a.readsOffThread) {
    return keep(a.query(types: const ['identity'], from: call, limit: 4));
  }
  // Not asked for twice while it is read.
  _nicks[call] = (nick: '', retryAtMs: now + 60 * 1000);
  unawaited(a.queryLater(types: const ['identity'], from: call, limit: 4).then((rows) {
    if (keep(rows).isNotEmpty) CoreState.instance.changed(CoreState.groups);
  }).catchError((_) {}));
  return '';
}

/// [rows] as JSON bytes that fit [cap]: what does not fit is left off the end
/// (strangers' groups), not the whole answer. Null when not one row fits.
List<int>? xprsWappFit(List<Object?> rows, int cap) {
  final out = List.of(rows);
  var bytes = utf8.encode(jsonEncode(out));
  while (bytes.length > cap && out.length > 1) {
    out.removeRange((out.length * 3) ~/ 4, out.length);
    bytes = utf8.encode(jsonEncode(out));
  }
  return bytes.length > cap ? null : bytes;
}
