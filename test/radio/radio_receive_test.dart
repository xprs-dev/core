// A frame as radio samples, with noise and a sender off its frequency, all
// the way to the XPRS packet a person reads. Nothing is transmitted: the
// samples are made here.
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart' show NostrKeyGenerator;
import 'package:test/test.dart';
import 'package:xprs_core/src/profile/device_identity.dart';
import 'package:xprs_core/src/services/radio/aprs.dart';
import 'package:xprs_core/src/services/radio/aprs_gateway.dart';
import 'package:xprs_core/src/services/radio/ax25.dart';
import 'package:xprs_core/src/services/radio/fm_receiver.dart';
import 'package:xprs_core/src/services/radio/packet_modem.dart';
import 'package:xprs_core/src/services/radio/radio_languages.dart';
import 'package:xprs_core/src/services/radio/radio_service.dart';
import 'package:xprs_core/src/services/xprs/xprs_monitor.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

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
    AprsGateway gate() => AprsGateway(station: () => 'X3N5K5', isOurs: (c) => c == 'CT7ME');

    test('a message is words for the regional room, marked, unsigned', () {
      final h = gate().take(frame('CT1ABC-9', ':CT2XYZ   :on my way{3'), minute + 31000);
      expect(h.took, RadioTook.said);
      final p = h.packets.single;
      expect(p.type, 'message');
      expect(p['f'], 'CT1ABC-9');
      expect(p['d'], isNull);
      expect(p['m'], '@CT2XYZ on my way');
      expect(p['scope'], 'regional');
      expect(p['tag'], 'aprs');
      expect(p['via'], 'X3N5K5');
      expect(p['sig'], isNull);
      expect(p['ts'], endsWith(':00'));
      expect(p.fits, isTrue);
      expect(XprsPacket.parse(p.encode())!.encode(), p.encode());
    });

    test('two stations write one packet but for their name', () {
      final f = frame('CT1ABC-9', ':CT2XYZ   :on my way{3');
      final a = gate().take(f, minute + 1000).packets.single;
      final b = AprsGateway(station: () => 'X3PTZM', isOurs: (_) => false)
          .take(f, minute + 58000).packets.single;
      expect(a.without({'via'}).encode(), b.without({'via'}).encode());
    });

    test('for somebody here it is addressed', () {
      final p = gate().take(frame('CT1ABC', ':CT7ME    :hi'), minute).packets.single;
      expect(p['d'], 'CT7ME');
      expect(p['m'], 'hi');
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

  test('heard by our radio is on the radio, on the map, and not within reach', () {
    DeviceIdentity.instance.adoptForTest(NostrKeyGenerator.generateKeyPair().nsec);
    final m = XprsMonitor.instance;
    final before = m.reachableCount();
    final now = DateTime.now().millisecondsSinceEpoch;
    final p = AprsGateway(station: () => DeviceIdentity.instance.callsign, isOurs: (_) => false)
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

  test('the service hands both to the one door and passes on the translated one', () async {
    final s = RadioService.instance;
    final door = <String>[], out = <String>[];
    s
      ..deliver = ((w, bearer) => door.add('$bearer ${utf8.decode(w)}'))
      ..pass = ((w) async => out.add(w));
    final call = s.debugAdd('bench');
    expect(call, matches(RegExp(r'^X4[A-Z0-9]{4}$')));
    expect(s.scalarFor(call), isNotNull);
    s.hear('bench', frame('CT1ABC', ':CT2XYZ   :hi{1').encode());
    s.hear('bench', frame('CT1ABC', 't:message f:CT1ABC ts:2026-12-30_10:00:00 m:hello').encode());
    expect(door, hasLength(2));
    expect(door.every((d) => d.startsWith('vhf t:message')), isTrue);
    expect(out, hasLength(1));
    final r = (s.stateJson()['radios'] as List).single as Map;
    final lines = r['traffic'] as List;
    expect(lines.first['kind'], 'XPRS');
    expect(lines.last['raw'], 'CT1ABC>APRS,WIDE1-1::CT2XYZ   :hi{1');
    expect(lines.every((l) => l['dir'] == 'in'), isTrue);

    // One language off: still seen in the traffic, taken in no more.
    expect(s.set({'radio': call, 'protocol': 'aprs', 'listen': false}), '');
    s.hear('bench', frame('CT1ABC', ':CT2XYZ   :again{2').encode());
    expect(door, hasLength(2));
    final now = (s.stateJson()['radios'] as List).single as Map;
    expect((now['traffic'] as List).first['took'], 'off');
    expect((now['protocols'] as List).map((p) => '${p['id']} ${p['on']}'), ['xprs true', 'aprs false']);

    // Words nobody here knows are a line too.
    s.hear('bench', Uint8List.fromList([1, 2, 255]));
    expect((((s.stateJson()['radios'] as List).single as Map)['traffic'] as List).first['raw'], '01 02 ff');
    expect(s.set({'radio': call, 'freq': '12 volts'}), isNotEmpty);
    expect(s.stateJson()['places'], isNotEmpty);
    expect(jsonEncode(s.stateJson()), isNot(contains('nsec')));
  });
}
