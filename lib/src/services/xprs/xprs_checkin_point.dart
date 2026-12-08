/// A check-in point given by this station itself (`XPRS.md` 11.9.1): a phone,
/// a desktop or a Linux server as an ESP32 is, set up by its owners with
/// `cmd:set` from wherever they are.
///
/// The Check-in wapp used to be the point: its copy on a phone answered
/// `cmd:checkin` as the person, so only somebody holding a phone running it
/// could give check-ins, a server never could, and an owner could not set one
/// up from afar. Now the point is a station setting like `serve:`; this class
/// holds it, decides an ask, and builds the certificate and the standing
/// announcement, in exactly the words and order of the wapp's `ci.c` (which
/// the firmware compiles too), so a check-in is the same packet whoever gives
/// it.
///
/// Pure apart from injected persistence; signing and airing are the caller's
/// (XprsHistoryServer answers the ask, MeshService renews the announcement on
/// its minute pass).
library;

import 'xprs_packet.dart';

/// The keys of 11.9.1 on `cmd:set`. A `cmd:set` with `state:` is a device
/// being switched (11.7), never a check-in point.
const Set<String> kXprsCheckinKeys = {'tag', 'file', 'm', 'title', 'until'};

/// Does [cmd] set the check-in point (11.9.1)?
bool xprsIsCheckinSet(XprsPacket cmd) =>
    cmd.type == 'command' &&
    cmd['cmd'] == 'set' &&
    !cmd.has('state') &&
    kXprsCheckinKeys.any(cmd.has);

/// The point's title on the air (ci.h CI_POINT_TITLE).
const String kXprsCheckinPointTitle = 'check-ins-open';

/// The ask's age window and the clock skew allowed (ci.h CI_FRESH_S/SKEW_S).
const int _freshS = 300, _skewS = 120;

/// How long an announcement is good for, and how often it is renewed
/// (the wapp's POINT_FOR_S / POINT_EVERY_S).
const int kXprsCheckinPointForS = 3600, kXprsCheckinPointEveryS = 900;

/// The point as its owners set it.
class XprsCheckinSettings {
  final bool open;
  final String kind; // a kind-of-place label, '' for none
  final bool inPerson;
  final String badge; // <digest>.<ext>, '' for none
  final String welcome;
  final String eventTitle; // a label, '' for none
  final String eventUntil; // ts, '' for none
  final String eventBadge;

  const XprsCheckinSettings({
    this.open = false,
    this.kind = '',
    this.inPerson = true,
    this.badge = '',
    this.welcome = '',
    this.eventTitle = '',
    this.eventUntil = '',
    this.eventBadge = '',
  });

  /// The labels the announcement and `tag:` carry: `checkin,park,in-person`.
  String get tags => !open
      ? 'none'
      : ['checkin', if (kind.isNotEmpty) kind, if (inPerson) 'in-person']
          .join(',');

  /// The event running at [ts] (a wire `ts:`), or null.
  bool eventRuns(String ts) =>
      eventTitle.isNotEmpty &&
      eventUntil.isNotEmpty &&
      eventUntil.compareTo(ts) > 0;

  /// The keys [cmd] carries applied over these (absent = unchanged).
  XprsCheckinSettings merge(XprsPacket cmd) {
    var open = this.open, kind = this.kind, inPerson = this.inPerson;
    final tag = cmd['tag'];
    if (tag != null) {
      final words = tag
          .split(',')
          .map((w) => xprsCheckinLabel(w))
          .where((w) => w.isNotEmpty)
          .toList();
      open = words.contains('checkin');
      inPerson = words.contains('in-person');
      kind = words.firstWhere((w) => w != 'checkin' && w != 'in-person',
          orElse: () => '');
    }
    final event = cmd['title'] != null || cmd['until'] != null;
    var badge = this.badge, eventBadge = this.eventBadge;
    final file = cmd['file'];
    if (file != null) {
      final ref = file == 'none' ? '' : xprsCheckinRef(file);
      if (event) {
        eventBadge = ref;
      } else {
        badge = ref;
      }
    }
    var title = eventTitle, until = eventUntil;
    if (cmd['title'] != null) title = xprsCheckinLabel(cmd['title']!);
    if (cmd['until'] != null) until = cmd['until']!;
    return XprsCheckinSettings(
      open: open,
      kind: kind,
      inPerson: inPerson,
      badge: badge,
      welcome: cmd['m'] ?? welcome,
      eventTitle: title,
      eventUntil: until,
      eventBadge: eventBadge,
    );
  }

  /// What IS, for a result: `tag:` `file:` and the running event.
  Map<String, String?> toKeys(String nowTs) {
    final runs = eventRuns(nowTs);
    return {
      'tag': tags,
      'file': badge,
      'title': runs ? eventTitle : null,
      'until': runs ? eventUntil : null,
    };
  }

  Map<String, dynamic> toJson() => {
        'open': open,
        'kind': kind,
        'inPerson': inPerson,
        'badge': badge,
        'welcome': welcome,
        'eventTitle': eventTitle,
        'eventUntil': eventUntil,
        'eventBadge': eventBadge,
      };

  factory XprsCheckinSettings.fromJson(Map<String, dynamic>? j) =>
      j == null
          ? const XprsCheckinSettings()
          : XprsCheckinSettings(
              open: j['open'] == true,
              kind: '${j['kind'] ?? ''}',
              inPerson: j['inPerson'] != false,
              badge: '${j['badge'] ?? ''}',
              welcome: '${j['welcome'] ?? ''}',
              eventTitle: '${j['eventTitle'] ?? ''}',
              eventUntil: '${j['eventUntil'] ?? ''}',
              eventBadge: '${j['eventBadge'] ?? ''}',
            );
}

/// Free text folded to a label, as ci_label: lowercase a-z 0-9, one `-`
/// between words, none at either end.
String xprsCheckinLabel(String text) {
  final b = StringBuffer();
  var dash = false;
  for (final r in text.toLowerCase().runes) {
    final c = String.fromCharCode(r);
    final alnum = (r >= 0x61 && r <= 0x7a) || (r >= 0x30 && r <= 0x39);
    if (alnum) {
      b.write(c);
      dash = false;
    } else if ((c == ' ' || c == '-' || c == '_') && b.isNotEmpty && !dash) {
      b.write('-');
      dash = true;
    }
  }
  var s = b.toString();
  while (s.endsWith('-')) {
    s = s.substring(0, s.length - 1);
  }
  return s;
}

/// A `<digest>.<ext>` reference from a `file:` value, '' when it is not one
/// (ci_ref_of).
String xprsCheckinRef(String token) {
  var t = token.startsWith('file:') ? token.substring(5) : token;
  if (t.contains(' ') || !t.contains('.')) return '';
  return t;
}

/// The radio a check-in was heard on, as `link:` (ci_link_of): '' for
/// anything not on the air or a local network.
String xprsCheckinLink(String bearer) {
  const ok = {
    'ble', 'lan', 'wifi', 'espnow', 'lora', 'halow', //
    'vhf', 'uhf', 'hf', 'cb', 'pmr'
  };
  final b = bearer.toLowerCase();
  if (b == 'ble5') return 'ble';
  return ok.contains(b) ? b : '';
}

/// The answer codes of ci.h.
class XprsCheckinCode {
  static const ok = 200, wait = 0, refused = 403, stale = 408;
  static const againLater = 429, noPlace = 500;
}

/// One ask, as the core heard it.
class XprsCheckinAsk {
  final String id, from, scope, sig, bearer, via;
  final bool inRange;
  final int rssi;
  final int ts; // epoch seconds, 0 when absent

  const XprsCheckinAsk({
    required this.id,
    required this.from,
    required this.scope,
    required this.sig,
    required this.bearer,
    this.via = '',
    required this.inRange,
    this.rssi = 0,
    required this.ts,
  });
}

/// ci_decide, word for word.
int xprsCheckinDecide(XprsCheckinAsk a,
    {required bool inPersonOnly, required int nowS, required bool today}) {
  if (a.sig == 'unverified') return XprsCheckinCode.wait;
  if (a.sig != 'verified') return XprsCheckinCode.refused;
  if (!a.inRange) return XprsCheckinCode.refused;
  if (a.scope != 'local' && a.scope != 'regional') {
    return XprsCheckinCode.refused;
  }
  if (inPersonOnly && a.scope != 'local') return XprsCheckinCode.refused;
  if (xprsCheckinLink(a.bearer).isEmpty) return XprsCheckinCode.refused;
  if (a.ts == 0) return XprsCheckinCode.stale;
  if (nowS > 0) {
    if (a.ts + _freshS < nowS) return XprsCheckinCode.stale;
    if (a.ts > nowS + _skewS) return XprsCheckinCode.stale;
  }
  if (today) return XprsCheckinCode.againLater;
  return XprsCheckinCode.ok;
}

/// ci_build_result: the certificate (200) or a refusal. Unsigned; null when
/// a certificate cannot be made (no place, or a relayed one whose route does
/// not fit).
String? xprsCheckinResultWire(String me, XprsCheckinAsk a,
    {required String nowTs,
    required int code,
    String badge = '',
    String title = '',
    String pos = ''}) {
  final room = XprsPacket.maxBytes - 65;
  final keys = <String, String?>{
    't': 'result',
    'f': me,
    'd': a.from,
    'ts': nowTs,
    'r': a.id,
    'code': '$code',
    'scope': a.scope == 'local' || a.scope == 'regional' ? a.scope : null,
  };
  if (XprsPacket.of(keys).encode().length > room) return null;
  if (code == XprsCheckinCode.ok) {
    if (pos.isEmpty) return null;
    bool opt(String k, String v) => _addIfRoom(keys, room, k, v);
    opt('link', xprsCheckinLink(a.bearer));
    if (!opt('pos', pos)) return null;
    if (a.via.isNotEmpty && !opt('route', a.via)) return null;
    opt('file', xprsCheckinRef(badge));
    opt('title', title);
    if (a.rssi != 0) opt('rssi', '${a.rssi}dBm');
  }
  return XprsPacket.of(keys).encode();
}

/// Add `k:v` to [keys] when [v] is set and the packet still fits [room]
/// characters; true when it went in.
bool _addIfRoom(Map<String, String?> keys, int room, String k, String v) {
  if (v.isEmpty) return false;
  keys[k] = v;
  if (XprsPacket.of(keys).encode().length <= room) return true;
  keys.remove(k);
  return false;
}

/// ci_build_point: the standing announcement, or null with no position.
String? xprsCheckinPointWire(String me, XprsCheckinSettings s,
    {required String nowTs, required String untilTs, required String pos}) {
  if (pos.isEmpty) return null;
  final keys = <String, String?>{
    't': 'event',
    'f': me,
    'ts': nowTs,
    'title': kXprsCheckinPointTitle,
    'tag': s.open ? s.tags : 'checkin',
    'until': untilTs,
  };
  final room = XprsPacket.maxBytes - 65;
  bool opt(String k, String v) => _addIfRoom(keys, room, k, v);

  // The place before the badge: a point is a place, and a badge that would
  // push it out of the packet is the one left off (the firmware's order).
  if (!opt('pos', pos)) return null;
  opt('file', s.badge);
  // m: runs to the end, whole: the core splits a long one into parts (6.6).
  keys['m'] = s.welcome;
  return XprsPacket.of(keys).encode();
}

/// The station's point: its settings, who checked in today, and the
/// certificates already given (a repeated ask gets the same bytes).
class XprsCheckinPoint {
  XprsCheckinPoint._();
  static final XprsCheckinPoint instance = XprsCheckinPoint._();

  Map<String, dynamic>? Function() load = () => null;
  void Function(Map<String, dynamic>) save = (_) {};

  XprsCheckinSettings? _s;
  XprsCheckinSettings get settings => _s ??= XprsCheckinSettings.fromJson(
      (load()?['settings'] as Map?)?.cast<String, dynamic>());

  /// When the point was last announced (epoch s), 0 for never.
  int announcedAt = 0;

  /// visitor -> local day number, and ask id -> signed certificate. Bounded:
  /// a point is visited by a few people a day.
  final Map<String, int> _today = {};
  final Map<String, String> _given = {};

  int given = 0, refused = 0;

  /// Is [p] a chaser's ask (11.9.1): `cmd:checkin`?
  static bool isAsk(XprsPacket p) =>
      p.type == 'command' && p['cmd'] == 'checkin';

  /// Apply an owner's accepted `cmd:set` (XprsDeviceAdmin decided it).
  /// True when the point opened, closed or changed what it announces, so
  /// the caller announces at once.
  bool apply(XprsPacket cmd) {
    final before = settings;
    final after = before.merge(cmd);
    _s = after;
    save({'settings': after.toJson()});
    final changed = before.open != after.open ||
        before.tags != after.tags ||
        before.badge != after.badge ||
        before.welcome != after.welcome;
    if (changed) announcedAt = 0;
    return changed;
  }

  /// The certificate already given for ask [id], or null.
  String? givenFor(String id) => _given[id];

  /// Has [visitor] checked in on local day [day]?
  bool checkedIn(String visitor, int day) => _today[visitor] == day;

  /// Remember a certificate given to [visitor] on [day].
  void remember(String id, String visitor, int day, String signed) {
    if (_given.length >= 256) _given.remove(_given.keys.first);
    _given[id] = signed;
    _today.removeWhere((_, d) => d < day);
    _today[visitor] = day;
    given++;
  }

  /// The local day number of [epochS] (ci_day).
  static int day(int epochS, Duration offset) =>
      (epochS + offset.inSeconds) ~/ 86400;

  /// Is an announcement due at [nowS]? A closed point announces nothing.
  bool due(int nowS) =>
      settings.open &&
      (announcedAt == 0 || nowS >= announcedAt + kXprsCheckinPointEveryS);

  /// Read the settings again from [load] (after it was filled from disk).
  void reload() => _s = null;

  /// Tests: forget everything.
  void debugReset() {
    _s = null;
    announcedAt = 0;
    _today.clear();
    _given.clear();
    given = 0;
    refused = 0;
  }
}
