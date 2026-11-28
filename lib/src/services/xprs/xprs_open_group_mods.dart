// Who moderates an open group, and what they removed (XPRS.md 10.10.4).
//
// An open group (7.3) belongs to nobody: anyone posts to `d:LISBOA`, and
// until now nobody could take anything out of it. The rule is three lines:
//
//   1. the moderators of the public rooms (the keys published at xprs.dev,
//      10.10.3) are moderators of every open group;
//   2. a moderator of a group may remove a message from it, and may make
//      somebody else a moderator of that group;
//   3. a moderator who is dismissed takes with them everybody they
//      appointed, and everybody those appointed. A published moderator may
//      dismiss anybody; a group's moderator only somebody of their own line.
//
// The acts are the ones a closed group already has (10.3, 10.4.1), addressed
// to the open group's name, each signed by whoever makes it:
//
//   t:moderate f:X1WATT d:LISBOA ts:... grant:X1ANNA role:mod sig:...
//   t:moderate f:X1ANNA d:LISBOA ts:... r:89a9c8 remove:message sig:...
//   t:moderate f:X1WATT d:LISBOA ts:... revoke:X1ANNA sig:...
//
// No acceptance, no ranks, nobody sent away, nothing corrected. An act is
// judged at its own date by replaying the group's record in order, so two
// stations holding the same acts agree, whatever order they arrived in.
//
// This class is the record and the verdict. The two signature checks (a
// published key; the key bound to a callsign) and the stored record are
// injected, so it runs in a test as in a station.
import 'dart:async';

import 'xprs_group_index.dart' show xprsIsOpenGroupName;
import 'xprs_id.dart';
import 'xprs_packet.dart';
import 'xprs_vocab.dart' show xprsParseTs;

enum OpenActKind { grant, revoke, remove }

/// One act of the record, as kept.
class OpenGroupAct {
  const OpenGroupAct(this.id, this.kind, this.signer, this.byListed,
      this.target, this.tsMs);
  final String id;
  final OpenActKind kind;

  /// The callsign in `f:`. With [byListed] it is a label only: the
  /// authority is the published key that signed.
  final String signer;
  final bool byListed;

  /// A callsign (grant, revoke) or a message's identifier (remove).
  final String target;
  final int tsMs;
}

/// A group's moderators and removals, as its record stands.
class OpenGroupRoster {
  OpenGroupRoster(this.group);
  final String group;

  /// Moderator -> who appointed them (`*` for a published moderator).
  final Map<String, String> mods = {};

  /// Identifiers of the messages removed.
  final Set<String> removed = {};

  /// The acts that counted: whose signer had the authority when it was
  /// made, and which changed something. An act not here is kept and inert.
  final Set<String> counted = {};

  /// The moderators that go when [call] goes: its whole line, without it.
  List<String> lineOf(String call) {
    final out = <String>[];
    void walk(String c) {
      for (final e in mods.entries) {
        if (e.value == c && !out.contains(e.key)) {
          out.add(e.key);
          walk(e.key);
        }
      }
    }

    walk(call.trim().toUpperCase());
    return out;
  }
}

class XprsOpenGroupMods {
  XprsOpenGroupMods._();
  static final XprsOpenGroupMods instance = XprsOpenGroupMods._();

  /// Acts kept per group, and groups kept: a record is short (people, not
  /// messages), and a station follows a handful of groups.
  static const int maxActs = 512;
  static const int maxGroups = 256;

  /// True when [p] is signed by a key published as a moderator at its date.
  bool Function(XprsPacket p)? signedByListed;

  /// True when [p] verifies under the key this station holds for `f:`.
  bool Function(XprsPacket p)? signedByAuthor;

  /// The acts this station has kept for [group], as wires: read once, the
  /// first time the group is asked about.
  List<String> Function(String group)? stored;

  /// Something changed in [group]: a removal took effect, or a moderator.
  Stream<String> get changes => _changes.stream;
  final StreamController<String> _changes =
      StreamController<String>.broadcast();

  final Map<String, List<OpenGroupAct>> _acts = {};
  final Map<String, OpenGroupRoster> _rosters = {};
  final Set<String> _loaded = {};
  int accepted = 0, refused = 0;

  static final RegExp _idRe = RegExp(r'^[0-9a-f]{6}$');

  static String _base(String c) => c.split('-').first.trim().toUpperCase();

  /// The open group [p] acts on, when [p] has the shape of one of the three
  /// acts; null otherwise. Cheap, and says nothing about who signed.
  static String? groupOf(XprsPacket p) {
    if (p.type != 'moderate') return null;
    final g = (p['d'] ?? '').trim().toUpperCase();
    if (g.isEmpty || !xprsIsOpenGroupName(g)) return null;
    return _read(p, g) == null ? null : g;
  }

  static ({OpenActKind kind, String target})? _read(XprsPacket p, String g) {
    final rm = (p['remove'] ?? '').trim().toLowerCase();
    if (rm == 'message') {
      final r = (p['r'] ?? '').trim().toLowerCase();
      return _idRe.hasMatch(r) ? (kind: OpenActKind.remove, target: r) : null;
    }
    if (p.has('grant')) {
      if ((p['role'] ?? '').trim().toLowerCase() != 'mod') return null;
      final c = _base(p['grant']!);
      // One person an act, and never the group itself.
      if (c.isEmpty || c.contains(',') || c == g) return null;
      return (kind: OpenActKind.grant, target: c);
    }
    if (p.has('revoke')) {
      final c = _base(p['revoke']!);
      if (c.isEmpty || c.contains(',')) return null;
      return (kind: OpenActKind.revoke, target: c);
    }
    return null;
  }

  /// Feed one packet. True when it is an act of an open group's record,
  /// properly signed, and new here: it is kept, and [changes] says so when
  /// it changed who moderates or what is removed. Whether its signer HAD the
  /// authority is the replay's to say ([rosterOf]): an act can arrive before
  /// the appointment that makes it stand.
  bool offer(XprsPacket p) {
    final g = groupOf(p);
    if (g == null) return false;
    _load(g);
    return _take(g, p);
  }

  bool _take(String g, XprsPacket p, {bool quiet = false}) {
    final what = _read(p, g);
    final ts = xprsParseTs(p['ts']);
    final signer = _base(p['f'] ?? '');
    if (what == null || ts == null || signer.isEmpty) return false;
    final id = xprsIdentifier(p);
    final acts = _acts[g] ??= <OpenGroupAct>[];
    if (acts.any((a) => a.id == id)) return false;
    final listed = signedByListed?.call(p) ?? false;
    if (!listed && !(signedByAuthor?.call(p) ?? false)) {
      refused++;
      return false;
    }
    if (_acts.length > maxGroups) _acts.remove(_acts.keys.first);
    if (acts.length >= maxActs) acts.removeAt(0);
    acts.add(OpenGroupAct(id, what.kind, signer, listed, what.target, ts));
    accepted++;
    final before = _rosters.remove(g);
    if (!quiet) {
      final now = rosterOf(g);
      if (before == null ||
          before.removed.length != now.removed.length ||
          before.mods.length != now.mods.length ||
          !before.mods.keys.every(now.mods.containsKey)) {
        _changes.add(g);
      }
    }
    return true;
  }

  void _load(String g) {
    if (!_loaded.add(g)) return;
    for (final w in stored?.call(g) ?? const <String>[]) {
      final p = XprsPacket.parse(w);
      if (p != null && groupOf(p) == g) _take(g, p, quiet: true);
    }
  }

  /// [group]'s moderators and removals, by replaying its record in order.
  OpenGroupRoster rosterOf(String group) {
    final g = group.trim().toUpperCase();
    _load(g);
    final had = _rosters[g];
    if (had != null) return had;
    final r = OpenGroupRoster(g);
    final acts = [...?_acts[g]]
      ..sort((a, b) =>
          a.tsMs != b.tsMs ? a.tsMs.compareTo(b.tsMs) : a.id.compareTo(b.id));
    for (final a in acts) {
      final may = a.byListed || r.mods.containsKey(a.signer);
      if (!may) continue;
      switch (a.kind) {
        case OpenActKind.remove:
          r.removed.add(a.target);
        case OpenActKind.grant:
          // Already a moderator: the first appointment stands, so nobody
          // moves a moderator into their own line by naming them again.
          if (r.mods.containsKey(a.target)) continue;
          r.mods[a.target] = a.byListed ? '*' : a.signer;
        case OpenActKind.revoke:
          if (!r.mods.containsKey(a.target)) continue;
          // A group's moderator dismisses only somebody of their own line.
          if (!a.byListed && !r.lineOf(a.signer).contains(a.target)) continue;
          for (final c in [a.target, ...r.lineOf(a.target)]) {
            r.mods.remove(c);
          }
      }
      r.counted.add(a.id);
    }
    _rosters[g] = r;
    return r;
  }

  /// True when [call] moderates [group] by appointment (a published
  /// moderator needs none, and is not in the record).
  bool isMod(String group, String call) =>
      rosterOf(group).mods.containsKey(_base(call));

  /// True when the act [actId] of [group]'s record counted: its signer had
  /// the authority, and it did something. What a station answers a visitor
  /// who posted it.
  bool counts(String group, String actId) =>
      rosterOf(group).counted.contains(actId);

  /// True when the message [id] was removed from [group].
  bool isRemoved(String group, String id) =>
      rosterOf(group).removed.contains(id.trim().toLowerCase());

  Map<String, dynamic> get json =>
      {'groups': _acts.length, 'accepted': accepted, 'refused': refused};

  /// For tests.
  void reset() {
    _acts.clear();
    _rosters.clear();
    _loaded.clear();
    accepted = refused = 0;
  }
}
