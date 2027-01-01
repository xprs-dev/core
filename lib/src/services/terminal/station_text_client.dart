/*
 * StationTextClient -- the text screen of a wapp played on the main station,
 * seen from the device of the person (station_text.dart is the other end).
 *
 * It visits the station by callsign (StationVisits: the Reticulum link the
 * device already has, the station proven, the person proven by signature)
 * and calls `POST /api/text`: what was typed goes up, what the station's
 * shell wrote comes down. The private key stays here; the station gets the
 * lock made from it, which opens what the wapp keeps for this person there.
 *
 * With [onScene] it is a screen of pictures and buttons: a wapp that draws pages
 * for one is shown those, and a tap is typed ([type]) like anything else.
 *
 * Nothing waits on a clock. One call at a time carries what was typed; while
 * the screen is open another call is held by the station until it has news
 * (at most StationText.longest). With no way to the station the state is
 * `offline`, and the next key, or an uplink coming up, tries again.
 */
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../preferences_service.dart';
import '../reticulum/rns_service.dart';
import '../station/station_api.dart';
import '../station/station_visits.dart';
import '../people/person_kv_lock.dart';
import '../xprs/xprs_primary.dart';
import '../xprs/xprs_send.dart';
import '../xprs/xprs_sig.dart' show xprsProfileScalar;

class StationTextClient {
  StationTextClient(
    this.wapp, {
    required this.onOut,
    required this.onState,
    Future<StationVisit?> Function(String station)? visit,
    void Function(String station)? leave,
    String Function()? station,
    String Function()? lock,
    Stream<void> Function()? uplinkUps,
    Object? Function(Map<String, dynamic> post)? say,
    this.onSaid,
    this.onScene,
    int Function()? nowMs,
  })  : _visit = visit ?? StationVisits.instance.to,
        _leave = leave ?? StationVisits.instance.leave,
        _station = station ?? (() => stationOf(wapp)),
        _lock = lock ?? ownLock,
        _uplinkUps = uplinkUps ?? (() => RnsService.instance.uplinkUps),
        _post = say ?? sayAsMe,
        _nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  /// The folder of the wapp at the station: its title in small letters.
  final String wapp;

  /// What the station wrote, as a terminal takes it.
  final void Function(String text) onOut;

  /// `connecting`, `open`, `offline`, `refused` or `ended`, and why.
  final void Function(String state, String why) onState;

  /// A page the wapp drew (the value of a scene field).
  final void Function(Map<String, dynamic> scene)? onScene;

  /// What to type to be at the page shown last again, when the station gave up
  /// this screen meanwhile (a phone that slept): the page says it (`again`).
  String _again = '';
  bool _lost = false;

  final Future<StationVisit?> Function(String station) _visit;
  final void Function(String station) _leave;
  final String Function() _station;
  final String Function() _lock;
  final Stream<void> Function() _uplinkUps;
  final Object? Function(Map<String, dynamic> post) _post;
  final int Function() _nowMs;

  /// A message went out in the name of the person, to [to]: the screen says
  /// so, whatever the station drew.
  final void Function(String to, String how)? onSaid;

  /// The device keeps its own measure of what a station may have it say: the
  /// station's pace is the station's word, and a station with a fault, or
  /// one taken over, would otherwise write to anybody as fast as it answers.
  /// One a minute and [mostADay] a day, for all screens of this program.
  static const int mostADay = 20;
  static final List<int> _saidAt = [];

  /// Takes [post] if it is words to one callsign and within the measure.
  bool _mayHaveSaid(Map<String, dynamic> post) {
    if (_closed || state != 'open') return false;
    final to = '${post['to'] ?? ''}'.trim().toUpperCase(), text = '${post['text'] ?? ''}';
    if (!RegExp(r'^X[12][A-Z0-9]{4,8}$').hasMatch(to) || text.isEmpty || text.length > 2000) {
      return false;
    }
    final now = _nowMs();
    _saidAt.removeWhere((t) => now - t > const Duration(days: 1).inMilliseconds);
    if (_saidAt.length >= mostADay) return false;
    if (_saidAt.isNotEmpty && now - _saidAt.last < const Duration(minutes: 1).inMilliseconds) {
      return false;
    }
    _saidAt.add(now);
    // 'x' sealed, 'm' plain, 'h' waits for the key of [to], '' not taken.
    final how = _post(post);
    if (how == '') {
      _saidAt.removeLast(); // refused by the door: nothing was said
      return false;
    }
    onSaid?.call(to, how is String ? how : 'x');
    return true;
  }

  /// For a test: the measure starts again.
  static void forgetSaid() => _saidAt.clear();

  /// What the wapp on the station asked to say as this person (a letter of a
  /// game): said here, through the one door everything they say goes through
  /// (XprsSend.post), so it is composed, sealed and signed with their key as
  /// a message written in Chat is. [post] has the fields of `hal_xprs_post`.
  /// Only words to one callsign are taken: a station does not post in rooms,
  /// like, withdraw or ask to join a group in somebody's name.
  static String sayAsMe(Map<String, dynamic> post) {
    String f(String k) => (post[k] ?? '').toString();
    final to = f('to').trim().toUpperCase(), text = f('text');
    if (!RegExp(r'^X[12][A-Z0-9]{4,8}$').hasMatch(to)) return '';
    if (text.isEmpty || text.length > 2000) return '';
    final want = (post['want'] as num?)?.toInt() ?? 0;
    return XprsSend.instance.post(to: to, text: text, private: (want & 1) != 0, holdForKey: (want & 2) != 0, tag: f('tag')).form;
  }

  /// The folder name a station gives a wapp of this [title].
  static String folderOf(String title) =>
      title.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '-');

  /// The station everybody plays on: the one set, else hub1.
  static String mainStation() {
    final set = PreferencesService.instanceSync?.xprsMainStation ?? '';
    return set.isEmpty ? xprsPrimaryCallsign : set;
  }

  /// The station [wapp] is played on: the one chosen for it, else the main one.
  static String stationOf(String wapp) {
    final set = PreferencesService.instanceSync?.xprsWappStation(wapp) ?? '';
    return set.isEmpty ? mainStation() : set;
  }

  /// The callsign of a station, as somebody types one.
  static bool isStation(String call) =>
      RegExp(r'^X3[A-Z0-9]{4,8}$').hasMatch(call.trim().toUpperCase());

  /// The stations the person added for [wapp], beside the main one.
  static List<String> stationsAdded(String wapp) =>
      PreferencesService.instanceSync?.xprsWappStations(wapp) ?? const [];

  /// From now on [wapp] is played on [call]; empty is the main station. One
  /// not in the list yet is added to it. False when it is no callsign of a
  /// station. What is open moves with StationScreen.playOn.
  static bool choose(String wapp, String call) {
    final prefs = PreferencesService.instanceSync;
    final c = call.trim().toUpperCase();
    if (prefs == null || (c.isNotEmpty && !isStation(c))) return false;
    final main = c.isEmpty || c == mainStation();
    if (!main) {
      final had = prefs.xprsWappStations(wapp);
      if (!had.contains(c)) prefs.setXprsWappStations(wapp, [...had, c]);
    }
    prefs.setXprsWappStation(wapp, main ? '' : c);
    return true;
  }

  /// [call] is taken off the list; the main station takes its place when it
  /// was the one played on. What is kept there stays there.
  static void forget(String wapp, String call) {
    final prefs = PreferencesService.instanceSync;
    if (prefs == null) return;
    prefs.setXprsWappStations(
        wapp, [for (final s in prefs.xprsWappStations(wapp)) if (s != call) s]);
    if (prefs.xprsWappStation(wapp) == call) prefs.setXprsWappStation(wapp, '');
  }

  /// The lock of what this person's wapps keep on a station, as hex; empty
  /// with no key in hand.
  static String ownLock() {
    final d = xprsProfileScalar();
    if (d == null) return '';
    return personKvLock(d.toRadixString(16).padLeft(64, '0'))
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
  }

  String state = 'closed';
  String _id = '';
  int _cols = 80, _rows = 24;
  String _typed = '';
  bool _sending = false, _listening = false, _connecting = false, _closed = false;
  StationVisit? _v;
  String? _session;
  StreamSubscription<void>? _up;
  int _empty = 0;

  void _say(String s, [String why = '']) {
    state = s;
    if (!_closed) onState(s, why);
  }

  /// The screen is there, this large.
  void open(int cols, int rows) {
    _closed = false;
    _cols = cols;
    _rows = rows;
    if (state == 'closed' || state == 'offline' || state == 'ended' || state == 'refused') {
      unawaited(_connect());
    }
  }

  /// Keys typed: a line with its Enter (`\r`), or one key.
  void type(String keys) {
    if (_closed || keys.isEmpty) return;
    _woke();
    if (_typed.length < 8192) _typed += keys;
    if (state == 'open') {
      unawaited(_pump());
    } else if (state != 'connecting') {
      // Not there: try again, and what was typed is not carried over to a
      // screen the person has not seen.
      _typed = '';
      unawaited(_connect());
    }
  }

  void size(int cols, int rows) {
    if (cols == _cols && rows == _rows) return;
    _cols = cols;
    _rows = rows;
    if (state == 'open') unawaited(_pump(force: true));
  }

  /// The screen is gone. The station closes its end when nobody calls.
  void close() {
    _closed = true;
    state = 'closed';
    _typed = '';
    _woke();
    unawaited(_up?.cancel());
    _up = null;
  }

  Future<void> _connect() async {
    if (_connecting || _closed) return;
    _connecting = true;
    _say('connecting');
    try {
      final station = _station();
      final v = _v = await _visit(station);
      if (_closed) return;
      if (v == null) return _offline('no way to $station now');
      final token = _session = await v.session();
      if (_closed) return;
      if (token == null) return _offline('$station did not take the proof of your key');
      final ok = await _call('', 0);
      if (ok && !_closed && state == 'connecting') {
        _say('open');
      }
    } finally {
      _connecting = false;
    }
    if (state == 'open') {
      unawaited(_pump());
      unawaited(_listen());
    }
  }

  void _offline(String why) {
    _say('offline', why);
    // An uplink coming up is when to try again (performance.md 8.31, shape 3).
    _up ??= _uplinkUps().listen((_) {
      if (state == 'offline' && !_closed) unawaited(_connect());
    });
  }

  /// One call. False when it did not get through or was refused.
  Future<bool> _call(String typed, int waitMs, {bool again = true}) async {
    final v = _v, token = _session, sent = _id;
    if (v == null || token == null) return false;
    final r = await v.call(
        'POST',
        '/api/text',
        const {},
        Uint8List.fromList(utf8.encode(jsonEncode({
          'session': token,
          'wapp': wapp,
          if (sent.isNotEmpty) 'id': sent,
          'lock': _lock(),
          'cols': _cols,
          'rows': _rows,
          if (onScene != null) 'scenes': true,
          if (typed.isNotEmpty) 'in': typed,
          if (waitMs > 0) 'wait': waitMs,
        }))));
    if (_closed) return false;
    if (r == null) {
      _offline('${_station()} does not answer');
      return false;
    }
    if (r.status == 403 && again && '${r.json['error']}'.contains('prove')) {
      // The session ran out: a fresh visit proves the key again, once.
      _leave(_station());
      final nv = _v = await _visit(_station());
      _session = await nv?.session();
      return _closed ? false : _call(typed, waitMs, again: false);
    }
    if (!r.ok) {
      _say('refused', '${r.json['error'] ?? 'refused (${r.status})'}');
      return false;
    }
    // Two calls are under way at a time. When the session was lost, each got a
    // new one: the first answer counts, and the other is of no use to anybody.
    if (onScene != null && _id.isNotEmpty && sent.isNotEmpty && sent != _id) return true;
    final id = '${r.json['id'] ?? ''}';
    if (sent.isNotEmpty && id != sent) {
      if (_again.isNotEmpty) _lost = true;
      // The call that waited was told the end first, and this one went on.
      if (state == 'ended') {
        _say('open');
        scheduleMicrotask(_listen);
      }
    }
    _id = id;
    final out = '${r.json['out'] ?? ''}';
    if (out.isNotEmpty) onOut(out);
    if (r.json['scene'] case final Map m) {
      final scene = m.cast<String, dynamic>();
      if (_lost) {
        // What was tapped was for the page that is gone: back there first.
        _lost = false;
        _typed = '$_again\r';
        _again = '';
        if (state == 'open') unawaited(_pump());
      } else {
        _again = scene['again'] is String ? scene['again'] as String : '';
        onScene?.call(scene);
      }
    }
    if (r.json['post'] case final List posts) {
      for (final p in posts.take(4)) {
        if (p is Map) _mayHaveSaid(p.cast<String, dynamic>());
      }
    }
    _empty = out.isEmpty && r.json['scene'] == null ? _empty + 1 : 0;
    if (r.json['ended'] == true) {
      // Nothing was typed: the station ended it, not the person. The next
      // session goes back to the page.
      if (typed.isEmpty && !_sending && _again.isNotEmpty) _lost = true;
      _id = '';
      _say('ended');
      return false;
    }
    return true;
  }

  /// What was typed goes up, one call at a time, in the order typed.
  Future<void> _pump({bool force = false}) async {
    if (_sending) return;
    _sending = true;
    try {
      var first = force;
      while (state == 'open' && !_closed && (_typed.isNotEmpty || first)) {
        first = false;
        final t = _typed;
        _typed = '';
        if (!await _call(t, 0)) return;
      }
    } finally {
      _sending = false;
    }
  }

  /// While the screen is open, one call is held by the station until it has
  /// news. A station that answers at once with nothing, several times over,
  /// is not asked again until something is typed.
  Future<void> _listen() async {
    if (_listening) return;
    _listening = true;
    try {
      while (state == 'open' && !_closed) {
        final t0 = DateTime.now();
        if (!await _call('', 15000)) return;
        final quick = DateTime.now().difference(t0) < const Duration(seconds: 1);
        if (quick && _empty >= 3) {
          _empty = 0;
          await _typedAgain();
        }
      }
    } finally {
      _listening = false;
    }
  }

  Completer<void>? _wake;
  Future<void> _typedAgain() => (_wake = Completer<void>()).future;

  /// For [type]: something was typed, so listening is worth it again.
  void _woke() {
    final w = _wake;
    _wake = null;
    if (w != null && !w.isCompleted) w.complete();
  }
}
