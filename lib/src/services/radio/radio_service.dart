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
import '../xprs/xprs_callsign.dart' show xprsIsCallsignShaped, xprsIsSelfGenerated;
import '../xprs/xprs_origin.dart';
import '../xprs/xprs_packet.dart';
import '../xprs/xprs_presence.dart' show xprsAddressKind;
import '../xprs/xprs_self.dart';
import '../xprs/xprs_vocab.dart' show xprsNowTs, xprsParseTs;
import 'fm_receiver.dart' show dopplerEars, radioTurns;
import 'pass_watch.dart';
import 'radio_capture.dart';
import 'radio_languages.dart';
import 'radio_plan.dart';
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
    activity.restore(t['activity']);
    _set(t['sky']);
  }

  /// How much is said there.
  final RadioActivity activity = RadioActivity();
  double level = -120, floor = -120;
  int nearly = 0, frames = 0;

  /// Its owner listens for a satellite there, and not for stations on the ground:
  /// it is followed through its shift, and what passes is learned by listening.
  late bool sky = kRadioLanguages.any((d) => d.frequencies.any((f) => f.hz == hz && f.sky));
  late final PassWatch watch = PassWatch(hz);

  void _set(Object? sky) => this.sky = sky is bool ? sky : this.sky;

  List<String> get carriers => {
        for (final d in kRadioLanguages)
          if (!off.contains(d.id)) d.carrier,
      }.toList();

  Map<String, dynamic> get settings => {
        'hz': hz,
        'off': off.toList(),
        'on': [for (final d in kRadioLanguages) if (!off.contains(d.id)) d.id],
        'sky': sky,
        if (activity.minutes > 0) 'activity': activity.kept,
        if (watch.passes.isNotEmpty) 'passes': [for (final p in watch.passes) p.kept],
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
  /// first; an answer, where who is answered was heard.
  final List<_Tuned> tuned = [_Tuned(kAprsHz)];
  static const int tunedMax = 4;
  int get hz => tuned.first.hz;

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
  int serial = 0;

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
        'gain': gain,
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

  void dispose() {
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
      ..gain = (j['gain'] as num?)?.toInt() ?? 60;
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
      [for (final t in r.tuned) RadioTuning(t.hz, t.carriers, ears: t.sky ? dopplerEars(t.hz) : const [0])];

  /// Where the radio goes next, if anywhere. Runs with the level, every two seconds.
  void _follow(_Radio r, int hz) {
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final t in r.tuned) {
      if (t.watch.close(now)) {
        LogService.instance.add('radio: ${r.callsign}: a pass on ${xprsFreq(t.hz)}, ${t.watch.passes.last.packets} packets');
        unawaited(_save());
      }
    }
    final plan = r.plan;
    if (plan == null) return;
    // Something passes there now, or is due.
    final pass = r.tuned
        .where((t) => t.sky && (t.watch.passing || (t.watch.next(now)?.$1 ?? now + 1) <= now))
        .firstOrNull
        ?.hz;
    final to = plan.tick(now, hz, pass: pass);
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
            sky: (hz) => r.channel(hz)?.sky ?? false, known: (hz) => (r.channel(hz)?.watch.cycle ?? 0) > 0);
        if (r.wish != 0) r.plan!.wait(DateTime.now().millisecondsSinceEpoch, r.wish);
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
    t.frames++;
    r.frames++;
    r.offset = offset;
    final now = DateTime.now().millisecondsSinceEpoch;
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
    r.traffic.insert(0, {'n': ++r.serial, if (r.simulated) 'simulated': true, ...line});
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
  /// and `freq` with `protocol` and `listen` says what is listened for there.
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
      unawaited(CoreHost.secureStore.write(_secret(r.id), '').catchError((_) {}));
      unawaited(_save());
      _changed();
      return '';
    }
    String tuning() => jsonEncode([r!.simulate, r.gain, for (final t in r.tuned) [t.hz, t.carriers, t.sky]]);
    final was = tuning();
    // A protocol, wherever it is: the radio finds the frequency for it.
    if (j['freq'] == null && j['listen'] is bool) {
      final why = r.listenFor('${j['protocol'] ?? ''}', j['listen'] as bool);
      if (why.isNotEmpty) return why;
    }
    for (final what in ['add', 'remove', 'first', 'freq']) {
      if (j[what] == null) continue;
      final (hz, why) = _hz('${j[what]}');
      if (why.isNotEmpty) return why;
      final t = r.channel(hz);
      if (what == 'add') {
        if (t != null) return 'It listens there already';
        if (r.tuned.length >= _Radio.tunedMax) return 'A radio listens on ${_Radio.tunedMax} frequencies at most';
        r.tuned.add(_Tuned(hz).._set(j['sky']));
        r.wish = hz;
        continue;
      }
      if (t == null) return 'It does not listen there';
      switch (what) {
        case 'remove':
          if (r.tuned.length == 1) return 'A radio needs one frequency. Add another one first';
          r.tuned.remove(t);
        case 'first':
          r.tuned
            ..remove(t)
            ..insert(0, t);
        default:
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
          'first': k == 0,
          'turns': turns,
          if (turns && plan != null && plan.groups.any((g) => g.contains(t.hz))) ...{
            'now': plan.groups[plan.at].contains(t.hz),
            'busy': plan.busy(t.hz),
            'hourly': ?t.activity.hourly,
            'share': ?plan.share(t.hz),
          },
          'level': t.level.round(),
          'floor': t.floor.round(),
          'frames': t.frames,
          'nearly': t.nearly,
          'sky': t.sky,
          // What was measured there; nothing of it is known beforehand.
          if (t.sky) if (t.watch.shift case final s?) 'shift': '${s < 0 ? '' : '+'}${(s / 1000).toStringAsFixed(1)}',
          'passing': t.sky && t.watch.passing,
          'passes': t.watch.passes.length,
          'lasts': (t.watch.lasts / 60000).ceil(),
          'last': (t.watch.passes.lastOrNull?.end ?? 0) ~/ 1000,
          'next': (t.watch.next(DateTime.now().millisecondsSinceEpoch)?.$1 ?? 0) ~/ 1000,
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

  /// The newest of each protocol, so that a busy one does not hide a quiet one.
  static List<Map<String, Object>> _shown(_Radio r) {
    final n = <Object?, int>{};
    return r.traffic.where((l) => (n[l['kind']] = (n[l['kind']] ?? 0) + 1) <= 12).take(36).toList();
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
                // A stand-in has no antenna to go back to.
                'antenna': !(r.device?.simulated ?? r.id == 'simulated'),
                'tuned': _tunedJson(r),
                'traffic': _shown(r),
              },
        ],
        // Where each language is usually heard, for a person choosing.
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
