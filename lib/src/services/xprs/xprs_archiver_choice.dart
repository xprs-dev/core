/*
 * xprs_archiver_choice — the archivers a station leans on besides the ones
 * its operator named.
 *
 * XPRS.md 12.3 leaves this open on purpose: "A station naming none MAY let one
 * be auto-selected, a volunteer advertising `serve:archive` that accepts it;
 * naming one explicitly overrides that." The preference for it has existed
 * since the archiver work began and nothing ever implemented the choosing, so
 * a fresh phone had an empty list, deposited its mail nowhere, and a message
 * written while the recipient was asleep died with the sender's next screen
 * lock.
 *
 * The choice is deliberately dull. It is not a ranking of who is BEST — a
 * station cannot know that — it is a rule for picking volunteers and
 * sticking with them, because the value of an archiver is entirely in being
 * the same one tomorrow. The rule, in order:
 *
 *   1. never ourselves, never this device's own `X3`, and never a group;
 *   2. it must claim `serve:archive` (24) in something we heard;
 *   3. an internet bearer beats a radio one — the point of leaning on an
 *      archiver is that it is there when we are not, and a station we only
 *      ever heard over BLE is by definition one we have to be near;
 *   4. heard recently, or the claim is a memory rather than an offer;
 *   5. room for new stations (13.0.2), then how reliably it was there:
 *      the six-hour slots of the last week in which this station heard it
 *      ([XprsArchiverChoice.seenSlots]), or what it says of itself where
 *      nothing was measured yet (an always-on look: a large store or a week
 *      of uptime, xprsLooksAlwaysOn), then what keeps it going (13.0.4:
 *      survives an outage, the uplink, an unlimited plan), from the cache
 *      of announcements (13.0.5). Reliability first (2026-12-19): a phone
 *      that says it has a battery outranked an always-on server on 13.0.4
 *      alone, and a phone moves and sleeps.
 *      Before all of these, whether it answered when this station visited it
 *      ([XprsArchiverChoice.reachOf], 2026-12-29);
 *   6. measured speed (`bw:`, 13.0.5), then fewer Reticulum hops, then
 *      less distance (`pos:` against this station's own place);
 *   7. longest uptime where it is stated (10.6), then freshest.
 *
 * How many (2026-12-19, three since 2026-12-29). A person's words live on their
 * device's own `X3` and on [XprsArchiverChoice.kAutoTarget] archives besides it,
 * so four places hold everything. Archives the operator named count toward
 * that; automatic picks fill what is left, and stand down when the operator
 * names enough of their own.
 *
 * Keeping the choice is as important as making it: a station that re-picks
 * spreads its mail over every volunteer it ever heard, and none of them holds
 * the whole conversation. So an adopted archiver is not replaced for a better
 * one heard later, nor after a short silence. A chosen archiver out of reach
 * is not a reason to drop it: on the road the copies go to the stations in
 * reach as well (XprsMailbox; every station met over Bluetooth), and the
 * chosen one gets its copy when it is back in reach. Replacing it on a
 * silence once cost real mail: the heard table starts empty at every start,
 * and a desktop swapped the archiver it had declared for one it could not
 * reach (2026-12-07). The one exception: an automatic pick not reachable for
 * [XprsArchiverChoice.kReplaceAfter] while another archive of the list was
 * is gone, and its place is filled. One the operator named is never
 * replaced.
 */
library;

/// One station that says it archives, as this station heard it.
class ArchiverOffer {
  const ArchiverOffer({
    required this.callsign,
    required this.lastHeardMs,
    required this.bearer,
    this.uptimeS = 0,
    this.room = true,
    this.rank = 0,
    this.bwBytesPerS = 0,
    this.hops = 0,
    this.metres,
    this.seenSlots = 0,
    this.looksAlwaysOn = false,
    this.reach = 0,
  });

  /// What visiting it over a direct link showed ([XprsArchiverChoice
  /// .reachOf]): 1 it answered, 0 not tried, -1 it did not answer.
  final int reach;

  final String callsign;
  final int lastHeardMs;

  /// The bearer it was last heard on: `rns`, `lan`, `ble`, `lora`.
  final String bearer;

  /// `uptime:` where the station stated one (10.6), 0 when it did not.
  final int uptimeS;

  /// False on `room:no` (13.0.2): it does not take new stations.
  final bool room;

  /// What keeps it going, as one number (XprsKnownArchiver.rank, 13.0.4):
  /// higher is better. Zero when nothing is known.
  final int rank;

  /// `bw:`, its measured internet speed (13.0.5); 0 when not said.
  final int bwBytesPerS;

  /// Reticulum hops to it (1 = a neighbour); 0 when not known.
  final int hops;

  /// Metres from this station to where it says it is; null when either
  /// place is unknown.
  final int? metres;

  /// In how many of the last week's 28 six-hour slots this station heard it
  /// ([XprsArchiverChoice.seenSlots]).
  final int seenSlots;

  /// What it says of itself looks always-on (xprsLooksAlwaysOn: an archive,
  /// addressable, a large store or a week of uptime).
  final bool looksAlwaysOn;

  /// How reliably it is there, in steps, higher is better: heard in under a
  /// quarter of the week's slots, a quarter, a half, nearly all. An
  /// always-on look counts as a half until measured better.
  int get reliability {
    final s = seenSlots;
    final measured = s >= 24 ? 3 : s >= 14 ? 2 : s >= 7 ? 1 : 0;
    return looksAlwaysOn && measured < 2 ? 2 : measured;
  }

  /// An archiver reached over the internet is one we can lean on while we are
  /// nowhere near it. A LAN peer is the same argument at village scale; a
  /// radio one is not, and is only ever a fallback.
  bool get offGrid => bearer == 'ble' || bearer == 'ble5' || bearer == 'lora';

  /// Speed in steps, higher is better: unknown, under 1, 10, 100 Mbit/s,
  /// more. Steps, so two archives a few percent apart do not reorder.
  int get speedStep {
    final b = bwBytesPerS;
    if (b <= 0) return 0;
    if (b < 125000) return 1;
    if (b < 1250000) return 2;
    if (b < 12500000) return 3;
    return 4;
  }

  /// Distance in steps, lower is nearer: under 50 km, 500 km, 2000 km,
  /// further, unknown.
  int get distanceStep {
    final m = metres;
    if (m == null) return 4;
    if (m < 50000) return 0;
    if (m < 500000) return 1;
    if (m < 2000000) return 2;
    return 3;
  }
}

class XprsArchiverChoice {
  XprsArchiverChoice._();
  static final XprsArchiverChoice instance = XprsArchiverChoice._();

  /// How stale a claim may be and still count as an offer.
  static const Duration kFreshFor = Duration(hours: 6);

  /// Archives a person leans on besides their device's own `X3`, which keeps
  /// everything as well and does not count (XPRS.md 12.8.3: three and the
  /// device, four places in all; two until 2026-12-29).
  static const int kAutoTarget = 3;

  /// How long an automatic pick may stay out of reach, while another archive
  /// of the list is in reach, before its place is given to another.
  static const Duration kReplaceAfter = Duration(days: 7);

  /// How long a fresh pick is provisional. A device that has just started
  /// picks from offers it knows little about (the announcements saying what
  /// keeps each archive going arrive minutes later: measured on a fresh
  /// desktop, 2026-12-19, it adopted two boards over an always-on server).
  /// Inside this window a pick gives way to an offer clearly better on
  /// bearer, room or conditions ([compareConditions]); after it, it stays.
  static const Duration kSettle = Duration(hours: 1);

  int adopted = 0, dropped = 0, kept = 0, replaced = 0;

  /// Rules 3 and 5 alone: what a pick may still be swapped for while it
  /// settles. Speed, hops and distance never swap a pick.
  static int compareConditions(ArchiverOffer a, ArchiverOffer b) {
    if (a.offGrid != b.offGrid) return a.offGrid ? 1 : -1;
    if (a.room != b.room) return a.room ? -1 : 1;
    if (a.reach != b.reach) return b.reach.compareTo(a.reach);
    if (a.reliability != b.reliability) {
      return b.reliability.compareTo(a.reliability);
    }
    return b.rank.compareTo(a.rank);
  }

  // ── which archives this station can visit ──────────────────────────────
  //
  // Being heard is not being reachable. An announcement crosses many hubs and
  // a direct link over the same way often does not come up: of 42 people,
  // most named an archive that n5 could visit 9 times in 341 (2026-12-28).
  // What a person's archives do for each other (compare copies, 12.9.9) and
  // for a reader (search, files) needs the link, so the ones that answered
  // are preferred, and one that never answers gives its place to one that
  // does.

  /// callsign -> when it last answered a visit, when it last did not, and
  /// how often it did not since it last answered.
  final Map<String, (int ok, int bad, int fails)> _visits = {};
  static const int kVisitsMax = 64;

  /// A measurement counts this long.
  static const Duration kVisitFor = Duration(days: 3);

  /// An automatic pick that did not answer for this long gives way to an
  /// archive that does.
  static const Duration kUnvisitable = Duration(days: 1);

  void noteVisit(String callsign, bool ok, int nowMs) {
    final c = callsign.trim().toUpperCase();
    if (c.isEmpty) return;
    final was = _visits.remove(c);
    if (_visits.length >= kVisitsMax) _visits.remove(_visits.keys.first);
    _visits[c] = ok
        ? (nowMs, 0, 0)
        : (was?.$1 ?? 0, was == null || was.$2 == 0 ? nowMs : was.$2, (was?.$3 ?? 0) + 1);
  }

  /// 1: it answered a visit lately; -1: twice or more in a row it did not;
  /// 0: not known.
  int reachOf(String callsign, int nowMs) {
    final v = _visits[callsign.trim().toUpperCase()];
    if (v == null) return 0;
    if (v.$3 >= 2) return -1;
    return nowMs - v.$1 <= kVisitFor.inMilliseconds ? 1 : 0;
  }

  /// Since when [callsign] did not answer; null when it did or nobody tried.
  int? unansweredSinceMs(String callsign) {
    final v = _visits[callsign.trim().toUpperCase()];
    return v == null || v.$3 < 2 ? null : v.$2;
  }

  /// The archive to visit next, so that the choice is made from what was
  /// measured: the best of [offers] nobody tried yet, then the one measured
  /// longest ago. Null when the first few are known. Radio neighbours are not
  /// asked: they are chosen by being heard.
  String? toMeasure(List<ArchiverOffer> offers,
      {required String selfBase, required int nowMs, Set<String> exclude = const {}, int among = 8}) {
    String? oldest;
    var at = nowMs - const Duration(hours: 12).inMilliseconds;
    var n = 0;
    for (final o in ranked(offers, selfBase: selfBase, nowMs: nowMs)) {
      final c = o.callsign.trim().toUpperCase();
      if (o.offGrid || !o.room || exclude.contains(c)) continue;
      final v = _visits[c];
      if (v == null) return c;
      final last = v.$1 > v.$2 ? v.$1 : v.$2;
      if (last < at) {
        at = last;
        oldest = c;
      }
      if (++n >= among) break;
    }
    return oldest;
  }

  String exportVisits() => [
        for (final e in _visits.entries) '${e.key}=${e.value.$1}:${e.value.$2}:${e.value.$3}'
      ].join(',');

  void importVisits(String line) {
    _visits.clear();
    for (final kv in line.split(',')) {
      final i = kv.indexOf('=');
      final n = i <= 0 ? const <int?>[] : [for (final x in kv.substring(i + 1).split(':')) int.tryParse(x)];
      if (n.length == 3 && !n.contains(null)) _visits[kv.substring(0, i)] = (n[0]!, n[1]!, n[2]!);
    }
  }

  // ── how reliably each archive was there ────────────────────────────────

  /// One slot is six hours; a week is [kSlotsKept] of them.
  static const Duration kSlot = Duration(hours: 6);
  static const int kSlotsKept = 28;

  /// The archives measured, at most [kSeenMax]: callsign to (the newest slot
  /// heard, a bit per slot back from it).
  final Map<String, (int, int)> _seen = {};
  static const int kSeenMax = 64;

  /// Note which offers were heard within [heardWithin] of [nowMs]. Called
  /// by the minute sweep with the offers the choice is made from. True when
  /// a slot was newly marked (at most once per archive per slot), the
  /// moment worth saving ([exportSeen]).
  bool noteHeard(Iterable<ArchiverOffer> offers, int nowMs,
      {Duration heardWithin = const Duration(minutes: 15)}) {
    final slot = nowMs ~/ kSlot.inMilliseconds;
    var changed = false;
    for (final o in offers) {
      if (nowMs - o.lastHeardMs > heardWithin.inMilliseconds) continue;
      final c = o.callsign.trim().toUpperCase();
      if (c.isEmpty) continue;
      final was = _seen[c];
      if (was != null && was.$1 == slot && was.$2 & 1 == 1) continue;
      final mask = was == null ? 0 : _shift(was.$2, slot - was.$1);
      _seen[c] = (slot, mask | 1);
      changed = true;
    }
    while (_seen.length > kSeenMax) {
      final oldest =
          _seen.entries.reduce((a, b) => a.value.$1 <= b.value.$1 ? a : b);
      _seen.remove(oldest.key);
    }
    return changed;
  }

  static int _shift(int mask, int by) {
    if (by <= 0) return mask;
    if (by >= kSlotsKept) return 0;
    return (mask << by) & ((1 << kSlotsKept) - 1);
  }

  /// In how many of the last [kSlotsKept] slots [callsign] was heard.
  int seenSlots(String callsign, int nowMs) {
    final e = _seen[callsign.trim().toUpperCase()];
    if (e == null) return 0;
    var m = _shift(e.$2, nowMs ~/ kSlot.inMilliseconds - e.$1);
    var n = 0;
    while (m != 0) {
      n += m & 1;
      m >>= 1;
    }
    return n;
  }

  /// The measurements as one line, `CALL=slot:mask,...`, kept between
  /// starts.
  String exportSeen() => [
        for (final e in _seen.entries) '${e.key}=${e.value.$1}:${e.value.$2}'
      ].join(',');

  void importSeen(String line) {
    _seen.clear();
    for (final kv in line.split(',')) {
      final i = kv.indexOf('='), j = kv.indexOf(':');
      if (i <= 0 || j <= i) continue;
      final slot = int.tryParse(kv.substring(i + 1, j));
      final mask = int.tryParse(kv.substring(j + 1));
      if (slot != null && mask != null) {
        _seen[kv.substring(0, i)] = (slot, mask);
      }
    }
  }

  /// Best first: rules 3 and 5 to 7 above.
  static int compare(ArchiverOffer a, ArchiverOffer b) {
    final c = compareConditions(a, b);
    if (c != 0) return c;
    if (a.speedStep != b.speedStep) return b.speedStep.compareTo(a.speedStep);
    final ah = a.hops <= 0 ? 99 : a.hops, bh = b.hops <= 0 ? 99 : b.hops;
    if (ah != bh) return ah.compareTo(bh);
    if (a.distanceStep != b.distanceStep) {
      return a.distanceStep.compareTo(b.distanceStep);
    }
    if (a.uptimeS != b.uptimeS) return b.uptimeS.compareTo(a.uptimeS);
    return b.lastHeardMs.compareTo(a.lastHeardMs);
  }

  /// The volunteers worth a copy now, best first (rules 1 to 7 above), each
  /// callsign once (its best sighting).
  ///
  /// Shared by the choice of the archivers this station leans on and by the
  /// spare copy XprsMailbox leaves with a station in reach.
  static List<ArchiverOffer> ranked(
    List<ArchiverOffer> offers, {
    required String selfBase,
    required int nowMs,
  }) {
    final self = selfBase.trim().toUpperCase();
    final fresh = [
      for (final o in offers)
        if (o.callsign.trim().isNotEmpty &&
            o.callsign.trim().toUpperCase() != self &&
            nowMs - o.lastHeardMs <= kFreshFor.inMilliseconds)
          o,
    ]..sort(compare);
    final seen = <String>{};
    return [
      for (final o in fresh)
        if (seen.add(o.callsign.trim().toUpperCase())) o,
    ];
  }

  /// Pick one volunteer, or null when none qualifies.
  ///
  /// [current] is what we adopted earlier, and it is kept: whatever was heard
  /// since, and however long it has been silent.
  static String? pick(
    List<ArchiverOffer> offers, {
    required String selfBase,
    required int nowMs,
    String? current,
  }) {
    if (current != null && current.trim().isNotEmpty) {
      return current.trim().toUpperCase();
    }
    final r = ranked(offers, selfBase: selfBase, nowMs: nowMs);
    return r.isEmpty ? null : r.first.callsign.trim().toUpperCase();
  }

  /// The automatic picks after this round, in the order they were adopted.
  ///
  /// [named] are the operator's own (never touched here), [adoptedNow] the
  /// picks of earlier rounds. Picks fill [target] places together with
  /// [named]. A pick more than needed stands down, the newest first. A pick
  /// not reachable for [kReplaceAfter] while another archive of the list is
  /// reachable now goes ([lastReachMs]: when each was last reachable; absent
  /// means not known yet, which is never a reason to drop one). [exclude]
  /// is never picked (this device's own `X3`).
  static List<String> fill(
    List<ArchiverOffer> offers, {
    required String selfBase,
    required int nowMs,
    required List<String> named,
    required List<String> adoptedNow,
    Map<String, int> lastReachMs = const {},
    Map<String, int> adoptedAtMs = const {},
    Set<String> exclude = const {},
    int target = kAutoTarget,
    int? Function(String call)? unansweredSinceMs,
  }) {
    String up(String c) => c.trim().toUpperCase();
    final self = up(selfBase);
    final ex = {self, for (final c in exclude) up(c)};
    final namedU = <String>[];
    for (final c in named.map(up)) {
      if (c.isNotEmpty && !ex.contains(c) && !namedU.contains(c)) {
        namedU.add(c);
      }
    }
    final need = target - namedU.length;
    final keep = <String>[];
    for (final c in adoptedNow.map(up)) {
      if (c.isEmpty ||
          ex.contains(c) ||
          namedU.contains(c) ||
          keep.contains(c)) {
        continue;
      }
      keep.add(c);
    }
    bool reachableNow(String c) {
      final at = lastReachMs[c];
      return at != null && nowMs - at < kFreshFor.inMilliseconds;
    }

    keep.removeWhere((c) {
      final at = lastReachMs[c];
      if (at == null || nowMs - at <= kReplaceAfter.inMilliseconds) {
        return false;
      }
      return [...namedU, ...keep].any((o) => o != c && reachableNow(o));
    });
    while (keep.length > (need < 0 ? 0 : need)) {
      keep.removeLast();
    }
    final best = ranked(offers, selfBase: self, nowMs: nowMs);
    // One that has not answered a visit for a day gives its place to one that
    // answers, if there is one.
    for (var i = 0; i < keep.length; i++) {
      final since = unansweredSinceMs?.call(keep[i]);
      if (since == null || nowMs - since <= kUnvisitable.inMilliseconds) continue;
      for (final o in best) {
        final c = up(o.callsign);
        if (o.reach <= 0 || !o.room || ex.contains(c) || namedU.contains(c) || keep.contains(c)) {
          continue;
        }
        keep[i] = c;
        break;
      }
    }
    // A pick still settling ([kSettle]) gives way to a clearly better offer,
    // in its own place. Without an offer for the pick there is no evidence
    // against it, and it stays.
    final heardNow = {for (final o in best) up(o.callsign): o};
    for (var i = 0; i < keep.length; i++) {
      final at = adoptedAtMs[keep[i]];
      final mine = heardNow[keep[i]];
      if (at == null || mine == null || nowMs - at > kSettle.inMilliseconds) {
        continue;
      }
      for (final o in best) {
        final c = up(o.callsign);
        if (ex.contains(c) || namedU.contains(c) || keep.contains(c)) continue;
        if (!o.room) continue;
        if (compareConditions(o, mine) < 0) keep[i] = c;
        break; // only the best candidate is weighed
      }
    }
    if (keep.length < need) {
      for (final o in best) {
        if (keep.length >= need) break;
        final c = up(o.callsign);
        if (ex.contains(c) || namedU.contains(c) || keep.contains(c)) continue;
        if (!o.room) continue; // room:no takes no new stations (13.0.2)
        keep.add(c);
      }
    }
    return keep;
  }

  /// Apply [fill] to this station's configuration.
  ///
  /// [configured] are the archivers the operator named (the adopted ones
  /// left out), [adoptedNow] the automatic picks in force. Calls [adopt]
  /// with the new picks when they changed. Returns the whole list in force,
  /// the operator's first. With auto-selection off, the picks stand down.
  List<String> reconsider({
    required List<ArchiverOffer> offers,
    required String selfBase,
    required bool autoEnabled,
    required List<String> configured,
    required List<String> adoptedNow,
    required void Function(List<String> adopted) adopt,
    Map<String, int> lastReachMs = const {},
    Map<String, int> adoptedAtMs = const {},
    Set<String> exclude = const {},
    int target = kAutoTarget,
    int? nowMs,
    int? Function(String call)? unansweredSinceMs,
  }) {
    String up(String c) => c.trim().toUpperCase();
    final named = <String>[];
    for (final c in configured.map(up)) {
      if (c.isNotEmpty && !named.contains(c)) named.add(c);
    }
    final before = [
      for (final c in adoptedNow.map(up))
        if (c.isNotEmpty) c,
    ];
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final after = autoEnabled
        ? fill(offers,
            selfBase: selfBase,
            nowMs: now,
            named: named,
            adoptedNow: before,
            lastReachMs: lastReachMs,
            adoptedAtMs: adoptedAtMs,
            exclude: exclude,
            unansweredSinceMs: unansweredSinceMs,
            target: target)
        : const <String>[];
    var same = before.length == after.length;
    for (var i = 0; same && i < after.length; i++) {
      same = before[i] == after[i];
    }
    if (same) {
      if (after.isNotEmpty) kept++;
    } else {
      final gone = before.where((c) => !after.contains(c)).length;
      final added = after.where((c) => !before.contains(c)).length;
      dropped += gone;
      adopted += added;
      if (gone > 0 && added > 0) replaced += gone < added ? gone : added;
      adopt(after);
    }
    return [...named, ...after.where((c) => !named.contains(c))];
  }
}
