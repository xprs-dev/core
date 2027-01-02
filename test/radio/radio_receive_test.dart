// A frame as radio samples, with noise and a sender off its frequency, all
// the way to the XPRS packet a person reads. Nothing is transmitted: the
// samples are made here.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart' show NostrKeyGenerator;
import 'package:test/test.dart';
import 'package:xprs_core/src/profile/device_identity.dart';
import 'package:xprs_core/src/services/bridges/xprs_network_xprs.dart';
import 'package:xprs_core/src/services/bridges/xprs_router.dart';
import 'package:xprs_core/src/services/people/xprs_index.dart';
import 'package:xprs_core/src/services/people/xprs_people.dart';
import 'package:xprs_core/src/services/radio/aprs.dart';
import 'package:xprs_core/src/services/radio/aprs_gateway.dart';
import 'package:xprs_core/src/services/radio/ax25.dart';
import 'package:xprs_core/src/services/radio/fm_receiver.dart';
import 'package:xprs_core/src/services/radio/packet_modem.dart';
import 'package:xprs_core/src/services/radio/radio_capture.dart';
import 'package:xprs_core/src/services/radio/radio_languages.dart';
import 'package:xprs_core/src/services/radio/radio_service.dart';
import 'package:xprs_core/src/services/radio/radio_types.dart';
import 'package:xprs_core/src/services/xprs/xprs_monitor.dart';
import 'package:xprs_core/src/services/receive/wapp_delivery.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_origin.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_vocab.dart' show xprsNowTs;

Ax25Frame frame(String from, String info, {String to = 'APRS', List<String> path = const ['WIDE1-1']}) =>
    Ax25Frame(from, to, path, Uint8List.fromList(utf8.encode(info)));

/// The samples a radio tuned to FmReceiver.tuneFor delivers.
Uint8List samples(Float64List sound,
    {required int rate, required bool signed, double noise = 0, double off = 0, int seed = 1}) {
  final rnd = math.Random(seed);
  double gauss() =>
      math.sqrt(-2 * math.log(1 - rnd.nextDouble())) * math.cos(2 * math.pi * rnd.nextDouble());
  final per = rate ~/ kAudioRate;
  final out = Uint8List(sound.length * per * 2);
  var turn = 0.0;
  var n = 0;
  for (final hz in sound) {
    for (var k = 0; k < per; k++) {
      turn += 2 * math.pi * (rate / 4 + hz + off) / rate;
      final i = 40 * math.cos(turn) + noise * gauss(), q = 40 * math.sin(turn) + noise * gauss();
      if (signed) {
        out[n++] = i.round().clamp(-128, 127) & 0xff;
        out[n++] = q.round().clamp(-128, 127) & 0xff;
      } else {
        out[n++] = (i + 127.5).round().clamp(0, 255);
        out[n++] = (q + 127.5).round().clamp(0, 255);
      }
    }
  }
  return out;
}

List<Ax25Frame> receive(Uint8List b, {required int rate, required bool signed}) {
  final got = <Ax25Frame>[];
  final rx = FmReceiver(rate: rate, signed: signed);
  final modem = PacketModem((f) => got.add(Ax25Frame.parse(f)!));
  for (var at = 0; at < b.length; at += 65536) {
    modem.take(rx.take(Uint8List.sublistView(b, at, math.min(at + 65536, b.length))));
  }
  return got;
}

Map<String, String> onAprs() => XprsOrigin.fields(network: 'aprs', link: 'vhf', hz: 144800000);

class _Air implements RadioCapture {
  final sent = <Ax25Frame>[];
  final on = <int>[];
  @override
  void send(Uint8List frame, String carrier, int hz) {
    sent.add(Ax25Frame.parse(frame)!);
    on.add(hz);
  }
  @override
  void stop() {}
  @override
  dynamic noSuchMethod(Invocation i) => null;
}

void main() {
  const minute = 1798624800000; // a whole minute

  group('the air', () {
    test('a clean frame, on both kinds of radio', () {
      final f = frame('CT1ABC-9', ':X1QZ3N   :hello{12');
      for (final (rate, signed) in [(960000, false), (1920000, true)]) {
        final s = samples(PacketModem.modulate(f.encode()), rate: rate, signed: signed);
        final got = receive(s, rate: rate, signed: signed);
        expect(got.map((g) => '$g'), ['CT1ABC-9>APRS,WIDE1-1::X1QZ3N   :hello{12'], reason: '$rate');
      }
    });

    test('nine of ten in noise, whatever the balance of the tones', () {
      for (final lift in [0.5, 1.0, 2.0]) {
        var ok = 0;
        for (var k = 0; k < 10; k++) {
          final f = frame('CT1ABC-9', '>number $k of ten, a line of a usual length');
          final s = samples(PacketModem.modulate(f.encode(), lift: lift, deviation: 2500),
              rate: 960000, signed: false, noise: 60, seed: k);
          ok += receive(s, rate: 960000, signed: false).length;
        }
        expect(ok, greaterThanOrEqualTo(9), reason: 'lift $lift');
      }
    });

    test('a sender 2 kHz off its frequency', () {
      final s = samples(PacketModem.modulate(frame('CT1ABC', '>off').encode()),
          rate: 960000, signed: false, off: 2000, noise: 20);
      expect(receive(s, rate: 960000, signed: false), hasLength(1));
    });

    test('noise alone makes no frame', () {
      final s = samples(Float64List(kAudioRate * 5), rate: 960000, signed: false, noise: 60);
      expect(receive(s, rate: 960000, signed: false), isEmpty);
    });
  });

  group('several frequencies', () {
    test('together where the radio is wide enough, in turn where not', () {
      List<List<int>> t(List<int> hz, int rate) => [for (final x in radioTurns(hz, rate)) x.hz];
      expect(t([144800000], 960000), [[144800000]]);
      expect(radioTurns([144800000], 960000).single.centre, 144560000);
      expect(t([145825000, 144800000], 1920000), [[144800000, 145825000]]);
      expect(t([145825000, 144800000], 960000), [[145825000], [144800000]], reason: 'the first one first');
      expect(t([144800000, 437550000, 145825000], 1920000), [[144800000, 145825000], [437550000]]);
      // A stick takes more samples only when that spares it taking turns.
      expect(radioRate([144800000], signed: false), 960000);
      expect(radioRate([144800000, 145825000], signed: false), 1920000);
      expect(radioRate([144800000, 437550000], signed: false), 960000);
      expect(radioRate([144800000], signed: true), 1920000);
      final rnd = math.Random(3);
      for (var k = 0; k < 200; k++) {
        final hz = {for (var i = 0; i < 4; i++) 144000000 + rnd.nextInt(80) * 25000}.toList();
        for (final x in radioTurns(hz, 1920000)) {
          for (final h in x.hz) {
            expect((h - x.centre).abs(), inInclusiveRange(12500, 1920000 * 0.36 + 1), reason: '$hz');
          }
        }
      }
    });

    test('two senders at once, each on its frequency', () {
      const hz = [144800000, 145825000], rate = 1920000;
      final centre = radioTurns(hz, rate).single.centre;
      final sent = [
        for (final (k, h) in hz.indexed)
          samples(PacketModem.modulate(frame('CT${k + 1}ABC', '>on $h').encode()),
              rate: rate, signed: true, noise: 10, off: h - centre - rate / 4, seed: k),
      ];
      final both = Uint8List(math.min(sent[0].length, sent[1].length) & ~1);
      int signed(int b) => b > 127 ? b - 256 : b;
      for (var i = 0; i < both.length; i++) {
        both[i] = ((signed(sent[0][i]) + signed(sent[1][i])) ~/ 2) & 0xff;
      }
      for (final (k, h) in hz.indexed) {
        final got = <String>[];
        final rx = FmReceiver(rate: rate, signed: true, shift: h - centre);
        final modem = PacketModem((f) => got.add('${Ax25Frame.parse(f)}'));
        for (var at = 0; at < both.length; at += 65536) {
          modem.take(rx.take(Uint8List.sublistView(both, at, math.min(at + 65536, both.length))));
        }
        expect(got, ['CT${k + 1}ABC>APRS,WIDE1-1:>on $h']);
      }
    });

    test('added, removed, one of them the first; answered where somebody was heard', () {
      final s = RadioService.instance;
      final air = _Air(), was = s.operatorCall, door = <String>[];
      s
        ..debugCapture = air
        ..operatorCall = (() => 'CT7ME')
        ..deliver = ((w, bearer, freq) => door.add('$bearer $freq ${utf8.decode(w)}'));
      final call = s.debugAdd('many', simulated: true);
      addTearDown(() => s
        ..operatorCall = was
        ..debugCapture = null
        ..debugRemove('many'));
      Map radio() => (s.stateJson()['radios'] as List).cast<Map>().firstWhere((r) => r['call'] == call);
      List tuned() => [for (final t in radio()['tuned'] as List) t['freq']];
      s.set({'radio': call, 'use': 'owner'});
      expect(s.set({'radio': call, 'remove': '144.800'}), contains('needs one'));
      expect(s.set({'radio': call, 'add': '437,55'}), '');
      expect(s.set({'radio': call, 'add': '437.550 MHz'}), contains('already'));
      expect(tuned(), ['144.800', '437.550']);
      expect((radio()['tuned'] as List).first['turns'], isTrue);
      expect((radio()['tuned'] as List).first['name'], contains('Europe'));

      s.hear('many', frame('CT2XYZ-7', ':CT9ZZZ   :hi from above{1').encode(), hz: 437550000);
      expect(door.single, startsWith('uhf 437.550MHz t:message f:CT2XYZ-7'));
      expect(door.single, contains(' link:uhf freq:437.550MHz '));
      expect(door.single, contains(' zsim:1 '), reason: 'only simulated');
      expect((radio()['traffic'] as List).first['freq'], '437.550');
      // The publisher asks the bearer of the first frequency; the answer goes
      // where the person is.
      String says(String m) => 't:message f:CT7ME ts:2026-12-30_12:00:00 scope:regional m:$m';
      expect(s.send('vhf', says('@CT2XYZ-7 hello')), isTrue);
      expect(air.on.last, 437550000);
      expect(s.send('vhf', says('hello all')), isTrue);
      expect(air.on.last, 144800000);
      // A second radio here that did not hear them stays out of the answer.
      final second = s.debugAdd('second', simulated: true);
      s.set({'radio': second, 'use': 'owner'});
      final said = air.sent.length;
      expect(s.send('vhf', says('@CT2XYZ-7 once more')), isTrue);
      expect(air.sent.length, said + 1);
      expect(s.send('vhf', says('hello all of you')), isTrue);
      expect(air.sent.length, said + 3);
      s.debugRemove('second');

      // What is listened for is said of each frequency.
      s.set({'radio': call, 'freq': '437.550', 'protocol': 'aprs', 'listen': false});
      expect([for (final t in radio()['tuned'] as List) (t['protocols'] as List).firstWhere((p) => p['id'] == 'aprs')['on']], [true, false]);
      s.hear('many', frame('CT2XYZ-7', ':CT9ZZZ   :again{2').encode(), hz: 437550000);
      expect(door, hasLength(1));
      s.hear('many', frame('CT2XYZ-7', ':CT9ZZZ   :down here{3').encode(), hz: 144800000);
      expect(door, hasLength(2));

      expect(s.set({'radio': call, 'first': '437.550'}), '');
      expect(tuned(), ['144.800', '437.550'], reason: 'the order of listening is another question');
      expect(s.canSend('uhf'), isTrue);
      expect(s.set({'radio': call, 'remove': '437.550'}), '');
      expect(tuned(), ['144.800']);
      for (final f in ['145.825', '144.390', '432.5']) {
        expect(s.set({'radio': call, 'add': f}), '');
      }
      expect(s.set({'radio': call, 'add': '145.175'}), contains('at most'));
      expect(s.set({'radio': call, 'first': '50'}), contains('does not listen there'));
    });
  });

  test('what was simulated is marked, and stays here', () {
    final fields = XprsOrigin.fields(network: 'aprs', link: 'vhf', hz: 144800000, simulated: true);
    final wire = XprsPacket.of(
        {'t': 'message', 'f': 'CT1ABC', 'ts': '2026-12-30_12:00:00', ...fields, 'm': 'hi', 'via': 'X3N5K5'}).encode();
    XprsPacket parse(String w) => XprsPacket.parse(w)!;
    expect(xprsStaysHere(parse(wire)), isTrue);
    expect(WappDelivery.carriedFields(parse(wire))['carriedSim'], isTrue);
    expect(xprsStaysHere(parse(wire.replaceAll(' zsim:1', ''))), isFalse);
    expect(xprsStaysHere(parse('t:message f:CT1ABC ts:2026-12-30_12:00:00 zsim:1 m:hi sig:${'a' * 60}')), isFalse,
        reason: 'said in earnest by its author');
  });

  group('APRS', () {
    AprsPacket read(String info, {String to = 'APRS'}) => AprsPacket.read(frame('CT1ABC-9', info, to: to));

    test('positions, as the APRS book gives them', () {
      final a = read('!4903.50N/07201.75W-Test 001234');
      expect(a.lat, closeTo(49.0583, 0.0001));
      expect(a.lon, closeTo(-72.0292, 0.0001));
      expect(a.text, 'Test 001234');
      final b = read('=/5L!!<*e7>7P[');
      expect(b.lat, closeTo(49.5, 0.001));
      expect(b.lon, closeTo(-72.75, 0.001));
      expect(b.course, 88);
      expect(b.speedKt, closeTo(36.2, 0.1));
      final c = read('`(_fn"Oj/', to: 'S32UVT');
      expect(c.lat, closeTo(33.4273, 0.0001));
      expect(c.lon, closeTo(-112.129, 0.001));
      expect(c.speedKt, 20);
      expect(c.course, 251);
      expect(aprsRiding(c.symbol), 'car');
    });

    test('hidden digits stay hidden', () {
      final a = read('!49  .  N/072  .  W-');
      expect(a.decimals, 0);
      expect(a.lat, closeTo(49.5, 0.001));
    });

    test('weather', () {
      final a = read('_10090556'); // without a position: left alone
      expect(a.kind, AprsKind.other);
      final b = read('!4903.50N/07201.75W_220/004g005t077r000p000P000h50b09900wRSW');
      expect(b.weather, {
        'wdir': '220deg', 'wind': '4mph', 'gust': '5mph', 'temp': '77F',
        'rain1': '0.0mm', 'rain24': '0.0mm', 'hum': '50%', 'press': '990.0hPa',
      });
    });

    test('messages, answers and telemetry are told apart', () {
      expect(read(':X1QZ3N   :hello there{34').text, 'hello there');
      expect(read(':X1QZ3N   :hello there{34').number, '34');
      expect(read(':X1QZ3N   :ack34').kind, AprsKind.ack);
      expect(read(':CT1ABC-9 :PARM.Volt,Temp').kind, AprsKind.other);
      expect(read(':BLN1     :Net tonight at 21:00').kind, AprsKind.bulletin);
      expect(read('}CT2XYZ>APRS,TCPIP,CT1ABC*::X1QZ3N   :from the internet').thirdParty, isTrue);
    });
  });

  group('into XPRS', () {
    AprsGateway gate() => AprsGateway(station: () => 'X3N5K5', isOurs: (c) => c == 'CT7ME', origin: onAprs);

    test('a message is words for the regional room, marked, unsigned', () {
      final h = gate().take(frame('CT1ABC-9', ':CT2XYZ   :on my way{3'), minute + 31000);
      expect(h.took, RadioTook.said);
      final p = h.packets.single;
      expect(p.type, 'message');
      expect(p['f'], 'CT1ABC-9');
      expect(p['d'], isNull);
      expect(p['m'], '@CT2XYZ on my way');
      expect(p['scope'], 'regional');
      expect(p['link'], 'vhf');
      expect(p['freq'], '144.800MHz');
      expect(p['znet'], 'aprs');
      expect(p['tag'], isNull, reason: 'a label is a topic somebody chose');
      expect(p['via'], 'X3N5K5');
      expect(p['sig'], isNull);
      expect(p['ts'], endsWith(':00'));
      expect(p.fits, isTrue);
      expect(XprsPacket.parse(p.encode())!.encode(), p.encode());
    });

    test('two stations write one packet but for their name', () {
      final f = frame('CT1ABC-9', ':CT2XYZ   :on my way{3');
      final a = gate().take(f, minute + 1000).packets.single;
      final b = AprsGateway(station: () => 'X3PTZM', isOurs: (_) => false, origin: onAprs)
          .take(f, minute + 58000).packets.single;
      expect(a.without({'via'}).encode(), b.without({'via'}).encode());
    });

    test('for somebody here: named in the room, and the sender is told', () {
      final h = gate().take(frame('CT1ABC', ':CT7ME    :hi{12'), minute);
      expect(h.packets.single['d'], isNull);
      expect(h.packets.single['m'], '@CT7ME hi');
      expect(Ax25Frame.parse(h.answer!.bytes)!.text, ':CT1ABC   :ack12');
      expect(gate().take(frame('CT1ABC', ':CT2XYZ   :hi{12'), minute).answer, isNull);
    });

    test('an answer goes back in APRS, to who was answered', () {
      final g = gate();
      final p = g.take(frame('CT1ABC-9', ':CT7ME    :where are you?{3'), minute).packets.single;
      XprsPacket say(String m, {String? r}) => XprsPacket.of(
          {'t': 'message', 'f': 'CT7ME', 'ts': '2026-12-30_12:00:00', 'scope': 'regional', 'r': r, 'm': m});
      final a = Ax25Frame.parse(g.answer(say('at the {harbour}', r: xprsIdentifier(p))).single.bytes)!;
      expect(a.from, 'CT7ME');
      expect(a.text, ':CT1ABC-9 :at the -harbour}{1');
      expect(Ax25Frame.parse(g.answer(say('@CT1ABC-9 on my way')).single.bytes)!.text, ':CT1ABC-9 :on my way{2');
      const words = 'we are late because the bridge was closed for an hour and now there is a queue all the way to the harbour';
      final long = [for (final f in g.answer(say(words, r: xprsIdentifier(p)))) Ax25Frame.parse(f.bytes)!.text];
      expect(long, hasLength(2));
      expect(long.every((t) => t.length <= 11 + 67 + 4), isTrue);
      expect(long.map((t) => t.substring(11, t.lastIndexOf('{'))).join(' '), words);
      expect(g.answer(say('hello everybody')), isEmpty, reason: 'not APRS\'s to say');
      expect(g.answer(say('@CT9ZZZ hello')), isEmpty, reason: 'nobody heard here');
    });

    test('an answer to what was heard before a restart still finds its way', () {
      final g = AprsGateway(station: () => 'X3N5K5', isOurs: (_) => false, origin: onAprs,
          senderOf: (id) => id == 'abc123' ? 'CT1ABC-9' : null);
      final a = g.addressed('eight is fine', replyTo: 'abc123')!;
      expect((a.to, a.text), ('CT1ABC-9', 'eight is fine'));
      expect(g.heard('CT1ABC-9'), isTrue);
      expect(g.addressed('eight is fine', replyTo: 'ffffff'), isNull);
    });

    test('announcements stay out until somebody wants them', () {
      final g = gate();
      final f = frame('CT5NET', ':BLN1     :Net tonight at 21:00');
      final h = g.take(f, minute);
      expect((h.took, h.words, h.packets.length), (RadioTook.off, 'Net tonight at 21:00', 0));
      g.bulletins = true;
      expect(g.take(f, minute).packets.single['m'], 'Net tonight at 21:00');
      expect(kRadioLanguages.firstWhere((d) => d.id == 'aprs').switches.keys, contains('bulletins'));
    });

    test('text without a type reads as it was written', () {
      String words(String t) => gate().take(frame('CT1ABC', t), minute).words;
      expect(words('Good evening from the coast'), 'Good evening from the coast');
      expect(words('T#005,199,000,255,073,123,01101001'), 'technical data');
      expect(words(':CT1ABC   :PARM.Battery,Temp'), 'technical data');
    });

    test('said again, it is taken once', () {
      final g = gate();
      expect(g.take(frame('CT1ABC', ':CT2XYZ   :hi{1'), minute).packets, hasLength(1));
      expect(g.take(frame('CT1ABC', ':CT2XYZ   :hi{1'), minute + 60000).took, RadioTook.repeated);
      expect(g.take(frame('CT1ABC', ':CT2XYZ   :hi{9'), minute + 31 * 60000).packets, hasLength(1));
    });

    test('a position is an observation, at the pace of 9.11.5', () {
      final g = gate();
      final h = g.take(frame('CT1ABC-9', '!3843.34N/00908.36W>090/036/A=000328Going home'), minute);
      final p = h.packets.single;
      expect(p.type, 'observation');
      expect(p['pos'], '38.7223,-9.1393');
      expect(p['spd'], '36kt');
      expect(p['dir'], '90deg');
      expect(p['alt'], '100m');
      expect(p['type'], 'car');
      expect(p['m'], 'Going home');
      // Standing still: not again for fifteen minutes. Moved: after two.
      expect(g.take(frame('CT1ABC-9', '!3843.34N/00908.36W>'), minute + 5 * 60000).took, RadioTook.tooSoon);
      expect(g.take(frame('CT1ABC-9', '!3843.94N/00908.36W>'), minute + 5 * 60000).packets, hasLength(1));
      expect(g.take(frame('CT1ABC-9', '!3844.94N/00908.36W>'), minute + 6 * 60000).took, RadioTook.tooSoon);
    });

    test('a long comment gives way to the numbers', () {
      final p = gate()
          .take(frame('CT1ABC-9', '!3843.34N/00908.36W_220/004g005t077r000p000P000h50b09900${'x' * 180}'), minute)
          .packets.single;
      expect(p.fits, isTrue);
      expect(p['temp'], '77F');
    });

    test('not what the internet brought, nor a thing of somebody', () {
      expect(gate().take(frame('CT1ABC', '}CT2XYZ>APRS,TCPIP,CT1ABC*::CT3AAA   :hello'), minute).packets, isEmpty);
      expect(gate().take(frame('CT1ABC', ';LEADER   *092345z4903.50N/07201.75W>'), minute).packets, isEmpty);
    });

    test('XPRS in the same frame goes on as it was', () {
      const wire = 't:message f:CT1ABC ts:2026-12-30_10:00:00 m:hello from XPRS';
      final f = frame('CT1ABC', wire, to: 'APZXPR').encode();
      final h = XprsOnAir().read(f, minute)!;
      expect(h.took, RadioTook.taken);
      expect(XprsOnAir().read(frame('CT1ABC', '>in APRS').encode(), minute), isNull);
      expect(h.packets.single.encode(), wire);
    });
  });

  group('where it came from, read in one place', () {
    XprsPacket parse(String w) => XprsPacket.parse(w)!;
    test('off the fields of a gateway', () {
      final o = XprsOrigin.of(parse(
          't:message f:CT1ABC-9 ts:2026-12-30_12:00:00 scope:regional link:vhf freq:144.800MHz znet:aprs m:hi via:X3N5K5'));
      expect((o.network, o.name, o.link, o.freq), ('aprs', 'APRS', 'vhf', '144.800MHz'));
    });
    test('a network this build does not know is readable all the same', () {
      final o = XprsOrigin.of(parse('t:message f:1234567 ts:2026-12-30_12:00:00 link:uhf freq:439.9875MHz znet:pocsag m:hi via:X3N5K5'));
      expect((o.name, o.freq), ('POCSAG', '439.9875MHz'));
    });
    test('the callsign says it where it can', () {
      expect(XprsOrigin.of(parse('t:message f:MTA1B2C3D4 ts:2026-12-30_12:00:00 m:hi via:X3DCK0')).name, 'Meshtastic');
    });
    test('a person of ours, a signed packet and nonsense say nothing', () {
      expect(XprsOrigin.of(parse('t:message f:CT1ABC ts:2026-12-30_12:00:00 znet:aprs m:hi')).isForeign, isFalse);
      expect(XprsOrigin.of(parse('t:message f:CT1ABC ts:2026-12-30_12:00:00 znet:aprs m:hi sig:${'a' * 60} via:X3N5K5')).isForeign, isFalse);
      final o = XprsOrigin.of(parse('t:message f:CT1ABC ts:2026-12-30_12:00:00 link:pigeon freq:loud znet:aprs m:hi via:X3N5K5'));
      expect((o.network, o.link, o.freq), ('aprs', '', ''));
    });
    test('one way to write a frequency', () {
      expect(xprsFreq(144800000), '144.800MHz');
      expect(xprsFreq(439987500), '439.9875MHz');
      expect(xprsFreq(446031250), '446.03125MHz');
    });
    test('a wapp is handed the verdict, never the fields', () {
      final row = WappDelivery.packetRow(
          parse('t:message f:CT1ABC-9 ts:2026-12-30_12:00:00 link:vhf freq:144.800MHz znet:aprs m:hi via:X3N5K5'),
          sig: '', bearer: 'lan', forUs: false);
      expect((row['carried'], row['carriedName'], row['carriedLink'], row['carriedFreq']), ('aprs', 'APRS', 'vhf', '144.800MHz'));
      expect(row['carriedOpen'], isTrue, reason: 'anybody can say any callsign there');
      final own = WappDelivery.packetRow(parse('t:message f:CT1ABC ts:2026-12-30_12:00:00 m:hi'),
          sig: '', bearer: 'vhf', forUs: false, freq: '144.800MHz');
      expect((own['carried'], own['freq']), ('', '144.800MHz'));
    });
  });

  test('heard by our radio is on the radio, on the map, and not within reach', () {
    DeviceIdentity.instance.adoptForTest(NostrKeyGenerator.generateKeyPair().nsec);
    final m = XprsMonitor.instance;
    final before = m.reachableCount();
    final now = DateTime.now().millisecondsSinceEpoch;
    final p = AprsGateway(
            station: () => DeviceIdentity.instance.callsign, isOurs: (_) => false, origin: onAprs)
        .take(frame('CT1ABC-9', '!3843.34N/00908.36W>'), now)
        .packets.single;
    expect(m.offer(p, bearer: 'vhf', selfCallsign: 'X1QZ3N'), isFalse, reason: 'nobody is told we hear it');
    final st = m.stations.values.firstWhere((s) => s.callsign == 'CT1ABC-9');
    expect(st.bearersFirstHand(now, 600000), ['vhf']);
    expect(m.reachableCount(), before);
    expect(m.placeOf('CT1ABC'), '38.7223,-9.1393');
    expect(m.placeOf('CT1AB'), '');
    DeviceIdentity.instance.resetForTest();
  });

  test('for where to listen, each new message counts, and what a repeater says again does not', () {
    final s = RadioService.instance..deliver = ((_, _, _) {});
    s.debugAdd('count');
    addTearDown(() => s.debugRemove('count'));
    void hear(String from, String text, [List<String> path = const []]) =>
        s.hear('count', Ax25Frame(from, 'APRS', path, Uint8List.fromList(utf8.encode(text))).encode());
    for (var k = 0; k < 10; k++) {
      hear('CT2XYZ-9', '>on the way, number $k');
    }
    expect(s.debugHeard('count', 144800000), 10, reason: 'one station that reports often uses the frequency');
    hear('CT2XYZ-9', '>on the way, number 9', ['CT1DIG*']);
    hear('CT2XYZ-9', '>on the way, number 9');
    expect(s.debugHeard('count', 144800000), 10);
    hear('CT1ABC', '>on the way, number 9');
    expect(s.debugHeard('count', 144800000), 11, reason: 'the same words of somebody else');
  });

  test('the service hands both to the one door and passes on the translated one', () async {
    final s = RadioService.instance;
    final door = <String>[], out = <String>[];
    s
      ..deliver = ((w, bearer, freq) => door.add('$bearer $freq ${utf8.decode(w)}'))
      ..pass = ((w) async => out.add(w));
    final call = s.debugAdd('bench');
    expect(call, matches(RegExp(r'^X4[A-Z0-9]{4}$')));
    expect(s.scalarFor(call), isNotNull);
    s.hear('bench', frame('CT1ABC', ':CT2XYZ   :hi{1').encode());
    s.hear('bench', frame('CT1ABC', 't:message f:CT1ABC ts:2026-12-30_10:00:00 m:hello').encode());
    expect(door, hasLength(2));
    expect(door.every((d) => d.startsWith('vhf 144.800MHz t:message')), isTrue);
    expect(out, hasLength(1));
    final r = (s.stateJson()['radios'] as List).single as Map;
    final lines = r['traffic'] as List;
    expect(lines.first['kind'], 'XPRS');
    expect(lines.last['raw'], 'CT1ABC>APRS,WIDE1-1::CT2XYZ   :hi{1');
    expect(lines.every((l) => l['dir'] == 'in'), isTrue);

    // One language off: still seen in the traffic, taken in no more.
    expect(s.set({'radio': call, 'freq': '144.8', 'protocol': 'aprs', 'listen': false}), '');
    s.hear('bench', frame('CT1ABC', ':CT2XYZ   :again{2').encode());
    expect(door, hasLength(2));
    final now = (s.stateJson()['radios'] as List).single as Map;
    expect((now['traffic'] as List).first['took'], 'off');
    expect(((now['tuned'] as List).single['protocols'] as List).map((p) => '${p['id']} ${p['on']}'), ['xprs true', 'aprs false', 'pagers false', 'weather false']);

    // Words nobody here knows are a line too.
    s.hear('bench', Uint8List.fromList([1, 2, 255]));
    expect((((s.stateJson()['radios'] as List).single as Map)['traffic'] as List).first['raw'], '01 02 ff');
    expect(s.set({'radio': call, 'add': '12 volts'}), isNotEmpty);
    expect(s.set({'radio': call, 'add': 'nan'}), contains('is a number'));
    expect(s.set({'radio': call, 'add': '9'}), contains('between 24 and 2000'));
    expect(s.stateJson()['places'], isNotEmpty);
    expect(jsonEncode(s.stateJson()), isNot(contains('nsec')));
  });

  test('two simulated radios: heard, answered in the same language, and XPRS beside it', () async {
    final dir = Directory.systemTemp.createTempSync('air');
    addTearDown(() => dir.deleteSync(recursive: true));
    final device = RadioDevice(id: 's', path: dir.path, name: 's', permitted: true, simulated: true);
    final got = <String>[];
    final first = Completer<void>(), second = Completer<void>();
    final a = RadioCapture.start(device, const [RadioTuning(144800000, ['ax25'])], 60, onEvent: (_, e) {});
    final b = RadioCapture.start(device, const [RadioTuning(144805000, ['ax25'])], 60, onEvent: (_, e) {
      if (e.kind != RadioEventKind.frame) return;
      got.add('${Ax25Frame.parse(e.bytes!)}');
      if (got.length == 1) first.complete();
      if (got.length == 2) second.complete();
    });
    final far = <String>[];
    final c = RadioCapture.start(device, const [RadioTuning(145825000, ['ax25'])], 60, onEvent: (_, e) {
      if (e.kind == RadioEventKind.frame) far.add('heard');
    });
    await Future<void>.delayed(const Duration(seconds: 2));
    a.send(frame('CT1ABC', ':CT2XYZ   :hello{1').encode(), 'ax25', 144800000);
    await first.future.timeout(const Duration(seconds: 20));
    a.send(XprsOnAir().write(XprsPacket.of(
        {'t': 'message', 'f': 'CT1ABC', 'ts': '2026-12-30_12:00:00', 'scope': 'regional', 'm': 'hello in XPRS'})).single.bytes, 'ax25', 144800000);
    await second.future.timeout(const Duration(seconds: 20));
    expect(got.first, 'CT1ABC>APRS,WIDE1-1::CT2XYZ   :hello{1');
    expect(got.last, 'CT1ABC>APZXPR:t:message f:CT1ABC ts:2026-12-30_12:00:00 scope:regional m:hello in XPRS');
    expect(far, isEmpty, reason: 'another frequency');
    for (final r in [a, b, c]) {
      r.stop();
    }
  });

  group('somebody else through this station', () {
    AprsGateway gate() => AprsGateway(
        station: () => 'X3N5K5', isOurs: (c) => c == 'CT7ME' || c == 'CT1ABC', operator: () => 'CT7ME', origin: onAprs);

    test('the author within, the operator who transmits outside', () {
      final g = gate()..take(frame('CT2XYZ-9', ':CT7ME    :anybody there?{1'), minute);
      final a = g.addressed('@CT2XYZ-9 I am')!;
      final f = Ax25Frame.parse(g.say('CT1ABC', a.to, a.text).single.bytes)!;
      expect('$f', 'CT7ME>APZXPR,WIDE1-1:}CT1ABC>APZXPR,TCPIP,CT7ME*::CT2XYZ-9 :I am{1');
      final own = Ax25Frame.parse(g.say('CT7ME-5', a.to, a.text).single.bytes)!;
      expect(own.from, 'CT7ME-5', reason: 'the operator needs nobody to answer for them');
      // The other end: for somebody there it is read, with who wrote it.
      final far = AprsGateway(station: () => 'X3PTZM', isOurs: (c) => c == 'CT2XYZ-9', origin: onAprs);
      final h = far.take(f, minute);
      expect((h.took, h.from, h.text), (RadioTook.said, 'CT1ABC', 'I am'));
      // And for nobody there it stays the business of others.
      expect(AprsGateway(station: () => 'X3PTZM', isOurs: (_) => false, origin: onAprs).take(f, minute).took,
          RadioTook.notForUs);
    });

    test('what was answered to them is acknowledged in their name', () {
      final h = gate().take(frame('CT2XYZ-9', ':CT1ABC   :good{7'), minute);
      expect(h.to, 'CT1ABC');
      expect(Ax25Frame.parse(h.answer!.bytes)!.text, '}CT1ABC>APZXPR,TCPIP,CT7ME*::CT2XYZ-9 :ack7');
    });

    test('from XPRS to APRS and back, as far as the owner of the radio allows', () async {
      final npub = NostrKeyGenerator.generateKeyPair().npub;
      final x1 = 'X1${NostrKeyGenerator.deriveStationCallsign(npub).trim().toUpperCase().substring(2)}';
      final people = XprsPeople.debugFresh()
        ..note(npub, XprsIdType.callsign, x1, evidence: XprsIdEvidence.derived)
        ..claimCallsign(npub, x1);
      XprsRouter.instance = XprsRouter(
          index: XprsIndex(people: people, askClaims: (_, _) async => false, askKeys: (_) async => false))
        ..join(XprsAsNetwork(station: () => 'X3N5K5', deliver: (_, _) {}));
      final s = RadioService.instance;
      final wasOperator = s.operatorCall, air = _Air();
      s
        ..deliver = ((_, _, _) {})
        ..debugCapture = air
        ..operatorCall = (() => 'CT7ME')
        ..joinRouter();
      final call = s.debugAdd('air2', simulated: true);
      addTearDown(() {
        s
          ..operatorCall = wasOperator
          ..debugCapture = null
          ..debugRemove('air2');
        XprsRouter.instance = XprsRouter();
      });
      Map radio() => (s.stateJson()['radios'] as List).cast<Map>().firstWhere((r) => r['call'] == call);
      var n = 0;
      Future<int> says({bool signed = true}) async {
        final before = air.sent.length;
        XprsRouter.instance
          ..verified = ((_) async => signed)
          ..overheard(XprsPacket.of({
            't': 'message', 'f': x1, 'ts': xprsNowTs(), 'scope': 'regional',
            'm': '@CT2XYZ-9 hello ${n++}', 'sig': 'a' * 60,
          }));
        await Future<void>.delayed(const Duration(milliseconds: 20));
        return air.sent.length - before;
      }

      s.hear('air2', frame('CT2XYZ-9', ':CT9ZZZ   :hi{1').encode());
      expect(radio()['use'], 'nobody', reason: 'a new radio receives only, until its owner decides');
      expect(s.canSend('vhf'), isFalse);
      s.set({'radio': call, 'use': 'owner'});
      expect(await says(), 0, reason: 'only the owner');
      expect(s.set({'radio': call, 'use': 'licensed'}), '');
      expect(await says(), 0, reason: 'no licensed callsign');
      people
        ..stated(npub, XprsIdType.licence, 'CT1ABC', tsMs: 1)
        ..claimCallsign(npub, 'CT1ABC');
      expect(await says(signed: false), 0, reason: 'anybody can write a name');
      expect(await says(), 1);
      expect('${air.sent.last}', startsWith('CT7ME>APZXPR,WIDE1-1:}CT1ABC>APZXPR,TCPIP,CT7ME*::CT2XYZ-9 :hello 3{'));
      expect((radio()['traffic'] as List).first['from'], 'CT1ABC');
      s.set({'radio': call, 'use': 'chosen'});
      expect(s.set({'radio': call, 'allow': 'ct3aaa-7'}), '');
      expect(await says(), 0);
      for (final no in ['no callsign', '', 'X3N5K5', 'X4HACK', 'LISBOA', 'MT0C39F654']) {
        expect(s.set({'radio': call, 'allow': no}), contains('callsign of a person'), reason: no);
      }
      expect(s.set({'radio': call, 'allow': x1}), '');
      expect(radio()['allowed'], ['CT3AAA', x1]);
      expect(await says(), 1);
      s.set({'radio': call, 'disallow': 'CT3AAA'});
      expect(radio()['allowed'], [x1]);
      // The answer is acknowledged for them, and theirs for a day.
      s.hear('air2', frame('CT2XYZ-9', ':CT1ABC   :good{4').encode());
      expect('${air.sent.last}', endsWith(':CT2XYZ-9 :ack4'));
      // The person here, speaking as their X1 with a licence on the profile.
      expect(await (() async {
        final before = air.sent.length;
        XprsRouter.instance.overheard(XprsPacket.of({'t': 'message', 'f': 'CT7ME', 'ts': xprsNowTs(), 'scope': 'regional', 'm': '@CT2XYZ-9 mine'}), own: true);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        return air.sent.length - before;
      })(), 0, reason: 'under the issued callsign the publisher has sent it already');
      s.set({'radio': call, 'use': 'nobody'});
      expect(radio()['silent'], 'set to receive only');
      expect(await says(), 0);
      expect(s.canSend('vhf'), isFalse);
    });
  });

  test('who may send, and what', () {
    final s = RadioService.instance;
    s.operatorCall = () => 'X1QZ3N';
    final call = s.debugAdd('air', simulated: true);
    final real = s.debugAdd('real');
    Map radio(String c) => (s.stateJson()['radios'] as List).cast<Map>().firstWhere((r) => r['call'] == c);
    expect(radio(real)['silent'], 'set to receive only');
    s
      ..set({'radio': real, 'use': 'licensed'})
      ..set({'radio': call, 'use': 'licensed'});
    expect(radio(real)['silent'], contains('simulation only'), reason: 'nothing here transmits on a real one');
    expect(s.canSend('vhf'), isFalse);
    expect(radio(call)['silent'], contains('licensed callsign'));
    expect(s.canSend('vhf'), isFalse);
    // What may not go: nothing but words in the Regional room.
    for (final w in [
      't:message f:CT7ME ts:2026-12-30_12:00:00 m:to the world',
      't:message f:CT7ME d:CT1ABC ts:2026-12-30_12:00:00 scope:regional m:for one',
      't:observation f:CT7ME ts:2026-12-30_12:00:00 scope:regional pos:38.7,-9.1',
    ]) {
      expect(s.send('vhf', w), isFalse, reason: w);
    }
  });
}
