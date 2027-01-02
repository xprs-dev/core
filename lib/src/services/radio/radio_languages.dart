/*
 * radio_languages -- what a radio understands, in two layers.
 *
 *   A CARRIER is how bits travel on a channel: tones, a rate, how a frame
 *   begins and ends, its checksum. It turns the signal into frames and knows
 *   nothing of what they say. Today: AX.25 at 1200 baud, and POCSAG.
 *
 *   A LANGUAGE is what a frame says: who sent it, in which words, and which
 *   XPRS packets come of it (XPRS.md 9.11.5). It names the carrier it rides
 *   on. Today: XPRS and APRS, both on AX.25, and the messages of pagers.
 *
 * They are apart because they do not go together one to one. Several languages
 * share a carrier on one frequency, as XPRS and APRS do: each frame is offered
 * to them in the order of [kRadioLanguages], and the first that knows it takes
 * it. And several carriers can listen to one channel at once: the worker
 * hands the same sound to each.
 *
 * To add one:
 *   - aircraft (ADS-B, 1090 MHz): a carrier that needs the samples
 *     themselves and not the sound, so FmReceiver is not in its way, and a
 *     language that writes positions.
 *   The key of the radio, its settings, the traffic a person sees, the page
 *   and the receive door stay as they are: they work from these two lists.
 *
 * Pure: frames in, words and packets out.
 */
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;

import '../bridges/xprs_networks.dart';
import '../xprs/xprs_origin.dart' show xprsCarriedMessage;
import '../xprs/xprs_packet.dart';
import '../xprs/xprs_vocab.dart' show xprsNowTs;
import 'aprs_gateway.dart';
import 'ax25.dart';
import 'lrpt/lrpt_receiver.dart';
import 'packet_modem.dart';
import 'pocsag.dart';

/// A decoder at work on one channel.
abstract class RadioCarrier {
  /// The sound of the channel, 48000 values a second, in hertz off its middle.
  void take(Float64List sound);

  /// Frames that nearly came through, since the start.
  int get nearly;
}

/// One that is given the whole band and not the sound of an ear, and measures itself how
/// far off the middle its sender is, in hertz, and how good it is, in dB.
abstract class WideCarrier implements RadioCarrier {
  double get offset;
  double get quality;
}

/// The frames of a weather satellite (LRPT). Most of what it sends only fills the time:
/// of that one frame in a while is given on, which says that it is there.
class LrptCarrier implements WideCarrier {
  LrptCarrier(void Function(Uint8List frame) onFrame, int sums) {
    _rx = LrptReceiver(192000, (f) {
      if (f[1] & 63 == 5 || _filling++ % 16 == 0) onFrame(f);
    }, sums: sums);
  }
  late final LrptReceiver _rx;
  int _filling = 0;

  @override
  void take(Float64List sound) => _rx.take(sound);
  @override
  int get nearly => _rx.broken;
  @override
  double get offset => _rx.offsetHz;
  @override
  double get quality => _rx.quality;
}

class RadioCarrierDef {
  const RadioCarrierDef(this.id, this.name, this.make, {this.wide = false});
  final String id, name;

  /// `sums`: what [FmReceiver.sums] says, for one that is [wide].
  final RadioCarrier Function(void Function(Uint8List frame) onFrame, int sums) make;

  /// It is given the band ([FmReceiver.band]) and not the sound, and finds the shift of
  /// its sender itself.
  final bool wide;
}

/// Every carrier this build can decode.
final Map<String, RadioCarrierDef> kRadioCarriers = {
  'ax25': RadioCarrierDef('ax25', 'AX.25, 1200 baud', (f, _) => PacketModem(f)),
  'pocsag': RadioCarrierDef('pocsag', 'POCSAG', (f, _) => Pocsag(f)),
  'lrpt': RadioCarrierDef('lrpt', 'LRPT, 72000 symbols a second', LrptCarrier.new, wide: true),
};

/// What became of a frame, for the list a person reads. `toYou`: private words for
/// somebody here. `service`: clocks and names, which nobody said.
enum RadioTook { said, reported, taken, repeated, tooSoon, notForUs, off, read, toYou, service }

class RadioHeard {
  const RadioHeard(this.took, this.from, this.words, this.packets,
      {this.raw = '', this.through = '', this.answer, this.to = '', this.text = '', this.id = ''});
  final RadioTook took;
  final String from;

  /// In plain words, for the list on the page of the radio.
  final String words;
  final List<XprsPacket> packets;

  /// The frame as people of that language write it.
  final String raw;

  /// Who repeated it last, when it was not heard from its sender.
  final String through;

  /// Words for somebody of this station ([RadioStation.isOurs]): who, the words
  /// alone, and what the network calls the message.
  final String to, text, id;

  /// What the language owes the sender at once (APRS: "received"), or null.
  /// Said only where this radio can send and a licensed operator answers for it.
  final RadioFrame? answer;
}

/// Something to send, in one language.
class RadioFrame {
  const RadioFrame(this.bytes, this.words, this.raw);
  final Uint8List bytes;
  final String words, raw;
}

/// Who is asking: what a language needs to know of this station.
class RadioStation {
  const RadioStation(
      {required this.call, required this.isOurs, required this.origin, required this.operator, this.senderOf, this.hz, this.pagerOf});

  /// The frequency of the frame being read.
  final int Function()? hz;

  /// Whose pager has this number, of the people here; null when nobody's.
  final String? Function(int pager)? pagerOf;

  /// Who sent the message [id] of [network], if this radio brought it in within
  /// a day; what a language forgot at a restart.
  final String? Function(String network, String id)? senderOf;

  /// The issued callsign that answers for what is transmitted here (6.4.1).
  final String Function() operator;

  /// The station that carries this in, for `via:`.
  final String Function() call;

  /// A callsign of somebody on this device, or of somebody it speaks for on
  /// that network.
  final bool Function(String call) isOurs;

  /// The fields that say how words of [network] reached this radio: its
  /// bearer and its frequency (xprs_origin.dart).
  final Map<String, String> Function(String network) origin;
}

/// One language, as one radio speaks it: it may keep what it heard, to tell
/// a repeat from something new.
abstract class RadioLanguage {
  /// What the frame says, or null when it is not in this language.
  RadioHeard? read(Uint8List frame, int nowMs);

  /// [p], said by the operator of this station, as frames of this language
  /// (several where one holds too little); none when it is not this language's
  /// to say. An answer goes back in the
  /// language of the sender: that is asked of each in turn ([kRadioLanguages]
  /// from the last), and XPRS, which can say anything, comes last.
  List<RadioFrame> write(XprsPacket p) => const [];

  /// Whom, of those heard here, [words] are for, and the words without the
  /// name; null when nobody. Asked before anything of others is sent.
  ({String to, String text})? addressed(String words, {String replyTo = ''}) => null;

  /// Was [call] heard here?
  bool heard(String call) => false;

  /// [text] of [from], who need not be the operator, to [to]. None where the
  /// language has no way to name an author beside the one who transmits.
  List<RadioFrame> say(String from, String to, String text) => const [];

  /// The owner's switches of this language, by name.
  Map<String, bool> get switches => const {};
  void setSwitch(String name, bool on) {}

  /// Its packets already name this station in `via:`, so the service puts
  /// them on the local lanes itself. A packet that was XPRS all along is
  /// bridged like anything heard.
  bool get translates => true;
}

class RadioFrequency {
  const RadioFrequency(this.hz, this.name, {this.sky = false, this.zones});
  final int hz;
  final String name;

  /// The hours from UTC where it is the usual one; null where it is never that.
  final (int, int)? zones;

  /// Usually a satellite: what somebody who chooses it starts with.
  final bool sky;
}

class RadioLanguageDef {
  const RadioLanguageDef(this.id, this.name, this.about, this.carrier, this.frequencies, this.make,
      {this.switches = const {}, this.rules, this.asked = false, this.speaks = true});
  final String id, name;

  /// What other networks have to know of it (xprs_router.dart). None for XPRS
  /// itself, which is not another network.
  final XprsNetworkRules? rules;

  /// Listened for only on its own preset frequencies, or where a person switches it
  /// on: what is heard there may be meant for one person.
  final bool asked;

  /// Somebody can answer in it. Nobody answers a pager network or a weather satellite.
  final bool speaks;

  /// One line for a person who does not know it.
  final String about;

  /// The carrier it rides on ([kRadioCarriers]).
  final String carrier;

  /// Where it is usually heard.
  final List<RadioFrequency> frequencies;
  final RadioLanguage Function(RadioStation at) make;

  /// What its switches are called, for a person: name to (title, one line).
  final Map<String, (String, String)> switches;
}

/// Every language this build understands, in the order a frame is offered:
/// the one that can be told for certain comes first.
final List<RadioLanguageDef> kRadioLanguages = [
  RadioLanguageDef('xprs', 'XPRS', 'XPRS between licensed operators', 'ax25',
      const [], (_) => XprsOnAir()),
  RadioLanguageDef(
      'aprs',
      'APRS',
      'The network of radio amateurs',
      'ax25',
      const [
        RadioFrequency(144800000, 'APRS in Europe and Africa', zones: (-2, 7)),
        RadioFrequency(144390000, 'APRS in North America', zones: (-11, -3)),
        RadioFrequency(145175000, 'APRS in Australia', zones: (10, 12)),
        RadioFrequency(144640000, 'APRS in Japan', zones: (9, 9)),
        RadioFrequency(145825000, 'APRS over the space station', sky: true),
        RadioFrequency(432500000, 'APRS in Europe, 70 cm'),
      ],
      (at) => AprsOnAir(at),
      switches: {
        'messages': ('Messages in the chat', 'Shown in the Regional chat'),
        'bulletins': ('Announcements in the chat', 'Notices, often repeated'),
        'positions': ('Positions on the map', 'Also weather and sensors'),
      },
      rules: xprsNetworkRules('aprs')),
  RadioLanguageDef(
      'pagers',
      'Pagers',
      'Text messages to pagers (POCSAG)',
      'pocsag',
      const [
        RadioFrequency(PagersOnAir.dapnetHz, 'Pagers of radio amateurs in Europe (DAPNET)'),
      ],
      (at) => PagersOnAir(at),
      switches: {
        'news': ('News in the chat', 'Sent to all pagers. Shown in the Regional chat'),
      },
      asked: true,
      speaks: false),
  RadioLanguageDef(
      'weather',
      'Weather pictures',
      'Clouds, land and sea, from the satellites METEOR-M',
      'lrpt',
      const [
        RadioFrequency(137900000, 'Weather satellites METEOR-M', sky: true),
        RadioFrequency(137100000, 'Weather satellites METEOR-M, second frequency', sky: true),
      ],
      (_) => WeatherPictures(),
      asked: true,
      speaks: false),
];

/// Where [language] is usually heard, for somebody whose clock is [hours] from UTC;
/// null for a language that is at home nowhere.
RadioFrequency? radioUsual(RadioLanguageDef language, int hours) =>
    language.frequencies
        .where((f) => f.zones != null && hours >= f.zones!.$1 && hours <= f.zones!.$2)
        .firstOrNull ??
    language.frequencies.firstOrNull;

/// What a radio listens for on [hz] before its owner says otherwise: on a preset
/// what is known to be there, elsewhere everything that is not only [asked] for.
Set<String> radioOffAt(int hz) {
  final there = {
    for (final d in kRadioLanguages)
      if (d.frequencies.any((f) => f.hz == hz)) d.carrier,
  };
  return {
    for (final d in kRadioLanguages)
      if (there.isEmpty ? d.asked : !there.contains(d.carrier)) d.id,
  };
}

/// The pictures of weather satellites. A frame says nothing by itself: they are put
/// together in radio_pictures.dart, and RadioService hands them there.
class WeatherPictures extends RadioLanguage {
  @override
  RadioHeard? read(Uint8List frame, int nowMs) => null;
}

/// Messages to pagers. One to a single pager is private (owner, 31 December): it
/// becomes a one-to-one message for the person here whose pager it is, and of the
/// others nothing is kept or passed on. What is sent to every pager is news, and is
/// said in the Regional chat.
///
/// Nothing in a frame says which of the two it is; the number does, and every network
/// has its own. Those of DAPNET are in its software (SkyperProtocol.java).
class PagersOnAir extends RadioLanguage {
  PagersOnAir(this.at);
  final RadioStation at;
  static const int dapnetHz = 439987500;

  /// The clocks, and the callsign every sender says of itself.
  static const Set<int> _service = {8, 200, 208, 216, 224, 2504};
  static const int _names = 4512, _news = 4520, _channels = 1000;

  static const int againMs = 10 * 60 * 1000, newsAgainMs = 12 * 60 * 60 * 1000;
  final Map<String, int> _said = {};
  bool news = true;

  @override
  Map<String, bool> get switches => {'news': news};
  @override
  void setSwitch(String name, bool on) {
    if (name == 'news') news = on;
  }

  static String nameOf(int pager) => 'PG${'$pager'.padLeft(7, '0')}';

  @override
  RadioHeard? read(Uint8List frame, int nowMs) {
    final m = PagerMessage.parse(frame);
    if (m == null) return null;
    final raw = 'POCSAG ${m.baud} baud, pager ${m.pager}, kind ${m.kind}';
    if (at.hz?.call() == dapnetHz) {
      if (_service.contains(m.pager)) {
        return RadioHeard(RadioTook.service, m.pager == 8 ? 'A sender' : 'Clock', m.text, const [], raw: raw);
      }
      if (m.pager == _names || m.pager == _news) return _skyper(m, raw, nowMs);
      if (m.pager > _channels && m.pager < _channels + 96) return _toAll(m.pager, m.text, raw, nowMs);
    }
    final who = 'Pager ${m.pager}', words = m.text.isEmpty ? 'A call without words' : m.text;
    // A network of many senders says each message several times.
    if (_again('${m.pager}|$words', nowMs, againMs)) {
      return RadioHeard(RadioTook.repeated, who, words, const [], raw: raw);
    }
    final whose = at.pagerOf?.call(m.pager) ?? '';
    return whose.isEmpty
        ? RadioHeard(RadioTook.read, who, words, const [], raw: raw)
        : RadioHeard(RadioTook.toYou, who, words, [_message(m.pager, words, nowMs, to: whose)], raw: raw);
  }

  /// News as the Skyper pagers take it: the channel and a number before the words,
  /// and every letter moved up by one. Or the name of a channel.
  RadioHeard _skyper(PagerMessage m, String raw, int nowMs) {
    final names = m.pager == _names, a = m.raw, head = names ? 3 : 2;
    final channel = a.length > head ? a.codeUnitAt(names ? 1 : 0) - 0x1f : 0;
    if (channel < 1 || channel > 95) return RadioHeard(RadioTook.service, 'News', m.text, const [], raw: raw);
    final words = Pocsag.plain(Pocsag.moved(a.substring(head)));
    if (!names) return _toAll(_channels + channel, words, raw, nowMs);
    return RadioHeard(RadioTook.service, 'News channel $channel', words, [
      if (news && words.isNotEmpty)
        XprsPacket.of({
          't': 'identity',
          'f': nameOf(_channels + channel),
          'ts': xprsNowTs(nowMs - nowMs % 60000),
          'scope': 'regional',
          ...at.origin('pager'),
          'nick': words,
          'via': at.call(),
        }),
    ], raw: raw);
  }

  RadioHeard _toAll(int channel, String words, String raw, int nowMs) {
    final who = 'News ${channel - _channels}';
    if (words.isEmpty || !news) return RadioHeard(RadioTook.off, who, words, const [], raw: raw);
    // Sent for both kinds of pager, and again and again.
    if (_again('$channel|$words', nowMs, newsAgainMs)) {
      return RadioHeard(RadioTook.repeated, who, words, const [], raw: raw);
    }
    return RadioHeard(RadioTook.said, who, words, [_message(channel, words, nowMs)], raw: raw);
  }

  XprsPacket _message(int pager, String words, int nowMs, {String to = ''}) => xprsCarriedMessage(
      from: nameOf(pager),
      words: words,
      // The same news is the same message at every station; a private one is said
      // again on another day in the same words, and is another one.
      id: sha256.convert(utf8.encode('$pager|$words${to.isEmpty ? '' : '|${nowMs ~/ againMs}'}')).toString().substring(0, 16),
      atMs: nowMs,
      station: at.call(),
      origin: at.origin('pager'),
      to: to,
      scope: to.isEmpty ? 'regional' : '');

  bool _again(String key, int nowMs, int within) {
    final had = _said.remove(key);
    _said[key] = nowMs;
    if (_said.length > 512) _said.remove(_said.keys.first);
    return had != null && nowMs - had < within;
  }
}

/// XPRS in an AX.25 frame: the information field already is a packet
/// (app/docs/spectrum.md 8.1), signed by its author. It goes on as it is.
class XprsOnAir extends RadioLanguage {
  @override
  bool get translates => false;

  @override
  RadioHeard? read(Uint8List frame, int nowMs) {
    final f = Ax25Frame.parse(frame);
    if (f == null) return null;
    final text = f.text;
    if (!text.startsWith('t:')) return null;
    final p = XprsPacket.parse(text.trimRight());
    if (p == null) return null;
    return RadioHeard(RadioTook.taken, p['f'] ?? f.from, p['m'] ?? p.type, [p],
        raw: '$f', through: f.direct ? '' : f.heardFrom);
  }

  @override
  List<RadioFrame> write(XprsPacket p) {
    final wire = p.encode();
    final f = Ax25Frame(p['f'] ?? '', kXprsToCall, const [], Uint8List.fromList(utf8.encode(wire)));
    if (f.info.length > 256) return const [];
    return [RadioFrame(f.encode(), p['m'] ?? p.type, '$f')];
  }
}

/// The address field of what we send. APRS software reads the name of the
/// sending software from it; `APZ` is the range left for trying things out,
/// until a name of our own is registered (app/docs/spectrum.md 8.1).
const String kXprsToCall = 'APZXPR';

class AprsOnAir extends RadioLanguage {
  AprsOnAir(RadioStation at)
      : gateway = AprsGateway(
            station: at.call,
            isOurs: at.isOurs,
            operator: at.operator,
            senderOf: (id) => at.senderOf?.call('aprs', id),
            origin: () => at.origin('aprs'));
  final AprsGateway gateway;

  @override
  Map<String, bool> get switches =>
      {'messages': gateway.messages, 'bulletins': gateway.bulletins, 'positions': gateway.positions};

  @override
  void setSwitch(String name, bool on) {
    if (name == 'messages') gateway.messages = on;
    if (name == 'bulletins') gateway.bulletins = on;
    if (name == 'positions') gateway.positions = on;
  }

  @override
  RadioHeard? read(Uint8List frame, int nowMs) {
    final f = Ax25Frame.parse(frame);
    if (f == null) return null;
    return gateway.take(f, nowMs);
  }

  @override
  List<RadioFrame> write(XprsPacket p) => gateway.answer(p);

  @override
  ({String to, String text})? addressed(String words, {String replyTo = ''}) =>
      gateway.addressed(words, replyTo: replyTo);

  @override
  bool heard(String call) => gateway.heard(call);

  @override
  List<RadioFrame> say(String from, String to, String text) => gateway.say(from, to, text);
}
