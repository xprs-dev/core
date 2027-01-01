/*
 * radio_service -- the radios plugged into this machine.
 *
 * A software radio on USB cannot speak for itself, so this machine speaks
 * for it: the radio is an `X4` (XPRS.md 11.7.1) with a key of its own, held
 * here, and the machine is the `X3` that operates it. Selling the radio is
 * handing over its key; two radios on one machine are two names.
 *
 * What it does with each radio its owner switched on:
 *   - keeps it on its frequencies, over restarts and over being unplugged:
 *     those close together are heard at once, others in turn (fm_receiver.dart);
 *   - hands what it hears to the one receive door (PacketGateway), as heard
 *     on `vhf`, each in its language (radio_languages.dart). From
 *     there on it is a message like any other, kept, shown and answered;
 *   - puts a translated message on the local network and on Bluetooth once,
 *     for the neighbours, as a gateway of a LoRa network does;
 *   - says who the radio is and what it listens to (`t:identity`,
 *     `t:channel`), when it starts and once an hour with the heartbeat.
 *
 *   - sends what the operator says in the Regional room, as the bearer `vhf`
 *     or `uhf` of the publisher, where a radio can send at all. Today that is
 *     one its owner told to simulate (simulated_air_io.dart): with its antenna
 *     it listens, and there is no code here that transmits on it. What was
 *     simulated is marked and never leaves this station (xprsStaysHere).
 *
 * The samples never come here: a worker isolate reads the radio and works
 * them through (radio_capture_io.dart), and only a frame or a level arrives.
 * A wapp watches `core.radio`, reads [stateJson] and sets with [set].
 */
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart' show NostrCrypto, NostrKeyGenerator;

import '../../platform/core_host.dart';
import '../../platform/off_thread.dart';
import '../../profile/device_identity.dart';
import '../../profile/profile_service.dart';
import '../../profile/storage_paths.dart';
import '../log_service.dart';
import '../notifications/notification.dart';
import '../receive/core_state.dart';
import '../receive/packet_gateway.dart';
import '../bridges/xprs_router.dart';
import '../people/xprs_index.dart' show XprsWho;
import '../xprs/xprs_archive.dart';
import '../xprs/xprs_file_index.dart';
import '../xprs/xprs_callsign.dart' show xprsIsCallsignShaped, xprsIsSelfGenerated;
import '../xprs/xprs_origin.dart';
import '../xprs/xprs_packet.dart';
import '../xprs/xprs_presence.dart' show xprsAddressKind;
import '../xprs/xprs_self.dart';
import '../xprs/xprs_vocab.dart' show xprsNowTs, xprsParseTs;
import 'fm_receiver.dart' show dopplerEars, radioTurns;
import 'pass_watch.dart';
import 'radio_capture.dart';
import 'radio_history.dart';
import 'radio_languages.dart';
import 'radio_pictures.dart';
import 'radio_plan.dart';
import 'radio_templates.dart';
import 'radio_types.dart';

/// The APRS frequency of Europe and most of Region 1 (app/docs/spectrum.md 8.1).
const int kAprsHz = 144800000;

/// Whose words a radio sends: nobody, the people of this device, the callsigns
/// its owner chose, everybody with an issued callsign.
enum RadioUse { nobody, owner, chosen, licensed }

/// A frequency a radio listens on, and what it listens for there.
class _Tuned {
  _Tuned(this.hz);
  final int hz;

  /// Languages that are not listened for there.
  late final Set<String> off = radioOffAt(hz);

  /// As it was kept. What is not named in it came with a later version.
  void _restore(Map t) {
    final on = t['on'];
    if (on is List) {
      for (final d in kRadioLanguages) {
        if ((t['off'] as List?)?.contains(d.id) ?? false) off.add(d.id);
        if (on.contains(d.id)) off.remove(d.id);
      }
    } else {
      off.addAll([for (final x in (t['off'] as List?) ?? const []) '$x']);
    }
    watch.passes.addAll([for (final p in (t['passes'] as List?) ?? const []) ?HeardPass.read(p)]);
    for (final e in ((t['satellites'] as Map?) ?? const {}).entries) {
      if (e.value case final List l) _of('${e.key}').passes.addAll([for (final p in l) ?HeardPass.read(p)]);
    }
    activity.restore(t['activity']);
    _set(t['sky']);
    ahead = t['ahead'] == true;
  }

  /// Set as it was written down ([settings]), and keep what was learned since.
  void mode(Map t) {
    off
      ..clear()
      ..addAll([for (final x in (t['off'] as List?) ?? const []) '$x']);
    _set(t['sky']);
    ahead = t['ahead'] == true;
  }

  /// When a frame of a picture was told to [watch] last.
  int noted = 0;

  /// How much is said there.
  final RadioActivity activity = RadioActivity();
  double level = -120, floor = -120;
  int nearly = 0, frames = 0;

  /// Its owner listens for a satellite there, and not for stations on the ground:
  /// it is followed through its shift, and what passes is learned by listening.
  late bool sky = kRadioLanguages.any((d) => d.frequencies.any((f) => f.hz == hz && f.sky));
  late final PassWatch watch = PassWatch(hz);

  /// Several satellites that say who they are, on one frequency: each has its own time.
  /// What passes now is followed by [watch], and is put to its satellite when it ends.
  final Map<String, PassWatch> satellites = {};
  PassWatch _of(String satellite) => satellites.putIfAbsent(satellite, () => PassWatch(hz));
  String _flies = '';
  void flies(String satellite) => _flies = satellite;

  /// A pass ended, and is kept.
  bool passed(int now) {
    if (!watch.close(now)) return false;
    if (_flies.isNotEmpty) _of(_flies).passes.add(watch.passes.removeLast());
    if (satellites[_flies] case final w? when w.passes.length > PassWatch.most) w.passes.removeAt(0);
    _flies = '';
    return true;
  }

  Iterable<PassWatch> get _all => [watch, ...satellites.values];
  List<HeardPass> get passes => [for (final w in _all) ...w.passes]..sort((a, b) => a.start - b.start);
  int get cycle => _all.map((w) => w.cycle).reduce((a, b) => a > b ? a : b);
  int get lasts {
    final l = passes;
    return l.isEmpty ? 0 : l.fold<int>(0, (n, p) => n + p.end - p.start) ~/ l.length;
  }

  /// The next one of any of them.
  (int, int)? next(int now) =>
      [for (final w in _all) ?w.next(now)].fold(null, (a, b) => a == null || b.$1 < a.$1 ? b : a);

  /// Is anything listened for here that somebody can answer? Pagers and satellites only
  /// speak.
  bool get speaks => kRadioLanguages.any((d) => d.speaks && !off.contains(d.id));

  /// Is a weather satellite listened for here?
  bool get pictures => !off.contains('weather');

  void _set(Object? sky) => this.sky = sky is bool ? sky : this.sky;

  /// With the time shared by itself: a pass here comes before the other frequencies.
  bool ahead = false;

  List<String> get carriers => {
        for (final d in kRadioLanguages)
          if (!off.contains(d.id)) d.carrier,
      }.toList();

  /// Is [other] listened for where a template asks for [language]?
  static bool withIt(String language, String other) => other == language || language == 'aprs' && other == 'xprs';
  bool speaksOnly(String language) => kRadioLanguages.every((d) => off.contains(d.id) != withIt(language, d.id));

  /// How it is set, without what was learned.
  Map<String, dynamic> get modes => {'hz': hz, 'off': off.toList(), 'sky': sky, if (ahead) 'ahead': true};

  Map<String, dynamic> get settings => {
        'hz': hz,
        'off': off.toList(),
        'on': [for (final d in kRadioLanguages) if (!off.contains(d.id)) d.id],
        'sky': sky,
        if (ahead) 'ahead': true,
        if (activity.minutes > 0) 'activity': activity.kept,
        if (watch.passes.isNotEmpty) 'passes': [for (final p in watch.passes) p.kept],
        if (satellites.isNotEmpty)
          'satellites': {for (final e in satellites.entries) e.key: [for (final p in e.value.passes) p.kept]},
      };
}

class _Radio {
  _Radio(this.id);
  final String id;

  // Who it is.
  String callsign = '', npub = '', nsec = '';
  BigInt? scalar;

  // What its owner set.
  String nick = '';

  /// Its model, kept for the days it is not plugged in.
  String model = '';
  bool on = false;

  /// On the simulated air and not at its antenna.
  bool simulate = false;
  int gain = 60;

  /// Where it listens, when it cannot be everywhere at once. Known when it runs.
  RadioPlan? plan;
  int planned = 0, planKeptMs = 0;

  /// The frequencies it listens on. What the people here say goes out on the
  /// first, unless its owner chose another; an answer, where who is answered was heard.
  final List<_Tuned> tuned = [
    _Tuned(radioUsual(kRadioLanguages.firstWhere((d) => d.id == 'aprs'), _hours)?.hz ?? kAprsHz),
  ];
  static const int tunedMax = 4;

  /// The one it sends on, when that is not the first.
  int says = 0;
  int get hz => channel(says)?.hz ?? (tuned.where((t) => t.speaks).firstOrNull ?? tuned.first).hz;

  /// Who decides where it listens (radio_plan.dart), and the one of "only one".
  RadioShare share = RadioShare.auto;
  int only = 0;
  int get alone => channel(only)?.hz ?? tuned.first.hz;
  void rule() => plan?.rule(share, [for (final t in tuned) t.hz], alone);

  /// What the page of its history asked for, and what it was given.
  ({String kind, String dir, int before, int most})? asked;
  List<Map<String, Object?>> past = const [];
  bool pastMore = false, pastRead = false;

  /// The pass of a weather satellite that is being put together.
  final RadioPictures pictures = RadioPictures();
  RadioPass? picture;
  int pictureHz = 0, _lookedMs = 0, _lookedFrames = 0;

  /// Its page is open: it gets the small picture as it grows.
  bool live = false;

  /// Frequencies it listened on before: what was learned there, such as when a satellite
  /// passes, is worth having when they are chosen again.
  final Map<int, _Tuned> shelf = {};
  _Tuned tune(int hz) => shelf.remove(hz) ?? _Tuned(hz);

  /// What its owner had set by hand, while a template holds.
  Map<String, dynamic>? own;

  static int get _hours => DateTime.now().timeZoneOffset.inMinutes ~/ 60;

  /// The template it is set to, or null when it is set by hand.
  RadioTemplate? get template {
    if (share != RadioShare.auto) return null;
    return kRadioTemplates.where((w) {
      final parts = w.at(_hours);
      return parts.length == tuned.length &&
          parts.every((p) {
            final t = channel(p.hz);
            return t != null && t.ahead == p.first && t.speaksOnly(p.language);
          });
    }).firstOrNull;
  }

  void _leave(Iterable<_Tuned> keep) {
    for (final t in tuned) {
      if (!keep.contains(t)) shelf[t.hz] = t;
    }
    while (shelf.length > 16) {
      shelf.remove(shelf.keys.first);
    }
    tuned
      ..clear()
      ..addAll(keep);
  }

  /// Set to what [id] says, or back to what was set by hand. Why not, or ''.
  String wear(String id) {
    if (id == 'own') {
      final o = own;
      if (template == null || o == null) return '';
      final list = ((o['tuned'] as List?) ?? const []).whereType<Map>().where((t) => t['hz'] is num).toList();
      if (list.isEmpty) return '';
      for (final t in tuned) {
        shelf[t.hz] = t;
      }
      tuned
        ..clear()
        ..addAll([for (final t in list.take(tunedMax)) tune((t['hz'] as num).toInt())..mode(t)]);
      share = RadioShare.values.asNameMap()['${o['share']}'] ?? RadioShare.auto;
      only = (o['only'] as num?)?.toInt() ?? 0;
      says = (o['says'] as num?)?.toInt() ?? 0;
      return '';
    }
    final w = kRadioTemplates.where((w) => w.id == id).firstOrNull;
    if (w == null) return 'This is not known here';
    if (template == null) {
      own = {
        'tuned': [for (final t in tuned) t.modes],
        'share': share.name,
        'only': only,
        'says': says,
      };
    }
    final next = <_Tuned>[];
    for (final p in w.at(_hours)) {
      final t = channel(p.hz) ?? tune(p.hz);
      t.mode({
        // With the messages of amateurs come those of XPRS on the same frequency.
        'off': [for (final d in kRadioLanguages) if (!_Tuned.withIt(p.language, d.id)) d.id],
        'sky': kRadioLanguages.any((d) => d.frequencies.any((f) => f.hz == p.hz && f.sky)),
        'ahead': p.first,
      });
      next.add(t);
    }
    _leave(next);
    share = RadioShare.auto;
    only = says = 0;
    wish = next.first.hz;
    return '';
  }

  /// Listen for [language], or no longer: on the frequency it is usually heard here
  /// ([radioUsual]), unless one of those it has is for it already. Why not, or ''.
  String listenFor(String language, bool on) {
    final d = kRadioLanguages.where((d) => d.id == language).firstOrNull;
    if (d == null) return 'This protocol is not known here';
    bool idle(_Tuned t) => kRadioLanguages.every((d) => t.off.contains(d.id));
    if (!on) {
      for (final t in tuned) {
        t.off.add(d.id);
      }
      // A frequency where nothing is listened for any more only costs time.
      final keep = tuned.where((t) => !idle(t)).toList();
      if (keep.isNotEmpty) {
        tuned
          ..clear()
          ..addAll(keep);
      }
      return '';
    }
    final there = tuned.where((t) => !t.off.contains(d.id));
    if (there.isNotEmpty) return '';
    final at = tuned.where((t) => d.frequencies.any((f) => f.hz == t.hz)).firstOrNull ??
        (d.frequencies.isEmpty
            ? tuned.where((t) => kRadioLanguages.any((o) => o.carrier == d.carrier && !t.off.contains(o.id))).firstOrNull ??
                tuned.first
            : null);
    if (at != null) {
      at.off.remove(d.id);
      wish = at.hz;
      return '';
    }
    if (tuned.length == 1 && idle(tuned.first)) tuned.clear();
    if (tuned.length >= tunedMax) return 'A radio listens on $tunedMax frequencies at most. Remove one first';
    final usual = radioUsual(d, DateTime.now().timeZoneOffset.inMinutes ~/ 60)!;
    wish = usual.hz;
    tuned.add(_Tuned(usual.hz)
      ..off.addAll([for (final o in kRadioLanguages) o.id])
      ..off.remove(d.id));
    return '';
  }

  _Tuned? channel(int hz) => tuned.where((t) => t.hz == hz).firstOrNull;

  /// The frequency of the frame being read.
  int at = 0;

  /// Where each callsign was heard last.
  final Map<String, int> heardOn = {};
  void noteHeard(String call, int hz) {
    if (call.isEmpty) return;
    heardOn
      ..remove(call)
      ..[call] = hz;
    if (heardOn.length > 500) heardOn.remove(heardOn.keys.first);
  }

  /// Where [call] is answered.
  int towards(String call) => channel(heardOn[call] ?? 0)?.hz ?? hz;

  bool get simulated => simulate || (device?.simulated ?? false);

  /// Is [language] spoken on [hz]?
  bool speaks(String language, int hz) => !(channel(hz)?.off.contains(language) ?? true);

  /// What it listens for, in the order a frame is offered.
  late final Map<String, RadioLanguage> languages = {
    for (final d in kRadioLanguages)
      d.id: d.make(RadioStation(
        call: () => DeviceIdentity.instance.callsign,
        isOurs: (c) =>
            XprsSelf.instance.isMine(c) || (d.rules != null && XprsRouter.instance.expects(d.rules!.id, c)),
        operator: () => RadioService.instance.operatorCall(),
        senderOf: _senderOf,
        hz: () => at == 0 ? hz : at,
        pagerOf: (n) => pagers[n],
        origin: (network) => XprsOrigin.fields(
            network: network, link: linkOf(at == 0 ? hz : at), hz: at == 0 ? hz : at, simulated: simulated),
      )),
  };

  /// The pagers of the people here, by number: whose each one is.
  final Map<int, String> pagers = {};
  static const int pagersMax = 8;

  /// Whose words it sends, as its owner decided.
  RadioUse use = RadioUse.nobody;
  final Set<String> allowed = {};

  /// From the archive: a message of [network] this station heard on this band.
  String? _senderOf(String network, String id) {
    final p = XprsPacket.parse(
        '${XprsArchive.instance.query(id: id, limit: 1).firstOrNull?['wire'] ?? ''}');
    if (p == null) return null;
    final o = XprsOrigin.of(p);
    final sent = xprsParseTs(p['ts']) ?? 0;
    final where = tuned.where((t) => xprsFreq(t.hz) == o.freq).firstOrNull;
    if (o.network != network ||
        where == null ||
        (p['via'] ?? '').split(',').first.trim().toUpperCase() != DeviceIdentity.instance.callsign ||
        DateTime.now().millisecondsSinceEpoch - sent >= 86400000) {
      return null;
    }
    noteHeard(p['f'] ?? '', where.hz);
    return p['f'];
  }

  // How it is.
  RadioDevice? device;
  RadioCapture? capture;
  String error = '';
  double offset = 0;
  int frames = 0, sinceMs = 0, saidMs = 0;

  /// A frequency its owner chose just now: the radio goes there first.
  int wish = 0;

  /// The platform is being asked to hand it over.
  bool opening = false;

  /// What was heard in each language: how often, and when last.
  final Map<String, (int, int)> heardIn = {};

  /// Tries again after a failure, each time later.
  Timer? again;
  int failures = 0;
  final Map<String, int> took = {};
  final List<Map<String, Object>> traffic = [];

  /// The device the platform opened for it, to be given back.
  String handed = '';

  bool get listening => capture != null && error.isEmpty;

  /// The bearer it says things on.
  String get link => linkOf(hz);

  /// The bearer a frequency belongs to (XPRS.md 15.6.1).
  static String linkOf(int hz) => hz < 30000000
      ? 'hf'
      : hz < 300000000
          ? 'vhf'
          : 'uhf';

  int sent = 0;

  Map<String, dynamic> settings(bool keyInFile) => {
        'callsign': callsign,
        'npub': npub,
        if (keyInFile) 'nsec': nsec,
        'nick': nick,
        'model': model,
        'on': on,
        'simulate': simulate,
        'tuned': [for (final t in tuned) t.settings],
        if (shelf.isNotEmpty) 'shelf': [for (final t in shelf.values) t.settings],
        'own': ?own,
        'gain': gain,
        'share': share.name,
        if (only != 0) 'only': only,
        if (says != 0) 'says': says,
        'use': use.name,
        'allowed': allowed.toList(),
        if (pagers.isNotEmpty) 'pagers': {for (final e in pagers.entries) '${e.key}': e.value},
        for (final l in languages.values) ...l.switches,
      };
}

/// A language of the radios here, for the router: words of others, said on the
/// air by any radio whose owner allows it and that heard whom they are for.
class _OnRadios extends XprsNetwork {
  _OnRadios(this.service, this.def);
  final RadioService service;
  final RadioLanguageDef def;

  @override
  XprsNetworkRules get rules => def.rules!;

  /// Others only where the owner shares a radio.
  @override
  bool open({required bool own}) =>
      service._radios.isNotEmpty && _ready().any((r) => own || r.use.index > RadioUse.owner.index);

  @override
  ({String to, String text})? addressed(String words, {String replyTo = ''}) {
    for (final r in _ready()) {
      final a = r.languages[def.id]!.addressed(words, replyTo: replyTo);
      if (a != null && r.speaks(def.id, r.towards(a.to))) return a;
    }
    return null;
  }

  @override
  bool get simulated => _ready().every((r) => r.simulated);

  Iterable<_Radio> _ready() => service._radios.values
      .where((r) => service._mayAnswer(r));

  bool _heard(_Radio r, String to) =>
      r.languages[def.id]!.heard(to) && r.speaks(def.id, r.towards(to));

  @override
  String refuses(XprsWho who, String as, String to) {
    if (_ready().isEmpty) return 'No radio here can send now';
    final heard = _ready().where((r) => _heard(r, to));
    if (heard.isEmpty) return '$to was not heard here';
    return heard.any((r) => service._admits(r, who, as)) ? '' : 'The owner of this radio does not share it';
  }

  @override
  bool say(XprsCrossing c) {
    for (final r in _ready()) {
      final l = r.languages[def.id]!;
      if (!_heard(r, c.to) || !service._admits(r, c.who, c.as)) continue;
      final frames = l.say(c.as, c.to, c.words.text);
      if (frames.isEmpty) continue;
      for (final f in frames) {
        service._transmit(r, def, f, r.towards(c.to), from: c.as);
      }
      return true;
    }
    return false;
  }
}

class RadioService {
  RadioService._();
  static final RadioService instance = RadioService._();

  static const String _file = 'station/radios.json';
  /// Lines kept, of each protocol.
  static const int trafficMax = 40;
  static const Duration announceEvery = Duration(hours: 1);

  /// Air a wire of a radio (the publisher signs it by its `f:`).
  Future<void> Function(String wire)? air;

  /// Put a translated packet, as it is, on the lanes of the neighbours.
  Future<void> Function(String wire)? pass;

  /// Teach the key resolver the key of a radio, as an identity heard would.
  void Function(String callsign, String pubHex)? bind;

  /// The door what is heard goes through. A test puts its own.
  void Function(Uint8List wire, String bearer, String freq) deliver = (wire, bearer, freq) =>
      PacketGateway.instance.receive(wire, bearer: bearer, freq: freq, lane: RxLane.advert);

  final Map<String, _Radio> _radios = {};
  StreamSubscription<void>? _plugged;
  Timer? _settle;
  bool _started = false;
  Future<void> _saving = Future.value();

  /// The key a radio of ours signs with, or null.
  BigInt? scalarFor(String callsign) {
    final c = callsign.trim().toUpperCase();
    for (final r in _radios.values) {
      if (r.callsign == c) return r.scalar;
    }
    return null;
  }

  Future<void> start() async {
    if (_started) return;
    _started = true;
    joinRouter();
    // Before the first line comes: they are numbered from the last one kept.
    if (_keeps && radiosSupported) {
      _serial = await history.open(activeProfileRoot().getAbsolutePath('radio_history.zx'));
    }
    try {
      final j = await xprsRootStorage().readJson(_file);
      for (final e in ((j?['radios'] as Map?) ?? const {}).entries) {
        await _restore('${e.key}', (e.value as Map).cast<String, dynamic>());
      }
    } catch (e) {
      LogService.instance.add('radio: settings not read: $e');
    }
    void moved() {
      // The rights on a new device are set a moment after it appears.
      _settle?.cancel();
      _settle = Timer(const Duration(seconds: 1), () => unawaited(scan()));
    }

    _plugged = radioChanges(xprsBaseDir()).listen((_) => moved(), onError: (_) {});
    CoreHost.usbRadio?.onChanged = moved;
    await scan();
    _looked = true;
  }

  /// Each language that is another network takes part in the router.
  void joinRouter() {
    for (final d in kRadioLanguages) {
      if (d.rules != null) XprsRouter.instance.join(_OnRadios(this, d));
    }
  }

  /// What was heard and sent, for as long as it is kept.
  final RadioHistory history = RadioHistory();
  int _serial = 0;
  Timer? _again;

  /// Read what the page of [r] asked for; it is told when it is there.
  Future<void> _look(_Radio r) async {
    final a = r.asked;
    if (a == null) return;
    if (!history.keeps) {
      // No store (a locked profile): what is in memory.
      final l = r.traffic
          .where((l) => (a.kind.isEmpty || l['kind'] == a.kind) && (a.dir.isEmpty || l['dir'] == a.dir))
          .where((l) => a.before == 0 || (l['n'] as int) < a.before);
      r
        ..past = l.take(a.most).toList()
        ..pastMore = l.length > a.most;
    } else {
      final got = await history.page(r.callsign, kind: a.kind, dir: a.dir, before: a.before, most: a.most);
      // Another page was asked for meanwhile, or none.
      if (r.asked != a) return;
      r
        ..past = got.lines
        ..pastMore = got.more;
    }
    r.pastRead = true;
    _changed();
  }

  void dispose() {
    _again?.cancel();
    history.close();
    _plugged?.cancel();
    _settle?.cancel();
    for (final r in _radios.values) {
      r.again?.cancel();
      r.capture?.stop();
    }
  }

  /// It was looked once: what shows up now was plugged in meanwhile.
  bool _looked = false;

  static const String _host = 'host:';

  /// What the platform has to hand over, as a radio like any other. Its serial
  /// number is told only after the person allowed it, so it is known by its kind.
  Future<List<RadioDevice>> _offered(String air) async {
    final host = CoreHost.usbRadio;
    if (host == null) return const [];
    final out = <RadioDevice>[];
    try {
      for (final d in await host.list(kUsbRadioNames.keys.toList())) {
        final v = d.vendor.toRadixString(16).padLeft(4, '0'), p = d.product.toRadixString(16).padLeft(4, '0');
        final same = out.where((o) => o.id.startsWith('$v:$p')).length;
        out.add(RadioDevice(
            id: same == 0 ? '$v:$p' : '$v:$p#${same + 1}',
            path: '$_host${d.name}|$v|$p|${d.label.replaceAll('|', ' ')}',
            name: kUsbRadioNames[d.vendor << 16 | d.product]!,
            permitted: true,
            air: air));
      }
    } catch (e) {
      LogService.instance.add('radio: USB not read: $e');
    }
    return out;
  }

  /// Look what is plugged in; start what its owner left on.
  Future<void> scan() async {
    final offered = await _offered(radioAirAt(xprsBaseDir()));
    final now = [
      ...offered,
      // A stand-in only where there is no radio.
      for (final d in await offThread(listRadios, xprsBaseDir()))
        if (offered.isEmpty || d.id != 'simulated') d,
    ];
    final had = {for (final r in _radios.values) if (r.device != null) r.id};
    for (final r in _radios.values) {
      r.device = null;
    }
    for (final d in now) {
      final r = _radios[d.id] ??= _Radio(d.id);
      r.device = d;
      if (r.model != d.name) {
        r.model = d.name;
        if (r.callsign.isNotEmpty) unawaited(_save());
      }
      if (r.callsign.isEmpty) await _identify(r);
      if (r.on && r.capture == null) _run(r);
      if (_looked && !had.contains(d.id)) _plugIn(r);
    }
    _changed();
  }

  /// Somebody plugged in a radio: it is seen, and what comes next is a tap away.
  void _plugIn(_Radio r) {
    CoreHost.notify(XprsNotification(
      level: NotificationLevel.info,
      title: 'Radio connected',
      body: '${r.nick.isNotEmpty ? r.nick : r.model}. ${r.on ? 'It is listening again.' : 'Tap to open Devices and listen with it.'}',
      source: 'core:radio',
      tag: 'radio-${r.id}-${DateTime.now().millisecondsSinceEpoch ~/ 10000}',
    ));
  }

  // ── who a radio is ──────────────────────────────────────────────────

  static String _secret(String id) => 'xprs.radio.$id.nsec';

  Future<void> _restore(String id, Map<String, dynamic> j) async {
    final r = _radios[id] = _Radio(id);
    r
      ..nick = '${j['nick'] ?? ''}'
      ..model = '${j['model'] ?? ''}'
      ..on = j['on'] == true
      ..simulate = j['simulate'] == true
      ..gain = (j['gain'] as num?)?.toInt() ?? 60
      ..share = RadioShare.values.asNameMap()['${j['share']}'] ?? RadioShare.auto
      ..only = (j['only'] as num?)?.toInt() ?? 0
      ..says = (j['says'] as num?)?.toInt() ?? 0;
    // One frequency and its languages, as they were kept until 1.6.2.
    final tuned = [
      for (final t in (j['tuned'] as List?) ?? [j])
        if (t is Map && t['hz'] is num)
          _Tuned((t['hz'] as num).toInt())
            .._restore(t),
    ];
    if (tuned.isNotEmpty) {
      r.tuned
        ..clear()
        ..addAll(tuned.take(_Radio.tunedMax));
    }
    for (final t in (j['shelf'] as List?) ?? const []) {
      if (t is Map && t['hz'] is num) r.shelf[(t['hz'] as num).toInt()] = _Tuned((t['hz'] as num).toInt()).._restore(t);
    }
    if (j['own'] case final Map o) r.own = o.cast<String, dynamic>();
    r
      ..use = RadioUse.values.asNameMap()['${j['use']}'] ?? RadioUse.nobody
      ..allowed.addAll([for (final x in (j['allowed'] as List?) ?? const []) '$x'])
      ..pagers.addAll({
        for (final e in ((j['pagers'] as Map?) ?? const {}).entries) ?int.tryParse('${e.key}'): '${e.value}',
      });
    for (final l in r.languages.values) {
      for (final k in l.switches.keys.toList()) {
        if (j[k] is bool) l.setSwitch(k, j[k] as bool);
      }
    }
    var nsec = '${j['nsec'] ?? ''}';
    if (nsec.isEmpty) {
      try {
        nsec = (await CoreHost.secureStore.read(_secret(id)) ?? '').trim();
      } catch (_) {}
    }
    if (nsec.isEmpty) return; // made anew when it is plugged in
    _wear(r, nsec, await offThread(NostrKeyGenerator.derivePublicKey, nsec));
  }

  Future<void> _identify(_Radio r) async {
    _wear(r, NostrKeyGenerator.generateKeyPair().nsec);
    LogService.instance.add('radio: ${r.device?.name} is ${r.callsign}');
    await _save();
  }

  void _wear(_Radio r, String nsec, [String? public]) {
    final npub = public ?? NostrKeyGenerator.derivePublicKey(nsec) ?? '';
    if (npub.isEmpty) return;
    final x3 = NostrKeyGenerator.deriveStationCallsign(npub).trim().toUpperCase();
    final hex = HEX.decode(NostrCrypto.decodeNsec(nsec));
    var d = BigInt.zero;
    for (final b in hex) {
      d = (d << 8) | BigInt.from(b);
    }
    r
      ..nsec = nsec
      ..npub = npub
      ..callsign = 'X4${x3.substring(2)}'
      ..scalar = d;
    final pub = NostrKeyGenerator.getPublicKeyHex(npub);
    if (pub != null) bind?.call(r.callsign, pub);
  }

  /// One write after the other: two at once would leave the older one.
  Future<void> _save() => _saving = _saving.then((_) async {
        if (!_keeps) return;
        final out = <String, dynamic>{};
        for (final r in _radios.values) {
          if (r.nsec.isEmpty) continue;
          var kept = false;
          try {
            await CoreHost.secureStore.write(_secret(r.id), r.nsec);
            kept = await CoreHost.secureStore.read(_secret(r.id)) == r.nsec;
          } catch (_) {}
          out[r.id] = r.settings(!kept);
        }
        await xprsRootStorage().writeString(_file, jsonEncode({'radios': out}));
      }).catchError((Object e) {
        LogService.instance.add('radio: settings not kept: $e');
      });

  // ── listening ───────────────────────────────────────────────────────

  void _run(_Radio r) {
    final d = r.simulate ? r.device?.simulation : r.device;
    if (d == null || r.capture != null || r.opening) return;
    if (d.path.startsWith(_host)) {
      unawaited(_handOver(r, d));
      return;
    }
    _listen(r, d);
  }

  /// The platform asks the person, opens the radio and gives us its file.
  Future<void> _handOver(_Radio r, RadioDevice d) async {
    final host = CoreHost.usbRadio!, parts = d.path.substring(_host.length).split('|');
    r
      ..again?.cancel()
      ..opening = true
      ..error = '';
    _changed();
    var fd = -1, why = '';
    try {
      if (!await host.allow(parts.first)) {
        why = 'not allowed';
      } else if ((fd = await host.open(parts.first)) < 0) {
        why = 'cannot open';
      }
    } catch (e) {
      why = '$e';
    }
    r.opening = false;
    // Pulled out, switched off or told to simulate while Android was asking.
    if (!r.on || r.simulate || r.device?.path != d.path) {
      if (fd >= 0) await host.close(parts.first);
      _changed();
      if (r.on) _run(r);
      return;
    }
    if (why.isNotEmpty) {
      r.error = why;
      // Asked once: a person who said no is not asked again until they press Start.
      if (why == 'not allowed') r.on = false;
      _changed();
      return;
    }
    r.handed = parts.first;
    _listen(r, RadioDevice(
        id: d.id, path: 'usb:$fd|${parts.skip(1).join('|')}', name: d.name, permitted: true, air: d.air));
  }

  void _listen(_Radio r, RadioDevice d) {
    r.again?.cancel();
    r.error = '';
    for (final t in r.tuned) {
      t
        ..level = -120
        ..floor = -120;
    }
    if (!d.permitted) {
      r.error = 'no permission';
      _changed();
      return;
    }
    r
      ..capture = RadioCapture.start(d, _tunings(r), r.gain,
          onEvent: (c, e) => _event(r, c, e))
      ..sinceMs = DateTime.now().millisecondsSinceEpoch;
    LogService.instance.add('radio: ${r.callsign} (${d.name}) listens on '
        '${[for (final t in r.tuned) xprsFreq(t.hz)].join(', ')}${d.simulated ? ', simulated' : ''}');
    unawaited(CoreHost.keepAlive.hold('radio'));
    _changed();
    _announce(r);
  }

  static List<RadioTuning> _tunings(_Radio r) =>
      [
        for (final t in r.tuned)
          RadioTuning(t.hz, t.carriers,
              // One that finds the shift itself needs no ears for it.
              ears: t.sky && t.carriers.any((c) => !kRadioCarriers[c]!.wide) ? dopplerEars(t.hz) : const [0]),
      ];

  /// Where the radio goes next, if anywhere. Runs with the level, every two seconds.
  void _follow(_Radio r, int hz) {
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final t in r.tuned) {
      if (t.passed(now)) {
        LogService.instance.add('radio: ${r.callsign}: a pass on ${xprsFreq(t.hz)}, ${t.passes.last.packets} packets');
        unawaited(_save());
      }
    }
    r.pictures.over(now) ? unawaited(_develop(r)) : _peek(r, now);
    final plan = r.plan;
    if (plan == null) return;
    // Something passes there now, or is due.
    final flying = [
      for (final t in r.tuned)
        if (t.sky && (t.watch.passing || (t.next(now)?.$1 ?? now + 1) <= now)) t,
    ];
    final to = plan.tick(now, hz,
        pass: flying.where((t) => t.ahead).firstOrNull?.hz, flying: [for (final t in flying) t.hz]);
    if (to != null) r.capture?.go(to);
    // What it learned is kept, at most every ten minutes.
    if (plan.decided != r.planned && now - r.planKeptMs > 600000) {
      r
        ..planned = plan.decided
        ..planKeptMs = now;
      unawaited(_save());
    }
  }

  void _event(_Radio r, RadioCapture from, RadioEvent e) {
    switch (e.kind) {
      case RadioEventKind.groups:
        if (!identical(r.capture, from)) return;
        r.plan = RadioPlan(e.together, (hz) => r.channel(hz)?.activity ?? RadioActivity(),
            sky: (hz) => r.channel(hz)?.sky ?? false, known: (hz) => (r.channel(hz)?.cycle ?? 0) > 0);
        r.rule();
        if (r.wish != 0) r.plan!.wait(DateTime.now().millisecondsSinceEpoch, r.wish, chose: true);
        r.wish = 0;
      case RadioEventKind.frame:
        if (identical(r.capture, from)) {
          hear(r.id, e.bytes!, hz: e.hz, carrier: e.carrier, level: e.level, offset: e.offset);
        }
      case RadioEventKind.level:
        if (!identical(r.capture, from)) return;
        r.failures = 0;
        _follow(r, e.hz);
        r.channel(e.hz)
          ?..level = e.level
          ..floor = e.floor
          ..nearly = e.nearly;
        if (DateTime.now().millisecondsSinceEpoch - r.saidMs >= announceEvery.inMilliseconds) {
          _announce(r);
        }
        _changed();
      case RadioEventKind.error:
        if (!identical(r.capture, from)) return;
        r.error = e.why;
        // What is gone is taken off the list at once, whatever the system says later.
        if (e.why == kRadioUnplugged) unawaited(scan());
        // A radio on a roof has nobody to press Start: another program lets go of
        // it, a cable settles. One that is pulled out comes back by itself (scan).
        r.again?.cancel();
        r.again = Timer(Duration(seconds: 30 << r.failures.clamp(0, 5)), () {
          if (r.on && r.error.isNotEmpty && r.device != null) _run(r);
        });
        r.failures++;
        LogService.instance.add('radio: ${r.callsign}: ${e.why}');
        _changed();
      case RadioEventKind.ended:
        // The device is free only now: what was set meanwhile starts here.
        if (identical(r.capture, from)) {
          r
            ..capture = null
            ..plan = null;
        }
        if (r.pictures.on) unawaited(_develop(r));
        if (!_radios.values.any((x) => x.capture != null)) unawaited(CoreHost.keepAlive.release('radio'));
        final handed = r.handed;
        r.handed = '';
        unawaited((handed.isEmpty ? Future<void>.value() : CoreHost.usbRadio!.close(handed))
            .catchError((_) {})
            .whenComplete(() {
          if (r.on && r.error.isEmpty && r.device != null) _run(r);
          _changed();
        }));
    }
  }

  /// A frame off the air of radio [id], on [hz] (its first frequency when not
  /// said). Public for tests.
  void hear(String id, Uint8List bytes,
      {int hz = 0, String carrier = 'ax25', double level = 0, double offset = 0}) {
    final r = _radios[id];
    if (r == null) return;
    final t = r.channel(hz) ?? r.tuned.first;
    hz = r.at = t.hz;
    r.offset = offset;
    final now = DateTime.now().millisecondsSinceEpoch;
    // A piece of a picture is nothing by itself: the picture counts, when it is there.
    if (kRadioCarriers[carrier]?.wide ?? false) {
      _expose(r, t, bytes, level, offset, now);
      return;
    }
    t.frames++;
    r.frames++;
    if (t.sky) t.watch.note(now, offset, level);
    for (final d in kRadioLanguages) {
      if (d.carrier != carrier) continue;
      final language = r.languages[d.id]!;
      final h = language.read(bytes, now);
      if (h == null) continue;
      final off = t.off.contains(d.id);
      if (!off) {
        r.noteHeard(h.from, hz);
        r.heardIn[d.id] = ((r.heardIn[d.id]?.$1 ?? 0) + 1, now ~/ 1000);
      }
      final took = off ? RadioTook.off : h.took;
      r.took[took.name] = (r.took[took.name] ?? 0) + 1;
      // For where to listen, a message counts once, whoever says it again.
      if (!_countsNot.contains(took) &&
          !r.traffic.any((l) =>
              l['from'] == h.from &&
              l['words'] == h.words &&
              l['dir'] == 'in' &&
              _said('${l['raw']}') == _said(h.raw) &&
              now ~/ 1000 - (l['at'] as int) < 600)) {
        r.plan == null ? t.activity.heard(now) : r.plan!.heard(now, hz);
      }
      _note(r, {
        'at': now ~/ 1000,
        'dir': 'in',
        'from': h.from,
        'kind': d.name,
        'carrier': kRadioCarriers[carrier]?.name ?? carrier,
        'took': took.name,
        'freq': _mhz(hz),
        'words': h.words,
        if (h.through.isNotEmpty) 'through': h.through,
        'level': level.round(),
        'raw': h.raw,
      });
      if (off) return;
      for (final p in h.packets) {
        final wire = p.encode();
        try {
          deliver(Uint8List.fromList(utf8.encode(wire)), _Radio.linkOf(hz), xprsFreq(hz));
        } catch (e) {
          LogService.instance.add('radio: not taken in: $e');
        }
        // What was only simulated stays here: the neighbours are real. So do words
        // for one person.
        if (language.translates && !r.simulated && !p.has('d')) {
          unawaited(pass?.call(wire) ?? Future<void>.value());
        }
      }
      if (h.answer case final a? when _mayAnswer(r)) _transmit(r, d, a, hz, from: h.to);
      // For somebody who spoke there through this station: back to where they are.
      if (h.took == RadioTook.said && h.to.isNotEmpty && d.rules != null) {
        XprsRouter.instance.answer(XprsWords(
            network: d.rules!.id, account: h.from, to: h.to, text: h.text, id: h.id, atMs: now,
            simulated: r.simulated, link: _Radio.linkOf(hz), hz: hz));
      }
      return;
    }
    // A good checksum and nobody here knows the words: seen all the same.
    _note(r, {
      'at': now ~/ 1000,
      'dir': 'in',
      'from': '',
      'kind': '',
      'carrier': kRadioCarriers[carrier]?.name ?? carrier,
      'took': 'unknown',
      'freq': _mhz(hz),
      'words': '${bytes.length} bytes',
      'level': level.round(),
      'raw': [for (final b in bytes.take(96)) b.toRadixString(16).padLeft(2, '0')].join(' '),
    });
  }

  // ── pictures ────────────────────────────────────────────────────────

  /// How many passes keep their pictures, of each radio.
  static const int passesKept = 30;

  /// A frame of a weather satellite: one piece of the picture.
  void _expose(_Radio r, _Tuned t, Uint8List frame, double quality, double offset, int now) {
    if (!t.pictures) return;
    // Several come in a second; for the time of a pass one in a few is enough.
    if (t.sky && now - t.noted >= 3000) {
      t
        ..noted = now
        ..watch.note(now, offset, quality);
    }
    r.plan?.present(now, t.hz);
    r.pictureHz = t.hz;
    final first = !r.pictures.on;
    r.pictures.take(frame, quality, now);
    if (first) {
      r.picture = null;
      _changed();
    }
    if (!first) _peek(r, now);
  }

  /// Who it is and how far it is; the small picture only where somebody looks. Also
  /// after the last frame, which says nothing of itself.
  void _peek(_Radio r, int now) {
    if (!r.pictures.on || r.pictures.frames == r._lookedFrames || now - r._lookedMs < (r.live ? 4000 : 30000)) return;
    r
      .._lookedMs = now
      .._lookedFrames = r.pictures.frames;
    unawaited(r.pictures.look().then((p) {
      if (p == null || !r.pictures.on) return;
      r.picture = p;
      r.channel(r.pictureHz)?.flies(p.satellite);
      _changed();
    }));
  }

  /// The pass is over: its pictures go to the store of this device, and the traffic says
  /// that they are there.
  Future<void> _develop(_Radio r) async {
    final from = r.pictures.startMs, to = r.pictures.lastMs, hz = r.pictureHz, quality = r.pictures.quality;
    final got = await r.pictures.end();
    r.picture = null;
    _changed();
    if (got == null) return;
    r.channel(hz)?.flies(got.satellite);
    final when = DateTime.fromMillisecondsSinceEpoch(from).toString().substring(0, 16).replaceAll(':', '-');
    final kept = [
      for (final (kind, jpg) in got.pictures)
        if (await _store(jpg, '${got.satellite} $when $kind.jpg') case final token?) {'kind': kind, 'token': token},
    ];
    if (kept.isEmpty) return;
    final minutes = ((to - from) / 60000).ceil();
    r.channel(hz)?.frames++;
    r.frames++;
    r.heardIn['weather'] = ((r.heardIn['weather']?.$1 ?? 0) + 1, to ~/ 1000);
    _note(r, {
      'at': from ~/ 1000,
      'dir': 'in',
      'from': got.satellite,
      'kind': RadioHistory.pictures,
      'carrier': kRadioCarriers['lrpt']!.name,
      'took': 'picture',
      'freq': _mhz(hz),
      'words': '$minutes ${minutes == 1 ? 'minute' : 'minutes'}, ${got.lines} lines',
      'quality': quality.round(),
      'pictures': kept,
      'raw': '',
    });
    for (final old in await history.beyond(r.callsign, RadioHistory.pictures, passesKept)) {
      _forgetPictures(old);
    }
  }

  /// Keeps a picture on this device. Nobody is told that it is here.
  Future<String?> _store(Uint8List jpg, String name) async {
    final media = CoreHost.mediaArchive();
    if (media == null) return null;
    XprsFileIndex.own.add('${sha256.convert(jpg)}');
    try {
      return await media.putBytesAsync(jpg, 'jpg', name: name);
    } catch (e) {
      LogService.instance.add('radio: picture not kept: $e');
      return null;
    }
  }

  static void _forgetPictures(Map<String, Object?> line) {
    for (final p in (line['pictures'] as List?) ?? const []) {
      CoreHost.mediaArchive()?.delete('${(p as Map)['token']}');
    }
  }

  /// The pictures of line [n] upside down: nobody knows which way the satellite flew.
  Future<void> _turn(_Radio r, int n) async {
    final line = await history.line(n) ?? r.traffic.where((l) => l['n'] == n).firstOrNull;
    final media = CoreHost.mediaArchive();
    if (line == null || media == null) return;
    final now = <Map<String, Object?>>[];
    for (final p in ((line['pictures'] as List?) ?? const []).cast<Map>()) {
      final jpg = media.get('${p['token']}');
      if (jpg == null) continue;
      final token = await _store(await offThread(RadioPictures.turned, jpg), '${line['from']} ${p['kind']}.jpg');
      if (token != null) now.add({...p.cast<String, Object?>(), 'token': token});
    }
    if (now.isEmpty) return;
    _forgetPictures(line);
    final next = <String, Object>{for (final e in line.entries) e.key: ?e.value, 'pictures': now};
    history.add(r.callsign, next);
    final at = r.traffic.indexWhere((l) => l['n'] == n);
    if (at >= 0) r.traffic[at] = next;
    await _look(r);
    _changed();
  }

  Future<void> _dropLine(_Radio r, int n) async {
    final line = await history.line(n) ?? r.traffic.where((l) => l['n'] == n).firstOrNull;
    if (line != null) _forgetPictures(line);
    history.drop(n);
    r.traffic.removeWhere((l) => l['n'] == n);
    await _look(r);
    _changed();
  }

  /// Said again, not wanted here, or a clock. A report that came too soon for the map is
  /// new all the same: somebody uses the frequency.
  static const _countsNot = {RadioTook.repeated, RadioTook.off, RadioTook.service};

  /// A frame without the way it took: a repeater writes itself into that.
  static String _said(String raw) => raw.substring(raw.indexOf(':') + 1);

  /// How many new messages were counted on [hz].
  int debugHeard(String id, int hz) => _radios[id]?.channel(hz)?.activity.messages.round() ?? 0;

  // ── sending ─────────────────────────────────────────────────────────

  /// Why [r] sends nothing, in words, or '' when it can. Only what is simulated
  /// has a way out at all.
  String _silent(_Radio r) => r.use == RadioUse.nobody
      ? 'set to receive only'
      : !r.simulated
          ? 'sending works in the simulation only'
      : xprsIsSelfGenerated(operatorCall())
          ? 'your profile needs a licensed callsign'
          : '';

  /// The callsign the operator answers with on licensed spectrum (6.4.1).
  String Function() operatorCall =
      () {
    final p = ProfileService.instance.activeProfile;
    final on = p?.wireCallsign ?? 'X1';
    return xprsIsSelfGenerated(on) ? p?.heldLicences.firstOrNull ?? on : on;
  };

  /// The person here, by their callsign.
  String Function() person = () => ProfileService.instance.activeProfile?.wireCallsign ?? '';

  bool _mayAnswer(_Radio r) => r.listening && _silent(r).isEmpty;

  /// May [who], under the issued callsign [as], speak through [r]?
  bool _admits(_Radio r, XprsWho who, String as) {
    if (XprsSelf.instance.isMine(who.call) || XprsSelf.instance.isMine(as)) return r.use != RadioUse.nobody;
    return switch (r.use) {
      RadioUse.nobody || RadioUse.owner => false,
      RadioUse.licensed => true,
      RadioUse.chosen => r.allowed.contains(who.call) || r.allowed.contains(as),
    };
  }

  /// Can something go out on [link] now? What the bearer of that name asks.
  bool canSend(String link) => _radios.values.any((r) => r.link == link && _mayAnswer(r));

  /// Say [wire] on [link], in the language it is for: an answer in that of whoever
  /// is answered, else XPRS. Only what the operator here writes in the Regional
  /// room: 9.11.5 lets nothing else onto the channel of another network, and it
  /// is one valley's air. Called by the publisher alone, behind its licence rule
  /// (XprsPublisher._fanOut).
  bool send(String link, String wire) {
    final p = XprsPacket.parse(wire);
    if (p == null || p.type != 'message' || p.has('d') || p.has('x')) return false;
    if ((p['scope'] ?? '') != 'regional') return false;
    var went = false;
    // An answer is for the radio that heard who is answered, and for no other.
    bool answers(_Radio r) =>
        _mayAnswer(r) &&
        kRadioLanguages.any((d) =>
            d.rules != null && r.languages[d.id]!.addressed(p['m'] ?? '', replyTo: p['r'] ?? '') != null);
    final forOne = _radios.values.any(answers);
    for (final r in _radios.values) {
      if (r.link != link || !_mayAnswer(r) || (forOne && !answers(r))) continue;
      for (final d in kRadioLanguages.reversed) {
        final l = r.languages[d.id]!;
        final to = l.addressed(p['m'] ?? '', replyTo: p['r'] ?? '')?.to;
        final hz = to == null ? r.hz : r.towards(to);
        if (!r.speaks(d.id, hz)) continue;
        final frames = l.write(p);
        if (frames.isEmpty) continue;
        for (final f in frames) {
          _transmit(r, d, f, hz);
        }
        went = true;
        break;
      }
    }
    return went;
  }

  void _transmit(_Radio r, RadioLanguageDef d, RadioFrame f, int hz, {String from = ''}) {
    r.capture?.send(f.bytes, d.carrier, hz);
    r.plan?.wait(DateTime.now().millisecondsSinceEpoch, hz);
    r.sent++;
    _note(r, {
      'at': DateTime.now().millisecondsSinceEpoch ~/ 1000,
      'dir': 'out',
      'freq': _mhz(hz),
      'from': from.isEmpty ? operatorCall() : from,
      'kind': d.name,
      'carrier': kRadioCarriers[d.carrier]?.name ?? d.carrier,
      'words': f.words,
      'raw': f.raw,
    });
  }

  /// A line of the traffic, what came in and what went out.
  void _note(_Radio r, Map<String, Object> line) {
    final l = {'n': ++_serial, if (r.simulated) 'simulated': true, ...line};
    r.traffic.insert(0, l);
    history.add(r.callsign, l);
    // Somebody looks at the newest: shown with what comes in the same second.
    if (r.asked?.before == 0 && !(_again?.isActive ?? false)) {
      _again = Timer(const Duration(seconds: 1), () {
        for (final r in _radios.values) {
          if (r.asked?.before == 0) unawaited(_look(r));
        }
      });
    }
    if (r.traffic.where((l) => l['kind'] == line['kind']).length > trafficMax) {
      r.traffic.removeAt(r.traffic.lastIndexWhere((l) => l['kind'] == line['kind']));
    }
    _changed();
  }

  /// The number alone, for a field a person types in.
  static String _mhz(int hz) => xprsFreq(hz).replaceAll('MHz', '');

  void _announce(_Radio r) {
    final say = air;
    // Others are told what is so: a simulation is not.
    if (say == null || r.callsign.isEmpty || !r.listening || r.simulated) return;
    r.saidMs = DateTime.now().millisecondsSinceEpoch;
    final nick = _nickWord(r);
    unawaited(() async {
      await say(XprsPacket.of({
        't': 'identity',
        'f': r.callsign,
        'ts': xprsNowTs(),
        'k': r.npub,
        if (nick.isNotEmpty) 'nick': nick,
      }).encode());
      for (final t in r.tuned.toList()) {
        await say(XprsPacket.of({
          't': 'channel',
          'f': r.callsign,
          'freq': xprsFreq(t.hz),
          'mode': 'fm',
          'kind': 'listen',
          'ts': xprsNowTs(),
        }).encode());
      }
    }()
        .catchError((Object e) {
      LogService.instance.add('radio: not announced: $e');
    }));
  }

  /// A name as `nick:` takes it: one word.
  static String _nickWord(_Radio r) {
    final n = r.nick.isNotEmpty ? r.nick : r.device?.name ?? '';
    final w = n.trim().replaceAll(RegExp(r'\s+'), '-').replaceAll(RegExp(r'[^\w.\-]', unicode: true), '');
    return w.length > 24 ? w.substring(0, 24) : w;
  }

  // ── what a wapp asks ────────────────────────────────────────────────

  /// Set one radio: `{"radio":"X4ABCD", "on":, "simulate":, "gain":, "nick":,
  /// "use":, "allow":, "disallow":, "pager":, "noPager":, "messages":, "positions":}`,
  /// any of them.
  /// Its frequencies: `add` and `remove` one, `first` is the one it speaks on,
  /// `template` sets all of that at once (radio_templates.dart), `own` goes back to what
  /// was set by hand. `share` who decides where it listens (RadioShare), `only` the one it stays on, `up`
  /// moves one up in the order, `ahead` beside `freq` puts its passes first,
  /// and `freq` with `protocol` and `listen` says what is listened for there.
  /// `history` is what the page shows of the past, `{"kind":, "dir":, "before":, "most":}` or
  /// false; it comes with the state. `clearHistory` deletes it, `drop` one line of it,
  /// `turn` puts the pictures of one line upside down. `live`: somebody looks at the
  /// picture that grows.
  /// Returns '' or why not.
  String set(Map<String, dynamic> j) {
    final call = '${j['radio'] ?? ''}'.trim().toUpperCase();
    _Radio? r;
    for (final x in _radios.values) {
      if (x.callsign == call) r = x;
    }
    if (r == null) return 'no such radio';
    if (j['forget'] == true) {
      if (r.device != null) return 'It is plugged in';
      r.again?.cancel();
      _radios.remove(r.id);
      history.clear(r.callsign);
      unawaited(CoreHost.secureStore.write(_secret(r.id), '').catchError((_) {}));
      unawaited(_save());
      _changed();
      return '';
    }
    // What its page shows of the past. Nothing is set by it.
    if (j.containsKey('history')) {
      final h = j['history'];
      r
        ..asked = h is Map
            ? (
                kind: '${h['kind'] ?? ''}',
                dir: '${h['dir'] ?? ''}',
                before: int.tryParse('${h['before'] ?? 0}') ?? 0,
                most: (int.tryParse('${h['most'] ?? 0}') ?? 0).clamp(RadioHistory.pageSize, RadioHistory.pageMost),
              )
            : null
        ..past = const []
        ..pastMore = r.pastRead = false;
      unawaited(_look(r));
      return '';
    }
    if (j['live'] is bool) {
      r.live = j['live'] as bool;
      r._lookedMs = r._lookedFrames = 0;
      return '';
    }
    if (j['turn'] is num) {
      unawaited(_turn(r, (j['turn'] as num).toInt()));
      return '';
    }
    if (j['drop'] is num) {
      unawaited(_dropLine(r, (j['drop'] as num).toInt()));
      return '';
    }
    if (j['clearHistory'] == true) {
      unawaited(history.beyond(r.callsign, RadioHistory.pictures, 0).then((l) => l.forEach(_forgetPictures)));
      history.clear(r.callsign);
      r.traffic.clear();
      unawaited(_look(r));
      _changed();
      return '';
    }
    String tuning() => jsonEncode([
          r!.simulate, r.gain,
          // In whatever order: that is the plan's, and the radio need not stop for it.
          ...[for (final t in r.tuned) jsonEncode([t.hz, t.carriers, t.sky])]..sort(),
        ]);
    final was = tuning();
    if (j['template'] != null) {
      final why = r.wear('${j['template']}');
      if (why.isNotEmpty) return why;
    }
    // A protocol, wherever it is: the radio finds the frequency for it.
    if (j['freq'] == null && j['listen'] is bool) {
      final why = r.listenFor('${j['protocol'] ?? ''}', j['listen'] as bool);
      if (why.isNotEmpty) return why;
    }
    if (RadioShare.values.asNameMap()['${j['share']}'] case final s?) r.share = s;
    for (final what in ['add', 'remove', 'first', 'only', 'up', 'freq']) {
      if (j[what] == null) continue;
      final (hz, why) = _hz('${j[what]}');
      if (why.isNotEmpty) return why;
      final t = r.channel(hz);
      if (what == 'add') {
        if (t != null) return 'It listens there already';
        if (r.tuned.length >= _Radio.tunedMax) return 'A radio listens on ${_Radio.tunedMax} frequencies at most';
        r.shelf.remove(hz); // chosen by hand: as new
        r.tuned.add(_Tuned(hz).._set(j['sky']));
        r.wish = hz;
        continue;
      }
      if (t == null) return 'It does not listen there';
      switch (what) {
        case 'remove':
          if (r.tuned.length == 1) return 'A radio needs one frequency. Add another one first';
          // Where it sends stays, whatever is first now.
          r.says = r.hz == hz ? 0 : r.hz;
          r.tuned.remove(t);
        case 'first':
          r.says = hz;
        case 'only':
          r.only = hz;
        case 'up':
          final at = r.tuned.indexOf(t);
          if (at == 0) continue;
          r.says = r.hz;
          r.tuned
            ..removeAt(at)
            ..insert(at - 1, t);
        default:
          if (j['ahead'] is bool) t.ahead = j['ahead'] as bool;
          final protocol = '${j['protocol'] ?? ''}';
          t._set(j['sky']);
          if (r.languages.containsKey(protocol) && j['listen'] is bool) {
            j['listen'] as bool ? t.off.remove(protocol) : t.off.add(protocol);
          }
      }
    }
    for (final what in ['allow', 'disallow']) {
      if (j[what] == null) continue;
      final c = NostrCrypto.bareCallsign('${j[what]}'.trim()).toUpperCase();
      if (what == 'disallow') {
        r.allowed.remove(c);
        continue;
      }
      final kind = xprsAddressKind(c);
      if (!xprsIsCallsignShaped(c) || !(kind == 'user' || kind == 'station' && !xprsIsSelfGenerated(c))) {
        return 'Write the callsign of a person: one that begins with X1, or a licensed one';
      }
      if (r.allowed.length >= 64) return 'The list holds 64 callsigns';
      r.allowed.add(c);
    }
    for (final what in ['pager', 'noPager']) {
      if (j[what] == null) continue;
      final typed = '${j[what]}'.replaceAll(RegExp(r'\s'), '');
      final n = RegExp(r'^\d{1,7}$').hasMatch(typed) ? int.parse(typed) : 0;
      if (what == 'noPager') {
        r.pagers.remove(n);
        continue;
      }
      if (n < 1 || n > 2097151) return 'The number of a pager is between 1 and 2097151';
      if (!r.pagers.containsKey(n) && r.pagers.length >= _Radio.pagersMax) return 'The list holds ${_Radio.pagersMax} pagers';
      final me = person();
      if (me.isEmpty) return 'There is no profile here yet';
      r.pagers[n] = me;
    }
    if (j['gain'] != null) {
      r.gain = ((num.tryParse('${j['gain']}') ?? r.gain).round()).clamp(0, 100);
    }
    if (j['simulate'] is bool) r.simulate = j['simulate'] as bool;
    if (j['nick'] != null) r.nick = '${j['nick']}'.trim();
    if (RadioUse.values.asNameMap()['${j['use']}'] case final u?) r.use = u;
    final again = was != tuning();
    r.rule();
    for (final l in r.languages.values) {
      for (final k in l.switches.keys.toList()) {
        if (j[k] is bool) l.setSwitch(k, j[k] as bool);
      }
    }
    final on = j['on'] is bool ? j['on'] as bool : r.on;
    r.on = on;
    if (!on) {
      r.error = '';
      r.capture?.stop();
    } else if (r.capture == null) {
      _run(r);
    } else if (again) {
      r.error = '';
      r.capture!.stop(); // starts again when it has let go of the device
    }
    unawaited(_save());
    _changed();
    return '';
  }

  /// What a person typed as a frequency, or why it is none.
  static (int, String) _hz(String typed) {
    final m = double.tryParse(
        typed.trim().toLowerCase().replaceAll('mhz', '').replaceAll(',', '.').trim());
    // "nan" parses, and is neither below nor above anything.
    if (m == null || !m.isFinite) return (0, 'A frequency is a number in MHz, for example 144.800');
    if (m < 24 || m > 2000) return (0, 'A radio listens between 24 and 2000 MHz');
    return ((m * 1e6).round(), '');
  }

  void _changed() => CoreState.instance.changed(CoreState.radio);

  /// The frequency a person knows by a name.
  static String _place(int hz) => [
        for (final d in kRadioLanguages)
          for (final f in d.frequencies)
            if (f.hz == hz) f.name,
      ].firstOrNull ?? '';

  static List<Map<String, Object>> _tunedJson(_Radio r) {
    // A HackRF takes a wide band whatever it is asked, a stick what it needs.
    final hz = [for (final t in r.tuned) t.hz];
    final plan = r.listening ? r.plan : null;
    final turns = plan?.turns ?? radioTurns(hz, 1920000).length > 1;
    return [
      for (final (k, t) in r.tuned.indexed)
        {
          'freq': _mhz(t.hz),
          'name': _place(t.hz),
          'first': t.hz == r.hz,
          'place': k + 1,
          'alone': r.share == RadioShare.one && t.hz == r.alone,
          'ahead': t.ahead,
          'speaks': t.speaks,
          'turns': turns,
          if (turns && plan != null && plan.groups.any((g) => g.contains(t.hz))) ...{
            'now': plan.groups[plan.at].contains(t.hz),
            'busy': plan.busy(t.hz),
            'hourly': ?t.activity.hourly,
            'share': ?plan.part(t.hz),
          },
          'level': t.level.round(),
          'floor': t.floor.round(),
          'frames': t.frames,
          'nearly': t.nearly,
          'sky': t.sky,
          // What was measured there; nothing of it is known beforehand.
          if (t.sky) if (t.watch.shift case final s?) 'shift': '${s < 0 ? '' : '+'}${(s / 1000).toStringAsFixed(1)}',
          'passing': t.sky && t.watch.passing,
          'passes': t.passes.length,
          'lasts': (t.lasts / 60000).ceil(),
          'last': (t.passes.lastOrNull?.end ?? 0) ~/ 1000,
          'next': (t.next(DateTime.now().millisecondsSinceEpoch)?.$1 ?? 0) ~/ 1000,
          'protocols': [
            for (final d in kRadioLanguages)
              {
                'id': d.id,
                'name': d.name,
                'about': d.about,
                'carrier': kRadioCarriers[d.carrier]?.name ?? d.carrier,
                'on': !t.off.contains(d.id),
              },
          ],
        },
    ];
  }

  Map<String, Object> stateJson() => {
        'supported': radiosSupported,
        'radios': [
          for (final r in _radios.values)
            if (r.callsign.isNotEmpty)
              {
                'call': r.callsign,
                'name': r.nick.isNotEmpty ? r.nick : r.model.isEmpty ? 'Radio' : r.model,
                'nick': r.nick,
                'model': r.model,
                'plugged': r.device != null,
                'on': r.on,
                'listening': r.listening,
                'error': r.error,
                'freq': _mhz(r.hz),
                'gain': r.gain,
                'opening': r.opening,
                'protocols': [
                  for (final d in kRadioLanguages)
                    {
                      'id': d.id,
                      'name': d.name,
                      'about': d.about,
                      'on': r.tuned.any((t) => !t.off.contains(d.id)),
                      'freqs': [for (final t in r.tuned) if (!t.off.contains(d.id)) _mhz(t.hz)].join(', '),
                      'usual': _mhz(radioUsual(d, DateTime.now().timeZoneOffset.inMinutes ~/ 60)?.hz ?? r.hz),
                      'heard': r.heardIn[d.id]?.$1 ?? 0,
                      'last': r.heardIn[d.id]?.$2 ?? 0,
                    },
                ],
                'switches': [
                  for (final d in kRadioLanguages)
                    if (r.tuned.any((t) => !t.off.contains(d.id)))
                      for (final w in r.languages[d.id]!.switches.entries)
                      {
                        'id': w.key,
                        'protocol': d.name,
                        'name': d.switches[w.key]?.$1 ?? w.key,
                        'about': d.switches[w.key]?.$2 ?? '',
                        'on': w.value,
                      },
                ],
                'offset': r.offset.round(),
                'frames': r.frames,
                'since': r.sinceMs ~/ 1000,
                'said': r.took['said'] ?? 0,
                'reported': r.took['reported'] ?? 0,
                'xprs': r.took['taken'] ?? 0,
                'sent': r.sent,
                'silent': _silent(r),
                'use': r.use.name,
                'allowed': r.allowed.toList(),
                'pagers': [for (final e in r.pagers.entries) {'number': '${e.key}', 'whose': e.value}],
                'operator': xprsIsSelfGenerated(operatorCall()) ? '' : operatorCall(),
                'simulated': r.simulated,
                // Is there a way out at all? The page offers sending only then.
                'sends': r.simulated,
                'template': r.template?.id ?? 'own',
                'share': r.share.name,
                'why': r.listening && (r.plan?.turns ?? false) ? r.plan!.why : '',
                // A stand-in has no antenna to go back to.
                'antenna': !(r.device?.simulated ?? r.id == 'simulated'),
                'tuned': _tunedJson(r),
                'traffic': r.traffic.take(8).toList(),
                if (r.pictures.on)
                  'picture': {
                    'satellite': r.picture?.satellite ?? RadioPictures.nameOf(0),
                    'seconds': (r.pictures.lastMs - r.pictures.startMs) ~/ 1000,
                    'quality': r.pictures.quality.round(),
                    'silent': (DateTime.now().millisecondsSinceEpoch - r.pictures.lastMs) ~/ 1000,
                    'lines': r.picture?.lines ?? 0,
                    if (r.live && r.picture?.preview != null) 'preview': base64Encode(r.picture!.preview!),
                  },
                if (r.asked case final a?)
                  'history': {
                    'kind': a.kind,
                    'dir': a.dir,
                    'before': a.before,
                    'most': a.most,
                    'read': r.pastRead,
                    'more': r.pastMore,
                    'kept': history.keeps ? RadioHistory.days : 0,
                    'lines': r.past,
                  },
              },
        ],
        // Where each language is usually heard, for a person choosing.
        'templates': [
          for (final w in kRadioTemplates)
            {
              'id': w.id,
              'name': w.name,
              'about': w.about,
              'icon': w.icon,
              'freqs': [for (final p in w.at(_Radio._hours)) _mhz(p.hz)].join(', '),
            },
        ],
        'places': [
          for (final d in kRadioLanguages)
            for (final f in d.frequencies)
              {'freq': _mhz(f.hz), 'name': f.name, 'sky': f.sky},
        ],
      };

  /// For tests: a radio without a device; simulated, it sends into [debugCapture].
  /// Nothing is kept from then on: a test never writes where a person's settings are.
  bool _keeps = true;
  RadioCapture? debugCapture;
  Future<void> debugEndPass(String id) => _develop(_radios[id]!);
  void debugKeepNothing() => _keeps = false;
  void debugRemove(String id) => _radios.remove(id);
  String debugAdd(String id, {bool simulated = false}) {
    _keeps = false;
    final r = _radios[id] = _Radio(id);
    if (simulated) {
      r
        ..device = RadioDevice(id: id, path: '', name: id, permitted: true, simulated: true)
        ..capture = debugCapture;
    }
    _wear(r, NostrKeyGenerator.generateKeyPair().nsec);
    return r.callsign;
  }
}
