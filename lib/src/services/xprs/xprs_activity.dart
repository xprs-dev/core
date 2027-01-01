// Who is on the network, decided once: everybody who was active in the last
// 24 hours, each with the network they are on and what they are.
//
//   active      - said anything dated in the last day, as this station's
//                 archive holds it (`said`, per author): their own signed
//                 words, or words a gateway brought in from another network;
//                 or heard first-hand in the last few minutes;
//   online now  - of those, who is heard now (RnsService.xprsPresence; on
//                 another network, whose newest words are minutes old);
//   in reach    - of the active, those a message can get to: everybody on
//                 XPRS, and whoever was heard on a network that is on the air
//                 around a gateway (Meshtastic, MeshCore, APRS). Telegram, an
//                 e-mail address and LXMF are reached through an account:
//                 they are listed with their own count and not added
//                 (XprsNetworkRules.inReach, one line per network).
//
// Every screen that shows "how many" reads this: the launcher's card, the
// notification and the Mesh wapp (hal_station_read {"get":"active"}).
//
// What does not count, each of them counted once and wrongly:
//
//   - a Reticulum announce by itself. An address that is still announced, by
//     its device or by a hub that kept the announce, says a key exists; on
//     2026-12-31 a phone listed 463 "stations in the last 24 h" of which 280
//     had said nothing for one to twenty-eight days. Whoever is announced AND
//     active is online; whoever is only announced is history, and a search
//     finds them;
//   - an identity announcement by itself (`t:identity`). An install sends
//     one every thirty minutes, whoever holds the key, person or server: on
//     2027-01-01 a phone counted 190 on XPRS for the day, and 146 of them
//     had sent nothing but that. It says a program runs somewhere. Active is
//     whoever sent anything else (`said` in the archive, `saidMs` in the
//     monitor for who is heard now);
//   - a torrent (`X6`) or a group (`X5`): an address, not anybody;
//   - what a simulated radio heard (XprsArchive.activeSince leaves it out);
//   - a node of another network whose person is active on XPRS too: one
//     person, counted where they are themselves.
import '../../profile/device_identity.dart';
import '../../profile/profile_service.dart';
import '../bridges/xprs_networks.dart';
import '../receive/wapp_delivery.dart';
import '../reticulum/rns_service.dart';
import 'xprs_archive.dart';
import 'xprs_callsign.dart';
import 'xprs_monitor.dart';
import 'xprs_presence.dart';

/// Somebody active in the last day.
class XprsActive {
  const XprsActive(
      {required this.call,
      required this.tsMs,
      required this.net,
      required this.kind,
      this.online = false});

  final String call;

  /// The newest thing they said; now, for who is heard now.
  final int tsMs;

  /// The network they are on: [kXprsNetwork], or the word of another
  /// (`meshtastic`, `aprs`, `telegram`...).
  final String net;

  /// What they are, on XPRS: `user`, `station`, `bot` or `device`
  /// (xprsKindWord). Empty on another network, which does not say.
  final String kind;
  final bool online;

  bool get isXprs => net == kXprsNetwork;

  /// A message can get to them (see the top of this file).
  bool get inReach => xprsNetworkRules(net).inReach;

  XprsActive _at(int t, {required bool online}) =>
      XprsActive(call: call, tsMs: t, net: net, kind: kind, online: online);
}

class XprsActivity {
  XprsActivity._();

  /// What "active" means.
  static const Duration day = Duration(hours: 24);

  /// How long one answer stands: the day's count moves by minutes, and a
  /// screen asking again within this reads the same answer.
  static const Duration fresh = Duration(minutes: 1);

  /// The most callsigns one answer carries (a phone's day, bounded).
  static const int max = 5000;

  /// How new the words of somebody on another network are while they count
  /// as heard now: the window a station of ours stays present for.
  static Duration get heardNow => XprsMonitor.staleAfter;

  /// Test seams. The presence: each callsign with whether an XPRS packet of
  /// its own was heard (`heard`), or only an announce of its address.
  static Iterable<({String call, bool heard})> Function() onlineCalls = () {
    final t = nowMs(), m = XprsMonitor.instance;
    return [
      for (final d in RnsService.instance.xprsPresence())
        (
          call: d.callsign,
          // Its identity announcement alone is not a packet of its own
          // saying something: an install sends one every thirty minutes.
          heard: (d.evidence == XprsEvidence.air ||
                  d.evidence == XprsEvidence.remoteWire) &&
              t - m.saidMs(d.callsign) <= heardNow.inMilliseconds,
        ),
    ];
  };

  /// The archive's answer: who said anything since a time.
  static List<({String call, int tsMs, String net})> Function(int sinceMs)
      archiveSince = (since) => XprsArchive.instance
          .activeSince(since, limit: max, nowMs: nowMs());
  static int Function() nowMs = () => DateTime.now().millisecondsSinceEpoch;

  /// The callsign of the person proven to be behind an address of another
  /// network (XprsPeople.ownerOf), or null.
  static String? Function(String foreign) personOf = WappDelivery.personOf;

  /// Whether the archive is open yet. Until it is, the day holds only who is
  /// heard now, and that answer is not kept: a screen asking a few seconds
  /// later gets the day as soon as the archive opens, not a minute later.
  static bool Function() archiveReady = () => XprsArchive.instance.ready;

  /// Who "me" is here: this device's callsign (X3) and the person using it
  /// (the profile, X1). Both say things into this archive, and nobody counts
  /// themselves among the people they can reach. Mesh lists the profile as
  /// "This phone"; counting it too made All one short of the 24 h pill.
  static Iterable<String> Function() me = () => [
        DeviceIdentity.instance.callsign,
        ProfileService.instance.activeProfile?.callsign ?? '',
      ];

  static XprsActivityNow? _last;

  /// The answer, at most [fresh] old.
  static XprsActivityNow now() {
    final t = nowMs();
    final was = _last;
    if (was != null && t - was.atMs < fresh.inMilliseconds) return was;
    final ans = compute(t);
    _last = archiveReady() ? ans : null;
    return ans;
  }

  /// Forget the cached answer (tests, a profile switch).
  static void reset() => _last = null;

  /// The network and the kind of [call], as its callsign and what brought it
  /// in ([carriedNet], empty for none) say; null for nobody: a group, a
  /// torrent, a string that is no callsign.
  static ({String net, String kind})? who(String call, {String carriedNet = ''}) {
    final foreign = xprsNetworkOf(call);
    if (foreign != null) return (net: foreign, kind: '');
    if (!xprsIsCallsignShaped(call)) return null;
    // A torrent has a key and a callsign, and says things: it is still an
    // address people share files under, not somebody to reach.
    if (call.startsWith('X6')) return null;
    final k = xprsKindOf(call);
    if (k == null || k == XprsKind.foreign) return null;
    if (carriedNet.isNotEmpty && carriedNet != kXprsNetwork) {
      return (net: carriedNet, kind: '');
    }
    return (net: kXprsNetwork, kind: xprsKindWord(k));
  }

  static String _bare(String c) {
    final s = c.trim().toUpperCase();
    // An e-mail address is whole; a callsign loses its device suffix.
    return s.contains('@') ? s : s.split('-').first;
  }

  /// The answer at [t], uncached.
  static XprsActivityNow compute(int t) {
    final self = {
      for (final c in me())
        if (c.trim().isNotEmpty) _bare(c),
    };
    final rows = <String, XprsActive>{};
    for (final r in archiveSince(t - day.inMilliseconds)) {
      final c = _bare(r.call);
      if (self.contains(c)) continue;
      final w = who(c, carriedNet: r.net);
      if (w == null) continue;
      final ts = r.tsMs > t ? t : r.tsMs;
      final had = rows[c];
      if (had != null && had.tsMs >= ts) continue;
      rows[c] = XprsActive(
          call: c,
          tsMs: ts,
          net: w.net,
          kind: w.kind,
          // On another network nobody is announced: minutes-old words are
          // somebody heard now.
          online: w.net != kXprsNetwork && t - ts <= heardNow.inMilliseconds);
    }
    // Heard now on XPRS: a packet of their own was heard, or their address
    // is announced and they said something today. An announce alone is not
    // somebody active.
    for (final o in onlineCalls()) {
      final c = _bare(o.call);
      if (self.contains(c)) continue;
      final had = rows[c];
      if (had != null) {
        if (had.isXprs) rows[c] = had._at(t, online: true);
        continue;
      }
      if (!o.heard) continue;
      final w = who(c);
      if (w == null || w.net != kXprsNetwork) continue;
      rows[c] = XprsActive(call: c, tsMs: t, net: w.net, kind: w.kind, online: true);
    }
    // One person, counted once: a node whose person is active on XPRS is
    // that person.
    rows.removeWhere((c, r) {
      if (r.isXprs) return false;
      // The number of a pager is whom words were for: nobody was heard there.
      if (xprsNetworkRules(r.net).oneWay) return true;
      final person = personOf(c);
      return person != null && (rows[_bare(person)]?.isXprs ?? false);
    });
    final list = rows.values.toList()..sort((a, b) => b.tsMs.compareTo(a.tsMs));
    return XprsActivityNow(atMs: t, day: list);
  }
}

/// One answer: everybody active in the last day, newest first, each with
/// their network, what they are and whether they are heard now.
class XprsActivityNow {
  XprsActivityNow({required this.atMs, required this.day})
      : online = {
          for (final r in day)
            if (r.online && r.inReach) r.call,
        },
        reachCount = day.where((r) => r.inReach).length,
        byNet = _tally(day, (r) => r.net),
        byKind = _tally(day.where((r) => r.isXprs), (r) => r.kind);

  final int atMs;
  final List<XprsActive> day;

  /// Heard now, of those in reach.
  final Set<String> online;

  /// How many of the day a message can get to: the one number of a
  /// headline. Everybody on XPRS and on the networks on the air.
  final int reachCount;

  /// How many of the day on each network, XPRS among them, most first.
  final Map<String, int> byNet;

  /// How many of the day on XPRS are each kind (`user`, `station`, `bot`,
  /// `device`).
  final Map<String, int> byKind;

  int get onlineCount => online.length;

  /// Everybody listed, those out of reach too.
  int get dayCount => day.length;

  int get xprsCount => byNet[kXprsNetwork] ?? 0;

  static Map<String, int> _tally(Iterable<XprsActive> rows, String Function(XprsActive) of) {
    final n = <String, int>{};
    for (final r in rows) {
      n[of(r)] = (n[of(r)] ?? 0) + 1;
    }
    final keys = n.keys.toList()..sort((a, b) => n[b]!.compareTo(n[a]!));
    return {for (final k in keys) k: n[k]!};
  }

  /// What a screen is handed: the totals, by network (each with its name and
  /// whether it is added to the reach) and by kind.
  Map<String, Object> totals() => {
        'online': onlineCount,
        'reach': reachCount,
        'day': dayCount,
        'nets': [
          for (final e in byNet.entries)
            {
              'id': e.key,
              'name': xprsNetworkRules(e.key).name,
              'n': e.value,
              'reach': xprsNetworkRules(e.key).inReach,
            },
        ],
        'kinds': byKind,
      };
}
