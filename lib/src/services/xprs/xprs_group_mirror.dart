/*
 * xprs_group_mirror — a shared hosted room, kept in step between stations
 * (XPRS.md 10.10.1, the paragraph on sharing; docs/plan-forum.md Phase 3).
 *
 * Two stations that hold one group's record ask each other, on their own
 * watermarks, for what the other filed since:
 *
 *   t:command f:<us> d:<peer> ts:<now> cmd:history only:<X5> kind:blog,message,reaction,moderate,identity since:<mark>
 *
 * That is section 12.9.3's standing neighbour ask narrowed to one group
 * (12.10.1's per-peer watermark, 11.2's `only:`). The answer re-airs
 * ORIGINALS, each verifying on its author's key or the group's, entering
 * this station through the one receive door and its own admission; nothing
 * is imported on the peer's authority and the stores are never compared.
 * A page is twelve records; `206` is continued before the oldest record it
 * brought (11.2.1), `200` or `404` closes the window and the mark moves to
 * the ask's own ts; `429` is the peer's authority over our cadence.
 *
 * The group's key comes first: until this station holds the `X5`'s
 * `t:identity` nothing signed by the group verifies, so a room whose key is
 * not yet known is asked for its identity alone, and the mark does not move
 * until the record can be read.
 *
 * Every send and clock is injected, so the exchange runs in a unit test.
 * The pairs to keep in step come from the host (the web chat API's rooms:
 * a mirrored room and its owner; a shared room and the peers it lists or
 * has seen asking). Cadence: a minute after news, doubling to ten minutes
 * while quiet (performance.md section 8: never a sub-minute poll).
 */
library;

import 'dart:async';
import 'dart:math' as math;

import '../../platform/key_value_store.dart';
import '../power_state.dart';
import 'xprs_id.dart';
import 'xprs_packet.dart';
import 'xprs_publisher.dart';
import 'xprs_vocab.dart' show xprsParseTs, xprsNowTs;

/// One group kept in step with one peer station; or, with no group, a
/// neighbour (12.9.3): the peer's community publications of [kinds].
class MirrorPair {
  const MirrorPair(
      {this.group, required this.peer, this.kinds = XprsGroupMirror.kinds, this.asker});
  final String? group;
  final String peer;
  final String kinds;

  /// Who asks, when not this station: a closed group's witness serves its
  /// record only to whoever is in it (XPRS.md 10.6.1), so the person who is
  /// a member asks, not the device they run on.
  final String? asker;
  bool get neighbour => group == null;
  String get key => '$peer|${group ?? '*'}';
}

class _State {
  String? askId;
  int askedAtMs = 0;

  /// The ts of the ask that opened the current window: the mark it moves to.
  int windowTsMs = 0;
  int? untilMs;
  int? oldestMs;
  int rowsThisAsk = 0;
  int rowsWindow = 0;
  int pages = 0;
  int intervalMs = XprsGroupMirror.interval.inMilliseconds;
  int nextAtMs = 0;
  bool identityOnly = false;

  /// Asks in a row nobody answered.
  int silent = 0;

  /// The ask went out as a person ([MirrorPair.asker]), so it shares that
  /// person's one slot at the archiver with their catch-up.
  bool byPerson = false;

  /// Who asked and whom: an archiver serves one ask per asker at a time.
  String slot = '';
}

class XprsGroupMirror {
  XprsGroupMirror._();
  static final XprsGroupMirror instance = XprsGroupMirror._();

  static const Duration interval = Duration(minutes: 1);
  static const Duration quietCeiling = Duration(minutes: 10);
  static const Duration refusedFor = Duration(minutes: 10);

  /// The slowest a peer that does not answer is asked; an answer brings the
  /// ordinary cadence back.
  static const Duration awayCeiling = Duration(hours: 1);
  static const Duration askGrace = Duration(seconds: 40);
  static const Duration firstWindow = Duration(days: 30);
  static const Duration identityWindow = Duration(days: 400);
  static const int maxPagesPerTick = 10;
  static const String kinds = 'blog,message,reaction,moderate,identity';

  /// What neighbours keep alive for each other (12.9.3): the noticeboard.
  static const String neighbourKinds = 'info,warning,blog,identity';

  /// A room a trusted peer hosts and shares with the mesh, met in its answer
  /// to a neighbour ask: (the room's callsign, the peer, its nick or '').
  /// The host mirrors it when it is new here (docs/plan-mesh-trust.md).
  void Function(String room, String peer, String nick)? onMeshRoom;
  static const String _markPrefix = 'mirror.mark.';

  // ── seams ──────────────────────────────────────────────────────────────
  Future<void> Function(String wire)? send;
  String Function()? selfCallsign;
  int Function() nowMs = () => DateTime.now().millisecondsSinceEpoch;
  KeyValueStore? store;
  List<MirrorPair> Function() pairs = () => const [];
  bool Function(String group)? haveKey;

  final Map<String, _State> _state = {};
  final Map<String, String> _pending = {}; // ask id -> pair key
  Set<String> _groups = {};

  int asks = 0, pagesIn = 0, rows = 0, refused = 0, closed = 0, keyAsks = 0;

  /// Is the person's own catch-up talking to [peer]? Two asks from one
  /// requester to one archiver are not two replays: the second supersedes
  /// the first or is refused busy (XprsHistoryServer), so an ask made as
  /// the person waits for it (docs/architecture.md, "Two askers, one gate").
  bool Function(String peer)? peerBusy;

  /// An ask made as the person is out: their catch-up waits for it.
  bool get askOut {
    final now = nowMs();
    return _state.values.any((s) =>
        s.byPerson &&
        s.askId != null &&
        now - s.askedAtMs < askGrace.inMilliseconds);
  }

  /// How often one callsign's key is asked for, at most.
  static const Duration keyAskEvery = Duration(minutes: 10);
  final Map<String, int> _keyAskedMs = {};

  /// A group act was parked for want of its signer's key
  /// (XprsGroups.onUnknownSigner): a moderator's acceptance or removal
  /// replayed by a peer whose visitors this station never heard. Ask every
  /// peer this station keeps a room in step with for that callsign's
  /// identity (12.6's `only:` on `kind:identity`), once per callsign per
  /// [keyAskEvery]; the answer enters through the receive door and the
  /// record offers the parked acts again (XprsGroups.keyLearned).
  void unknownSigner(String signer) {
    final call = _base(signer);
    if (call.isEmpty || _self.isEmpty || call == _self) return;
    final now = nowMs();
    if (now - (_keyAskedMs[call] ?? 0) < keyAskEvery.inMilliseconds) return;
    _keyAskedMs[call] = now;
    if (_keyAskedMs.length > 64) _keyAskedMs.remove(_keyAskedMs.keys.first);
    final peers = {for (final p in pairs()) p.peer};
    final out = send ?? ((w) => XprsPublisher.instance.publishAsk(w));
    for (final peer in peers) {
      keyAsks++;
      unawaited(out(XprsPacket.of({
        't': 'command',
        'f': _self,
        'd': peer,
        'ts': xprsNowTs(now),
        'cmd': 'history',
        'only': call,
        'kind': 'identity',
        'since': xprsNowTs(now - identityWindow.inMilliseconds),
      }).encode()));
    }
  }

  String get _self => _base(selfCallsign?.call() ?? '');

  String _slotOf(MirrorPair pair) {
    final a = _base(pair.asker ?? '');
    return '${a.isEmpty ? _self : a}>${pair.peer}';
  }

  /// Every heard packet: is it a mirrored group's? The funnel's admission
  /// keeps such a row on the followed shelf (XprsIngest.askedFor), because
  /// this station asked for it: what you asked for, you keep.
  bool askedFor(XprsPacket p) {
    if (_groups.contains(_base(p['d'] ?? '')) ||
        _groups.contains(_base(p['f'] ?? ''))) {
      return true;
    }
    // A neighbour's answer: one of the kinds asked for, while the ask is out.
    final pair = _pendingNeighbour();
    return pair != null && pair.kinds.split(',').contains(p.type);
  }

  /// The one neighbour ask out within its grace, or null when none or more
  /// than one (then nothing is attributed: the next tick asks again).
  MirrorPair? _pendingNeighbour() {
    MirrorPair? found;
    final now = nowMs();
    for (final key in _pending.values) {
      final s = _state[key];
      if (s == null || now - s.askedAtMs > askGrace.inMilliseconds) continue;
      final pair = _pairOf(key);
      if (!pair.neighbour) continue;
      if (found != null) {
        return null;
      }
      found = pair;
    }
    return found;
  }

  /// Keeping rooms in step is a station's work: a phone on battery leaves it
  /// (PowerState.worksForOthers). Its own groups still come with its
  /// catch-up, and [poke] (somebody is waiting) asks all the same.
  bool Function() worksForOthers = () => PowerState.instance.worksForOthers;

  /// Ask every pair that is due. Called once a minute by the host.
  Future<void> tick({bool wanted = false}) async {
    if (!wanted && !worksForOthers()) return;
    final list = pairs();
    _groups = {for (final p in list) if (p.group != null) p.group!};
    final keys = {for (final p in list) p.key};
    _state.removeWhere((k, _) => !keys.contains(k));
    if (_self.isEmpty) return;
    final now = nowMs();
    for (final pair in list) {
      final s = _state.putIfAbsent(pair.key, _State.new);
      if (s.askId != null) {
        if (now - s.askedAtMs < askGrace.inMilliseconds) continue;
        _pending.remove(s.askId); // outlived its grace: the peer is away
        s.askId = null;
        // Away is asked less and less, as quiet is. It was asked every
        // minute for ever, and the command courier airs each unanswered ask
        // up to five times on every bearer (performance.md 8.54).
        // The first silence may be one lost packet: asked again as usual.
        if (++s.silent > 1) {
          s.intervalMs = math.min(s.intervalMs * 2, awayCeiling.inMilliseconds);
          s.nextAtMs = s.askedAtMs + s.intervalMs;
        }
      }
      if (now < s.nextAtMs) continue;
      if (_base(pair.asker ?? '').isNotEmpty &&
          (peerBusy?.call(pair.peer) ?? false)) {
        continue; // due, and asked at the next tick the slot is free
      }
      // One ask out per asker and archiver: a second in the same second is
      // answered `429 busy`, so of three groups at one witness only the
      // first was ever served. The others follow as each one lands.
      final slot = _slotOf(pair);
      if (_state.values.any((o) =>
          !identical(o, s) &&
          o.slot == slot &&
          o.askId != null &&
          now - o.askedAtMs < askGrace.inMilliseconds)) {
        continue;
      }
      s.pages = 0;
      await _ask(pair, s, now, continuation: s.untilMs != null);
    }
  }

  /// Ask [group]'s pairs now, whatever the cadence says (the administrator
  /// pressed Sync, or just mirrored it).
  void poke(String group) {
    final g = _base(group);
    for (final e in _state.entries) {
      if (e.key.endsWith('|$g')) e.value.nextAtMs = 0;
    }
    unawaited(tick(wanted: true));
  }

  Future<void> _ask(MirrorPair pair, _State s, int now,
      {required bool continuation}) async {
    final known = pair.neighbour || (haveKey?.call(pair.group!) ?? true);
    s.identityOnly = !known;
    if (!continuation) {
      s.windowTsMs = now;
      s.rowsWindow = 0;
      s.untilMs = null;
      s.oldestMs = null;
    }
    final since = known
        ? _mark(pair) ?? now - firstWindow.inMilliseconds
        : now - identityWindow.inMilliseconds;
    final p = XprsPacket.of({
      't': 'command',
      'f': _base(pair.asker ?? '').isEmpty ? _self : _base(pair.asker!),
      'd': pair.peer,
      'ts': xprsNowTs(now),
      'cmd': 'history',
      'only': pair.neighbour ? null : pair.group,
      'kind': pair.neighbour || known ? pair.kinds : 'identity',
      'since': xprsNowTs(since),
      'until': s.untilMs == null ? null : xprsNowTs(s.untilMs!),
    });
    if (!p.fits) return;
    final id = xprsIdentifier(p);
    s
      ..askId = id
      ..byPerson = _base(pair.asker ?? '').isNotEmpty
      ..slot = _slotOf(pair)
      ..askedAtMs = now
      ..rowsThisAsk = 0
      ..nextAtMs = now + s.intervalMs;
    _pending[id] = pair.key;
    asks++;
    final out = send ?? ((w) => XprsPublisher.instance.publishAsk(w));
    await out(p.encode());
  }

  /// A heard `t:result`: ours when `r:` names an ask of ours.
  void onResult(XprsPacket p) {
    final key = _pending[p['r'] ?? ''];
    if (key == null) return;
    final s = _state[key];
    if (s == null) {
      _pending.remove(p['r']);
      return;
    }
    final code = int.tryParse(p['code'] ?? '') ?? 0;
    s.silent = 0;
    if (code == 202) return; // the page follows
    _pending.remove(p['r']);
    s.askId = null;
    final pair = _pairOf(key);
    final now = nowMs();
    switch (code) {
      case 429:
        refused++;
        // `m:busy`: one replay at a time on that channel, and it was another
        // asker's; a minute is enough. Over budget is the peer's authority.
        s.nextAtMs = now +
            ((p['m'] ?? '').trim() == 'busy' ? interval : refusedFor).inMilliseconds;
        return;
      case 206:
        pagesIn++;
        final oldest = s.oldestMs;
        final next = oldest == null ? null : (oldest ~/ 1000) * 1000 + 1000;
        if (s.rowsThisAsk > 0 && next != null && (s.untilMs == null || next < s.untilMs!)) {
          s.untilMs = next;
          if (++s.pages < maxPagesPerTick) {
            unawaited(_ask(pair, s, now, continuation: true));
          } else {
            s.nextAtMs = now; // the rest next tick, cursor kept
          }
          return;
        }
        _close(pair, s, now, news: s.rowsWindow > 0);
        return;
      case 200:
      case 404:
        if (code == 200) pagesIn++;
        _close(pair, s, now, news: s.rowsWindow > 0);
        // The slot at that archiver is free: the next group waiting for it
        // is asked now, not at the next tick.
        // In a turn of its own: this is inside the taking in of the answer.
        Timer.run(() => unawaited(tick()));
        return;
      default:
        return;
    }
  }

  void _close(MirrorPair pair, _State s, int now, {required bool news}) {
    closed++;
    s.untilMs = null;
    s.oldestMs = null;
    // The mark moves only when the record could be read (the key is held);
    // until it is, the room is asked again at the base cadence.
    if (!s.identityOnly) _setMark(pair, s.windowTsMs);
    s.intervalMs = news || s.identityOnly
        ? interval.inMilliseconds
        : (s.intervalMs * 2).clamp(interval.inMilliseconds, quietCeiling.inMilliseconds);
    s.nextAtMs = now + s.intervalMs;
  }

  /// Every packet off every lane while an ask is out: the page's rows and
  /// the cursor a continuation moves to (11.2.1).
  void noteHeard(XprsPacket p) {
    if (_pending.isEmpty) return;
    final from = _base(p['f'] ?? ''), to = _base(p['d'] ?? '');
    final now = nowMs();
    // A room a neighbour hosts and shares with the mesh: its identity, or a
    // post to it, in the neighbour's answer. The host decides whether it is new.
    final nb = _pendingNeighbour();
    if (nb != null && onMeshRoom != null) {
      if (p.type == 'identity' && from.startsWith('X5')) {
        onMeshRoom!(from, nb.peer, p['nick'] ?? '');
      } else if (p.type == 'blog' && to.startsWith('X5')) {
        onMeshRoom!(to, nb.peer, '');
      }
    }
    // A mirrored room's identity in answer to its own ask: the name for a
    // room first met by a post (the host renames only such a one).
    if (onMeshRoom != null && p.type == 'identity' && _groups.contains(from)) {
      for (final key in _pending.values) {
        final pair = _pairOf(key);
        if (pair.group == from) {
          onMeshRoom!(from, pair.peer, p['nick'] ?? '');
          break;
        }
      }
    }
    for (final key in _pending.values) {
      final s = _state[key];
      if (s == null || now - s.askedAtMs > askGrace.inMilliseconds) continue;
      final pair = _pairOf(key);
      if (pair.neighbour) {
        if (!pair.kinds.split(',').contains(p.type)) continue;
      } else if (from != pair.group && to != pair.group) {
        continue;
      }
      s.rowsThisAsk++;
      s.rowsWindow++;
      rows++;
      final ts = xprsParseTs(p['ts']);
      if (ts != null && (s.oldestMs == null || ts < s.oldestMs!)) s.oldestMs = ts;
    }
  }

  MirrorPair _pairOf(String key) {
    final i = key.indexOf('|');
    final g = key.substring(i + 1);
    return g == '*'
        ? MirrorPair(peer: key.substring(0, i), kinds: neighbourKinds)
        : MirrorPair(peer: key.substring(0, i), group: g);
  }

  int? _mark(MirrorPair pair) {
    final v = store?.getString('$_markPrefix${pair.key}');
    return v == null ? null : int.tryParse(v);
  }

  void _setMark(MirrorPair pair, int ms) {
    unawaited(store?.setString('$_markPrefix${pair.key}', '$ms') ?? Future.value());
  }

  /// For a status page: each pair, its mark and its cadence.
  List<Map<String, dynamic>> statusJson() => [
        for (final e in _state.entries)
          {
            'peer': _pairOf(e.key).peer,
            'group': _pairOf(e.key).group ?? '*',
            'mark': _mark(_pairOf(e.key)),
            'interval_s': e.value.intervalMs ~/ 1000,
            'asking': e.value.askId != null,
          }
      ];

  void clear() {
    _state.clear();
    _pending.clear();
    _groups = {};
    _keyAskedMs.clear();
    asks = pagesIn = rows = refused = closed = keyAsks = 0;
  }

  static String _base(String c) => c.trim().toUpperCase().split('-').first;
}
