/*
 * radio_languages -- what a radio understands, in two layers.
 *
 *   A CARRIER is how bits travel on a channel: tones, a rate, how a frame
 *   begins and ends, its checksum. It turns the signal into frames and knows
 *   nothing of what they say. Today: AX.25 at 1200 baud.
 *
 *   A LANGUAGE is what a frame says: who sent it, in which words, and which
 *   XPRS packets come of it (XPRS.md 9.11.5). It names the carrier it rides
 *   on. Today: XPRS and APRS, both on AX.25.
 *
 * They are apart because they do not go together one to one. Several languages
 * share a carrier on one frequency, as XPRS and APRS do: each frame is offered
 * to them in the order of [kRadioLanguages], and the first that knows it takes
 * it. And several carriers can listen to one channel at once: the worker
 * hands the same sound to each.
 *
 * To add one:
 *   - pagers (POCSAG, 512 to 2400 baud on a narrow FM channel): a carrier
 *     beside PacketModem, and a language that reads its messages;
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

import '../bridges/xprs_router.dart' show XprsNetworkRules;
import '../xprs/xprs_packet.dart';
import 'aprs_gateway.dart';
import 'ax25.dart';
import 'packet_modem.dart';

/// A decoder at work on one channel.
abstract class RadioCarrier {
  /// The sound of the channel, 48000 values a second, in hertz off its middle.
  void take(Float64List sound);

  /// Frames that nearly came through, since the start.
  int get nearly;
}

class RadioCarrierDef {
  const RadioCarrierDef(this.id, this.name, this.make);
  final String id, name;
  final RadioCarrier Function(void Function(Uint8List frame) onFrame) make;
}

/// Every carrier this build can decode.
final Map<String, RadioCarrierDef> kRadioCarriers = {
  'ax25': RadioCarrierDef('ax25', 'AX.25, 1200 baud', PacketModem.new),
};

/// What became of a frame, for the list a person reads.
enum RadioTook { said, reported, taken, repeated, tooSoon, notForUs, off }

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
      {required this.call, required this.isOurs, required this.origin, required this.operator, this.senderOf});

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
  const RadioFrequency(this.hz, this.name);
  final int hz;
  final String name;
}

class RadioLanguageDef {
  const RadioLanguageDef(this.id, this.name, this.about, this.carrier, this.frequencies, this.make,
      {this.switches = const {}, this.rules});
  final String id, name;

  /// What other networks have to know of it (xprs_router.dart). None for XPRS
  /// itself, which is not another network.
  final XprsNetworkRules? rules;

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
  RadioLanguageDef('xprs', 'XPRS', 'Messages of this network, sent by licensed operators', 'ax25',
      const [], (_) => XprsOnAir()),
  RadioLanguageDef(
      'aprs',
      'APRS',
      'Messages, positions and weather of radio amateurs',
      'ax25',
      const [
        RadioFrequency(144800000, 'APRS in Europe, Africa and the Middle East'),
        RadioFrequency(144390000, 'APRS in North America'),
        RadioFrequency(145175000, 'APRS in Australia'),
        RadioFrequency(144640000, 'APRS in Japan'),
        RadioFrequency(145825000, 'APRS over the space station and satellites'),
        RadioFrequency(432500000, 'APRS in Europe, 70 cm band'),
      ],
      (at) => AprsOnAir(at),
      switches: {
        'messages': ('Messages into the Regional chat', 'People near you on XPRS see them too'),
        'bulletins': ('Announcements into the Regional chat', 'Bulletins said to everybody, often repeated'),
        'positions': ('Positions and weather to the map', 'Where stations are, and what they measure'),
      },
      // Five messages of 67 characters; a shared channel, so little of it.
      rules: const XprsNetworkRules('aprs', licensed: true, longest: 335, hourly: 60, hourlyEach: 20)),
];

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
