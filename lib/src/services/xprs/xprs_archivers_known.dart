/*
 * xprs_archivers_known — the archivers this station knows of, from the cache
 * every station keeps (XPRS.md 13.0.5).
 *
 * Each archiver says what it offers on `t:service` (`serve:`, `count:`,
 * `room:`, `size:`) and what keeps it going on its own `t:observation`
 * (`source:`, `backup:`, `uplink:`, `plan:`, `uptime:`, `lifetime:`, `bw:`).
 * Every station keeps the newest of each per archiver (kXprsCoreFollowedKinds,
 * xprsIsArchiverObservation), and an answer to `cmd:history kind:service`
 * carries both, so this list is read from the archive, never asked of each
 * archiver in turn.
 *
 * [XprsKnownArchiver.from] and [xprsCompareArchivers] are pure, so the order a
 * station chooses in (13.0.4, 13.0.5) is tested without a store.
 */
library;

import 'dart:async';

import 'package:reticulum/reticulum.dart' show NostrCrypto;

import '../../geo/xprs_country.dart';
import '../reticulum/rns_service.dart';
import 'xprs_archive.dart';
import 'xprs_archive_policy.dart';
import 'xprs_conditions.dart';
import 'xprs_directory.dart';
import 'xprs_distance.dart' show xprsMetres, xprsMetresOf;
import 'xprs_shared_position.dart' show xprsParseLatLon;
import 'xprs_monitor.dart';
import 'xprs_packet.dart';
import 'xprs_presence.dart' show XprsKind, xprsKindOf;
import 'xprs_station_policy.dart';
import 'xprs_vocab.dart';
import '../../util/observable.dart';

/// An announcement older than this is stale (13.0.5: three missed hourly
/// announcements).
const Duration kXprsArchiverStaleAfter = Duration(hours: 3);

class XprsKnownArchiver {
  const XprsKnownArchiver({
    required this.callsign,
    required this.announcedMs,
    this.serve = const [],
    this.count,
    this.room = true,
    this.sizeBytes,
    this.source,
    this.backup,
    this.uplink,
    this.plan,
    this.uptime,
    this.lifetime,
    this.bwBytesPerS,
    this.stale = false,
    this.pos,
    this.accM = 0,
  });

  /// How far [pos] may be off (`acc:`, metres; 0: not said).
  final int accM;

  /// The place [pos] names, or null.
  ({double lat, double lon})? get at =>
      pos == null ? null : xprsParseLatLon(pos!);

  /// Metres from [here] to it, or null when either place is unknown.
  int? metresFrom(({double lat, double lon})? here) {
    final a = at;
    return here == null || a == null ? null : xprsMetres(here, a);
  }

  /// The three marks a person choosing an archiver reads (13.0.4, 13.0.5):
  ///
  /// - power: keeps running through a power cut on something other than a
  ///   phone's own battery (`backup:ups`, or a source other than the grid);
  /// - internet: a line that is not metered (`uplink:` lan, wifi or
  ///   satellite, and a plan other than `limited`);
  /// - storage: taking new stations and at least [kXprsRoomyBytes] free.
  ///
  /// Unknown is not a yes: a mark it did not state is off.
  ({bool power, bool internet, bool storage}) get marks => (
        power: backup == 'ups' ||
            (source != null && source != 'grid' && backup != 'battery'),
        internet: const {'lan', 'wifi', 'satellite'}.contains(uplink) &&
            plan != 'limited',
        storage: room && (sizeBytes ?? 0) >= kXprsRoomyBytes,
      );

  /// How many of [marks] are on, 0 to 3.
  int get markCount =>
      [marks.power, marks.internet, marks.storage].where((b) => b).length;

  /// Where it says it is (`pos:` on its observation, 13.0.5), or null.
  final String? pos;

  /// The country [pos] falls in (xprs_country.dart), or null: no place
  /// said, or out at sea.
  XprsCountry? get country => xprsCountryOfPos(pos);

  final String callsign;

  /// The newest `ts:` of its two packets.
  final int announcedMs;
  final List<String> serve;
  final int? count;

  /// False only on `room:no` (13.0.2).
  final bool room;

  /// `size:`: free space it still offers (13.0.5).
  final int? sizeBytes;
  final String? source, backup, uplink, plan;
  final String? uptime, lifetime;

  /// `bw:` as bytes per second, measured by the archiver.
  final int? bwBytesPerS;
  final bool stale;

  /// Keeps running when the grid fails: a source other than the grid, or a
  /// backup other than none (13.0.4). Unknown is not a yes.
  bool get survivesOutage =>
      (source != null && source != 'grid') ||
      (backup != null && backup != 'none');

  /// 13.0.4's uplink order: satellite, then a wired or Wi-Fi line, then
  /// cellular; anything else or unstated last.
  int get uplinkRank => switch (uplink) {
        'satellite' => 3,
        'lan' || 'wifi' => 2,
        'cellular' => 1,
        _ => 0,
      };

  /// 13.0.4's order as one number for a choice that keeps its archiver:
  /// surviving an outage, then the uplink, then an unlimited plan. Free
  /// space and speed are left to [xprsCompareArchivers], for a person
  /// comparing; a station does not swap archivers over a gigabyte.
  int get rank => xprsConditionsRank(
      source: source, backup: backup, uplink: uplink, plan: plan);

  /// The newest [service] and [observation] of one station, read together.
  /// Null when [service] does not claim `serve:archive`.
  ///
  /// [identity] is its newest `t:identity`: where a station says its place
  /// (6.2.1, digits hidden as its owner chose), read when the observation
  /// says none.
  static XprsKnownArchiver? from(XprsPacket service, XprsPacket? observation,
      {required int nowMs, XprsPacket? identity}) {
    if (service.type != 'service') return null;
    final serve = xprsServices(service);
    if (!serve.contains('archive')) return null;
    final call = (service['f'] ?? '').trim().toUpperCase();
    if (call.isEmpty) return null;
    final obs = observation != null &&
            (observation['f'] ?? '').trim().toUpperCase() == call &&
            xprsIsArchiverObservation(observation)
        ? observation
        : null;
    final sMs = xprsParseTs(service['ts']) ?? 0;
    final oMs = obs == null ? 0 : xprsParseTs(obs['ts']) ?? 0;
    final at = sMs > oMs ? sMs : oMs;
    // The observation first (it is the fuller one), then the announcement,
    // which is what a station far away hears (13.0.4 on `t:service`).
    String? o(String k) {
      for (final v in [obs?[k]?.trim(), service[k]?.trim()]) {
        if (v != null && v.isNotEmpty && v != '-') return v;
      }
      return null;
    }

    return XprsKnownArchiver(
      callsign: call,
      announcedMs: at,
      serve: serve,
      count: int.tryParse(service['count'] ?? ''),
      room: (service['room'] ?? obs?['room'] ?? '').trim() != 'no',
      sizeBytes: xprsParseBytes(service['size']),
      source: o('source'),
      backup: o('backup'),
      uplink: o('uplink'),
      plan: o('plan'),
      uptime: o('uptime'),
      lifetime: o('lifetime'),
      // Only a data rate: a radio's `bw:125kHz` is not an internet speed.
      bwBytesPerS: (o('bw') ?? '').endsWith('/s') ? xprsParseBytes(o('bw')) : null,
      stale: nowMs - at > kXprsArchiverStaleAfter.inMilliseconds,
      pos: o('pos') ?? _posOf(identity, call) ?? _heardPos(call),
      accM: xprsMetresOf(o('acc')) ?? 0,
    );
  }
}

/// Where [call] was last heard to say it is (XprsMonitor), or null.
String? _heardPos(String call) {
  final v = XprsMonitor.instance.stationOf(call)?.pos ?? '';
  return v.contains(',') ? v : null;
}

/// [p]'s `pos:` when [p] is [call]'s own and says a place.
String? _posOf(XprsPacket? p, String call) {
  if (p == null || (p['f'] ?? '').trim().toUpperCase() != call) return null;
  final v = (p['pos'] ?? '').trim();
  return v.isEmpty || v == '-' ? null : v;
}

/// One archiver's announcements, newest first, read as one: the newest as it
/// is, with each fact that takes turns (kXprsServiceFragments) from the
/// newest announcement that carried it (13.0.5, as 6.3.2 for identities).
/// `acc:` comes with the `pos:` it was sent with.
XprsPacket xprsMergeServices(List<XprsPacket> newestFirst) {
  var out = newestFirst.first;
  for (final f in kXprsServiceFragments) {
    if (out.has(f)) continue;
    for (final older in newestFirst.skip(1)) {
      if (!older.has(f)) continue;
      out = out.with_(f, older[f]!);
      if (f == 'pos' && older.has('acc')) out = out.with_('acc', older['acc']!);
      break;
    }
  }
  return out;
}

/// Free space from which an archiver counts as roomy ([XprsKnownArchiver.marks]).
const int kXprsRoomyBytes = 1 << 30;

/// The order a station chooses archivers in (13.0.4, 13.0.5), best first:
/// fresh before stale, room before `room:no`, then surviving an outage, the
/// uplink, an unlimited plan, free space, speed, and the newest announcement.
int xprsCompareArchivers(XprsKnownArchiver a, XprsKnownArchiver b) {
  int by<T extends Comparable<T>>(T x, T y) => y.compareTo(x);
  int flag(bool x, bool y) => x == y ? 0 : (x ? -1 : 1);
  final checks = [
    flag(!a.stale, !b.stale),
    flag(a.room, b.room),
    flag(a.survivesOutage, b.survivesOutage),
    by(a.uplinkRank, b.uplinkRank),
    flag(a.plan == 'unlimited', b.plan == 'unlimited'),
    by(a.sizeBytes ?? 0, b.sizeBytes ?? 0),
    by(a.bwBytesPerS ?? 0, b.bwBytesPerS ?? 0),
    by(a.announcedMs, b.announcedMs),
  ];
  for (final c in checks) {
    if (c != 0) return c;
  }
  return a.callsign.compareTo(b.callsign);
}

/// Every archiver in this station's cache, best first. [limit] bounds the
/// announcements read; each archiver costs two more indexed reads.
///
/// The answer is kept per [limit] until an announcement is filed
/// ([xprsArchiverNews]) or for [kXprsKnownArchiversKeep]: a visitor's
/// request read it every time (MediaFetch, the map sources), 130 to 190 ms
/// on a phone's main isolate (app performance.md 8.44). What changes
/// without a new announcement (an observation, an archiver going stale) is
/// a minute late at most.
///
/// One list for everybody: kept apart for each length asked for, the map
/// sources and the files read theirs here although the whole one was at hand
/// (168 ms, TANK2, 2027-01-01).
List<XprsKnownArchiver> xprsKnownArchivers({int? nowMs}) {
  final archive = XprsArchive.instance;
  if (!archive.ready) return const [];
  final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
  _knownWatch ??= () {
    void drop() {
      if (!XprsArchive.instance.readsOffThread) _known = null;
    }

    xprsArchiverNews.addListener(drop);
    return drop;
  }();
  final kept = _known;
  if (kept != null &&
      kept.news == xprsArchiverNews.value &&
      kept.opened == archive.opened &&
      (now - kept.atMs).abs() < kXprsKnownArchiversKeep.inMilliseconds) {
    return kept.list;
  }
  // An answer of this archive, only older or before the last announcement: it
  // goes on while the new one is read on the archive's thread. Read here it was
  // 90 to 220 ms in the middle of whatever asked (TANK2, 2027-01-01). The
  // first one too: whoever asked while the other thread had it nearly done
  // read it here beside it, 487 ms (2027-01-02). Until it is there nobody is
  // known; who needs the list waits for [xprsKnownArchiversLater].
  if (archive.readsOffThread) {
    if (!_reading) {
      _reading = true;
      unawaited(xprsKnownArchiversLater()
          .then<void>((_) {}, onError: (_) {})
          .whenComplete(() => _reading = false));
    }
    return kept != null && kept.opened == archive.opened ? kept.list : const [];
  }
  final list = List<XprsKnownArchiver>.unmodifiable(_readKnown(archive, now, _knownRows));
  _known = (list: list, atMs: now, news: xprsArchiverNews.value, opened: archive.opened);
  return list;
}

/// How long [xprsKnownArchivers] keeps an answer with no announcement filed.
const Duration kXprsKnownArchiversKeep = Duration(minutes: 1);

/// The announcements one list is made from.
const int _knownRows = 500;

bool _reading = false;
({List<XprsKnownArchiver> list, int atMs, int news, int opened})? _known;
void Function()? _knownWatch;

/// Forgets what [xprsKnownArchivers] and [xprsArchiverMetered] keep (a test
/// that swaps the archive).
void xprsForgetKnownArchivers() {
  _known = null;
  _later = null;
  _metered.clear();
}

/// [xprsKnownArchivers] read on the archive's own thread, for whoever can wait:
/// beside a busy disk that read held the main isolate of n5 for a second
/// (app performance.md 8.66). The answer is kept for the other one too.
///
/// Who asks while it is being read waits for the same answer: at a start the
/// look for a world map read the list again beside the thread that had it
/// nearly done (426 ms, TANK2, app performance.md 8.69).
Future<List<XprsKnownArchiver>> xprsKnownArchiversLater({int? nowMs}) {
  final archive = XprsArchive.instance;
  if (!archive.ready) return Future.value(const []);
  final news = xprsArchiverNews.value, opened = archive.opened;
  final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
  final kept = _known;
  if (kept != null &&
      kept.news == news &&
      kept.opened == opened &&
      (now - kept.atMs).abs() < kXprsKnownArchiversKeep.inMilliseconds) {
    return Future.value(kept.list);
  }
  final running = _later;
  if (running != null && running.news == news && running.opened == opened) {
    return running.list;
  }
  final list = _readKnownLater(archive, now, news, opened);
  final mine = _later = (list: list, news: news, opened: opened);
  void done() {
    if (_later == mine) _later = null;
  }

  return list.whenComplete(done);
}

({Future<List<XprsKnownArchiver>> list, int news, int opened})? _later;

Future<List<XprsKnownArchiver>> _readKnownLater(
    XprsArchive archive, int now, int news, int opened) async {
  final byCall = _byArchiver(await archive.queryLater(types: const ['service'], limit: _knownRows));
  final out = <XprsKnownArchiver>[];
  for (final MapEntry(key: f, value: rows) in byCall.entries) {
    final o = await archive.queryLater(from: f, types: const ['observation'], limit: 1);
    final i = await archive.queryLater(from: f, types: const ['identity'], limit: 1);
    if (_knownOf(rows, o, i, now) case final k?) out.add(k);
  }
  if (opened != archive.opened) return const []; // another file meanwhile
  final list = List<XprsKnownArchiver>.unmodifiable(out..sort(xprsCompareArchivers));
  _known = (list: list, atMs: now, news: news, opened: opened);
  return list;
}

/// The announcements by archiver, newest first: the newest says what every
/// announcement carries, the older ones the facts that take turns.
Map<String, List<XprsPacket>> _byArchiver(List<Map<String, dynamic>> rows) {
  final byCall = <String, List<XprsPacket>>{};
  for (final r in rows) {
    final s = XprsPacket.parse(r['wire'] as String? ?? '');
    final f = (s?['f'] ?? '').trim().toUpperCase();
    if (s != null && f.isNotEmpty) (byCall[f] ??= []).add(s);
  }
  return byCall;
}

XprsKnownArchiver? _knownOf(List<XprsPacket> services, List<Map<String, dynamic>> observation,
    List<Map<String, dynamic>> identity, int now) {
  XprsPacket? first(List<Map<String, dynamic>> r) =>
      r.isEmpty ? null : XprsPacket.parse(r.first['wire'] as String);
  return XprsKnownArchiver.from(xprsMergeServices(services), first(observation),
      nowMs: now, identity: first(identity));
}

List<XprsKnownArchiver> _readKnown(XprsArchive archive, int now, int limit) {
  final byCall = _byArchiver(archive.query(types: const ['service'], limit: limit));
  final out = [
    for (final MapEntry(key: f, value: rows) in byCall.entries)
      if (_knownOf(
              rows,
              archive.query(from: f, types: const ['observation'], limit: 1),
              archive.query(from: f, types: const ['identity'], limit: 1),
              now)
          case final k?)
        k
  ];
  out.sort(xprsCompareArchivers);
  return out;
}

/// An archiver this device heard itself, as opposed to one it only knows from
/// the cache: on a bearer of its own (XprsMonitor), or announced on Reticulum
/// by a station that has also claimed `serve:archive` in a `t:service` of its
/// own (a relay announcement alone says "mains power and an uplink", not "I
/// archive"). What the automatic choice offers (12.3) and what the Archiver
/// page shows as heard; one list, so the two cannot disagree.
class XprsArchiverHeard {
  const XprsArchiverHeard({
    required this.callsign,
    required this.lastMs,
    required this.bearer,
    this.uptimeS = 0,
    this.uptime,
    this.count,
    this.room = true,
  });

  final String callsign;
  final int lastMs;

  /// The bearer it was last heard on; `rns` for Reticulum.
  final String bearer;
  final int uptimeS;

  /// `uptime:` as the station wrote it, when heard on a bearer.
  final String? uptime;
  final int? count;
  final bool room;
}

/// Every sighting of an archiver: one per bearer table, so a callsign heard
/// both on a radio and on Reticulum appears twice. The choice needs that to
/// tell an archiver reachable only by radio from one it can reach anywhere
/// (12.3); a list for a person keeps the freshest per callsign.
List<XprsArchiverHeard> xprsArchiversHeard() => [
      for (final st in XprsMonitor.instance.stations.values)
        if (st.services.contains('archive'))
          XprsArchiverHeard(
            callsign: st.callsign.trim().toUpperCase(),
            lastMs: st.lastMs,
            bearer: st.bearer,
            uptimeS: xprsUptimeSeconds(st.uptime),
            uptime: st.uptime,
            count: st.count,
            room: st.room != 'no',
          ),
      for (final a in RnsService.instance.announcedArchivers())
        if (XprsDirectoryConsumer.instance.archiveClaimMs(a.callsign) != null)
          XprsArchiverHeard(
            callsign: a.callsign.trim().toUpperCase(),
            lastMs: a.lastSeenMs,
            bearer: 'rns',
            uptimeS: a.uptimeS,
            uptime: a.uptimeS > 0 ? xprsFmtDuration(a.uptimeS) : null,
          ),
    ];

/// Where [call] last said it is (`pos:`): what this station heard it say
/// (XprsMonitor), else its newest stored identity or observation with one.
/// One map lookup, then one indexed read; for a page that opens, not a hot
/// path.
String? xprsPosOfStation(String call) {
  final c = call.trim().toUpperCase();
  final heard = _heardPos(c);
  if (heard != null) return heard;
  final archive = XprsArchive.instance;
  if (!archive.ready) return null;
  for (final r in archive.query(
      from: c, types: const ['identity', 'observation'], limit: 6)) {
    final pos = _posOf(XprsPacket.parse(r['wire'] as String? ?? ''), c);
    if (pos != null) return pos;
  }
  return null;
}

/// The country [call] said it is in ([xprsPosOfStation]), or null.
XprsCountry? xprsCountryOfStation(String call) =>
    xprsCountryOfPos(xprsPosOfStation(call));

/// The stations a world map is asked of (WebChatApi.borrowMaps), in order:
/// the archivers this device chose ([chosen], `xprsArchivers`), then the
/// ones it knows from their announcements in choosing order ([known],
/// [xprsKnownArchivers]). docs/archiver.md: what this device did not hear
/// itself is asked of the archivers, never read off the heard table. An
/// archiver is a station (XPRS.md 12, "The archiver is a station"): a
/// person's `X1` that once announced `serve:archive` is not asked.
List<String> xprsMapSources({required List<String> chosen, required List<String> known}) {
  final out = <String>[];
  for (final c in [...chosen, ...known]) {
    final b = NostrCrypto.bareCallsign(c).trim().toUpperCase();
    if (b.isEmpty || out.contains(b) || xprsKindOf(b) != XprsKind.station) continue;
    out.add(b);
  }
  return out;
}

/// Rises when an archiver becomes known: a `t:service` claiming
/// `serve:archive` filed for the first time ([xprsNoteFiledService]). What
/// waits on the archivers (a station with no world map, nobody to ask yet)
/// listens to this rather than to a clock.
final Observable<int> xprsArchiverNews = Observable(0);

/// Feed one packet the archive filed for the first time.
void xprsNoteFiledService(XprsPacket p) {
  if (p.type != 'service') return;
  if (!(p['serve'] ?? '').split(',').any((s) => s.trim() == 'archive')) return;
  xprsArchiverNews.value = xprsArchiverNews.value + 1;
}

/// Whether [call]'s newest observation says it is on a metered link
/// (13.0.5: `uplink:cellular` or `plan:limited`). Unknown is not metered.
/// One keyed read.
/// Kept a minute per callsign, as [xprsKnownArchivers]: asked for each
/// archiver of each attachment.
bool xprsArchiverMetered(String call) {
  final archive = XprsArchive.instance;
  final c = call.trim().toUpperCase();
  if (!archive.ready || c.isEmpty) return false;
  final now = DateTime.now().millisecondsSinceEpoch;
  final kept = _metered[c];
  if (kept != null &&
      kept.opened == archive.opened &&
      (now - kept.atMs).abs() < kXprsKnownArchiversKeep.inMilliseconds) {
    return kept.metered;
  }
  return _keepMetered(
      c, archive.query(from: c, types: const ['observation'], limit: 1));
}

/// Look [calls] up on the reading thread of the archive, for whoever can wait:
/// [xprsArchiverMetered] answers from memory afterwards.
Future<void> xprsWarmMetered(Iterable<String> calls) async {
  final archive = XprsArchive.instance;
  if (!archive.ready || !archive.readsOffThread) return;
  for (final call in calls.toList()) {
    final c = call.trim().toUpperCase();
    final kept = _metered[c];
    if (c.isEmpty ||
        (kept != null &&
            kept.opened == archive.opened &&
            (DateTime.now().millisecondsSinceEpoch - kept.atMs).abs() <
                kXprsKnownArchiversKeep.inMilliseconds)) {
      continue;
    }
    final opened = archive.opened;
    final rows = await archive
        .queryLater(from: c, types: const ['observation'], limit: 1);
    if (opened != archive.opened) return;
    _keepMetered(c, rows);
  }
}

bool _keepMetered(String c, List<Map<String, dynamic>> o) {
  if (_metered.length >= 256) _metered.clear();
  final p = o.isEmpty ? null : XprsPacket.parse(o.first['wire'] as String? ?? '');
  final metered = p != null &&
      ((p['uplink'] ?? '').trim().toLowerCase() == 'cellular' ||
          (p['plan'] ?? '').trim().toLowerCase() == 'limited');
  _metered[c] = (
    metered: metered,
    atMs: DateTime.now().millisecondsSinceEpoch,
    opened: XprsArchive.instance.opened
  );
  return metered;
}

final Map<String, ({bool metered, int atMs, int opened})> _metered = {};

/// A person's declared archivers ([calls], in their order) as the ones to
/// ask first and the ones to ask last: an archiver on a metered link (a
/// phone on mobile data, the person's own among them) is a last resort,
/// whatever its place in the list (archiver.md, "Attachments of public
/// messages": the best-connected first).
({List<String> first, List<String> last}) xprsArchiversByLink(
    Iterable<String> calls,
    {bool Function(String call) metered = xprsArchiverMetered}) {
  final first = <String>[], last = <String>[];
  for (final c in calls) {
    final u = c.trim().toUpperCase();
    if (u.isEmpty || first.contains(u) || last.contains(u)) continue;
    (metered(u) ? last : first).add(u);
  }
  return (first: first, last: last);
}
