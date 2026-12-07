/*
 * xprs_archiver_choice — the archiver a station leans on when its operator
 * named none.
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
 * station cannot know that — it is a rule for picking one volunteer and
 * sticking with it, because the value of an archiver is entirely in being the
 * same one tomorrow. The rule, in order:
 *
 *   1. never ourselves, and never a group;
 *   2. it must claim `serve:archive` (24) in something we heard;
 *   3. an internet bearer beats a radio one — the point of leaning on an
 *      archiver is that it is there when we are not, and a station we only
 *      ever heard over BLE is by definition one we have to be near;
 *   4. heard recently, or the claim is a memory rather than an offer;
 *   5. room for new stations (13.0.2), then what keeps it going (13.0.4:
 *      survives an outage, the uplink, an unlimited plan), from the cache
 *      of announcements (13.0.5);
 *   6. longest uptime where it is stated (10.6), then freshest.
 *
 * Keeping the choice is as important as making it: a station that re-picks
 * spreads its mail over every volunteer it ever heard, and none of them holds
 * the whole conversation. So an adopted archiver is NEVER replaced
 * automatically: not after a silence, not for a better one heard later. Only
 * the operator naming their own stands it down (12.3: "the depositor chooses
 * too"). A chosen archiver out of reach is not a reason to drop it: on the
 * road the copies go to the stations in reach as well (XprsMailbox, one more
 * archiver; every station met over Bluetooth), and the chosen one gets its
 * copy when it is back in reach. Replacing it on a silence once cost real
 * mail: the heard table starts empty at every start, and a desktop swapped
 * the archiver it had declared for one it could not reach (2026-12-07).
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
  });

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

  /// An archiver reached over the internet is one we can lean on while we are
  /// nowhere near it. A LAN peer is the same argument at village scale; a
  /// radio one is not, and is only ever a fallback.
  bool get offGrid => bearer == 'ble' || bearer == 'ble5' || bearer == 'lora';
}

class XprsArchiverChoice {
  XprsArchiverChoice._();
  static final XprsArchiverChoice instance = XprsArchiverChoice._();

  /// How stale a claim may be and still count as an offer.
  static const Duration kFreshFor = Duration(hours: 6);

  int adopted = 0, dropped = 0, kept = 0;

  /// The volunteers worth a copy now, best first (rules 1 to 6 above).
  ///
  /// Shared by the choice of the one archiver this station leans on and by
  /// the one extra copy XprsMailbox leaves with a station in reach.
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
    ];
    fresh.sort((a, b) {
      if (a.offGrid != b.offGrid) return a.offGrid ? 1 : -1;
      if (a.room != b.room) return a.room ? -1 : 1;
      if (a.rank != b.rank) return b.rank.compareTo(a.rank);
      if (a.uptimeS != b.uptimeS) return b.uptimeS.compareTo(a.uptimeS);
      return b.lastHeardMs.compareTo(a.lastHeardMs);
    });
    return fresh;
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

  /// Apply [pick] to this station's configuration.
  ///
  /// Returns the callsign now in force, or null when the station has (and
  /// should have) none. Does nothing at all when the operator named an
  /// archiver — an explicit choice is never second-guessed — or when they
  /// turned auto-selection off.
  String? reconsider({
    required List<ArchiverOffer> offers,
    required String selfBase,
    required bool autoEnabled,
    required List<String> configured,
    required String? adoptedNow,
    required void Function(String? callsign) adopt,
    int? nowMs,
  }) {
    final explicit = configured
        .map((c) => c.trim().toUpperCase())
        .where((c) => c.isNotEmpty && c != adoptedNow?.toUpperCase())
        .toList();
    if (!autoEnabled || explicit.isNotEmpty) {
      if (adoptedNow != null) {
        // The operator has spoken since we adopted one; stand down.
        adopt(null);
        dropped++;
      }
      return explicit.isEmpty ? null : explicit.first;
    }
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final choice =
        pick(offers, selfBase: selfBase, nowMs: now, current: adoptedNow);
    if (choice == adoptedNow) {
      if (choice != null) kept++;
      return choice;
    }
    adopt(choice);
    if (choice == null) {
      dropped++;
    } else {
      adopted++;
    }
    return choice;
  }
}
