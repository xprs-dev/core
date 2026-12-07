// Who is on the network, in the two numbers a person asks about, decided once:
//
//   online now  - heard in the last few minutes (RnsService.xprsPresence: the
//                 announce and air rules, replayed hub tables excluded);
//   last 24 h   - said anything, signed with a time in the last day, as this
//                 station's archive holds it (`newest`, per author), plus
//                 everybody online now.
//
// Every screen that shows "how many" reads this: the launcher's card and the
// Mesh wapp (through hal_station_read {"get":"active"}). Before it, the card
// counted presence, the Mesh map counted its own table of every station it
// had ever read an announcement of, and the two disagreed by an order of
// magnitude with nothing saying why. Anything older than a day is history:
// an archiver keeps it, and a search asks the archivers (12.9.4), but no list
// or count here is built from it.
//
// Groups (X5) are addresses, not anybody, and another network's nodes (MT,
// MC) are not ours to count: xprsKindOf decides both, as everywhere.
import '../../profile/device_identity.dart';
import '../../profile/profile_service.dart';
import '../reticulum/rns_service.dart';
import 'xprs_archive.dart';
import 'xprs_callsign.dart';
import 'xprs_presence.dart';

class XprsActivity {
  XprsActivity._();

  /// What "active" means.
  static const Duration day = Duration(hours: 24);

  /// How long one answer stands: the day's count moves by minutes, and a
  /// screen asking again within this reads the same answer.
  static const Duration fresh = Duration(minutes: 1);

  /// The most callsigns one answer carries (a phone's day, bounded).
  static const int max = 5000;

  /// Test seams: the presence and the archive's answer.
  static Iterable<String> Function() onlineCalls = () => [
        for (final d in RnsService.instance.xprsPresence()) d.callsign,
      ];
  static List<({String call, int tsMs})> Function(int sinceMs) archiveSince =
      (since) => XprsArchive.instance
          .activeSince(since, limit: max, nowMs: nowMs());
  static int Function() nowMs = () => DateTime.now().millisecondsSinceEpoch;

  /// Whether the archive is open yet. Until it is, the day holds only who is
  /// online now, and that answer is not kept: a screen asking a few seconds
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

  static bool _counts(String call) {
    // A string that cannot be a callsign at all is nobody (a garbage f:).
    if (!xprsIsCallsignShaped(call)) return false;
    final k = xprsKindOf(call);
    return k != null && k != XprsKind.foreign;
  }

  static String _bare(String c) => c.trim().toUpperCase().split('-').first;

  /// The answer at [t], uncached.
  static XprsActivityNow compute(int t) {
    final self = {
      for (final c in me())
        if (c.trim().isNotEmpty) _bare(c),
    };
    bool counts(String c) => _counts(c) && !self.contains(c);
    final online = <String>{
      for (final c in onlineCalls())
        if (counts(_bare(c))) _bare(c),
    };
    final dayMap = <String, int>{};
    for (final r in archiveSince(t - day.inMilliseconds)) {
      final c = _bare(r.call);
      if (!counts(c)) continue;
      final ts = r.tsMs > t ? t : r.tsMs;
      if ((dayMap[c] ?? -1) < ts) dayMap[c] = ts;
    }
    // Online now is active today, heard this minute.
    for (final c in online) {
      dayMap[c] = t;
    }
    final rows = dayMap.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    return XprsActivityNow(
      atMs: t,
      online: online,
      day: [for (final e in rows) (call: e.key, tsMs: e.value)],
    );
  }
}

/// One answer: who is online now, and who was active in the last day
/// (newest first, online ones included, each with when).
class XprsActivityNow {
  final int atMs;
  final Set<String> online;
  final List<({String call, int tsMs})> day;
  const XprsActivityNow({required this.atMs, required this.online, required this.day});

  int get onlineCount => online.length;
  int get dayCount => day.length;
}
