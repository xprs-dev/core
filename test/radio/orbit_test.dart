// Where a satellite is, against what others published, and a radio that follows
// one across the sky.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/radio/ax25.dart';
import 'package:xprs_core/src/services/radio/orbit.dart';
import 'package:xprs_core/src/services/radio/radio_capture.dart';
import 'package:xprs_core/src/services/radio/radio_service.dart';
import 'package:xprs_core/src/services/radio/radio_types.dart';
import 'package:xprs_core/src/services/radio/satellites.dart';
import 'package:xprs_core/src/services/radio/simulated_air_io.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

List<String> _lines(String f) =>
    [for (final l in File('test/radio/$f').readAsLinesSync()) if (l.isNotEmpty && !l.startsWith('#')) l];

/// The space station as it moves, measured at [ms].
Tle _station(int ms) {
  final t = DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true), y = DateTime.utc(t.year);
  final day = (1 + (ms - y.millisecondsSinceEpoch) / 86400000).toStringAsFixed(8).padLeft(12, '0');
  String sum(String l) => '$l${l.split('').fold<int>(0, (n, c) => n + (c == '-' ? 1 : int.tryParse(c) ?? 0)) % 10}';
  return Tle.parse(sum('1 25544U 98067A   ${'${t.year % 100}'.padLeft(2, '0')}$day  .00009442  00000+0  17273-3 0  999'),
      sum('2 25544  51.6327  46.6228 0006381 185.8291 174.2624 15.5007150260224'))!;
}

/// The place that has it highest at [ms].
Place _below(Orbit o, int ms) {
  var best = Place(0, 0), up = -90.0;
  for (var step = 10.0, la = 0.0, lo = 0.0; step > 0.01; step /= 5) {
    final a = la, b = lo;
    for (var i = -18; i <= 18; i++) {
      for (var k = -18; k <= 18; k++) {
        final x = (a + i * step).clamp(-89.0, 89.0), y = (b + k * step + 540) % 360 - 180, p = Place(x, y);
        final h = o.look(p, ms).up;
        if (h > up) (best, up, la, lo) = (p, h, x, y);
      }
    }
  }
  return best;
}

void main() {
  test('SGP4 gives the published places and speeds, to a metre', () {
    Orbit? o;
    var cases = 0, rows = 0;
    final l = _lines('sgp4_published.txt');
    for (var k = 0; k < l.length; k++) {
      if (l[k].startsWith('1 ') && l[k].length == 69) {
        // Some of the published lines carry a wrong check digit on purpose.
        o = Orbit(Tle.parse(l[k], l[++k])!);
        expect(o.near, isTrue);
        cases++;
        continue;
      }
      final v = [for (final x in l[k].split(' ')) double.parse(x)];
      final (p, s) = o!.at(v[0]);
      final at = 'satellite ${o.tle.norad}, minute ${v[0]}';
      expect([p.x, p.y, p.z], [for (final x in v.sublist(1, 4)) closeTo(x, 0.001)], reason: at);
      expect([s.x, s.y, s.z], [for (final x in v.sublist(4, 7)) closeTo(x, 0.000002)], reason: at);
      rows++;
    }
    expect((cases, rows), (9, 158));
  });

  test('seen from the ground it is where JPL sees it', () {
    final l = _lines('iss_horizons.txt');
    final o = Orbit(Tle.parse(l[0], l[1])!), here = Place(50.11, 8.68, 100);
    for (final r in l.skip(2)) {
      final v = r.split(' ');
      final t = v[0].split(':');
      final ms = DateTime.utc(2026, 12, 31, int.parse(t[0]), int.parse(t[1])).millisecondsSinceEpoch;
      final s = o.look(here, ms);
      expect(s.up, closeTo(double.parse(v[2]), 1), reason: r);
      final turn = (s.towards - double.parse(v[1]) + 540) % 360 - 180;
      expect(turn * math.cos(s.up * math.pi / 180), closeTo(0, 1), reason: r);
      expect(s.away, closeTo(double.parse(v[3]), 0.1), reason: r);
    }
  });

  test('its passes: when, how high, from where; and how far its frequency moves', () {
    final l = _lines('iss_horizons.txt');
    final o = Orbit(Tle.parse(l[0], l[1])!), here = Place(50.11, 8.68, 100);
    final day = DateTime.utc(2026, 12, 31).millisecondsSinceEpoch;
    final p = o.passes(here, day, hours: 24);
    String hm(int ms) => DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true).toIso8601String().substring(11, 16);
    expect(p.map((x) => hm(x.start)).take(3), ['23:57', '01:34', '03:11'], reason: 'one is going on at midnight');
    expect(p[2].top, greaterThan(75));
    for (final x in p) {
      expect(x.top, greaterThanOrEqualTo(10));
      expect(x.end - x.start, inInclusiveRange(3 * 60000, 12 * 60000));
      expect(o.look(here, x.start).up, closeTo(0, 0.1));
      expect(o.look(here, x.end).up, closeTo(0, 0.1));
      // It comes nearer, then leaves: heard too high, then too low.
      expect(o.look(here, x.start).shift(437825000), inInclusiveRange(7000, 10500));
      expect(o.look(here, x.end).shift(437825000), inInclusiveRange(-10500, -7000));
      expect(o.look(here, x.start).shift(145825000).abs(), lessThan(3600));
    }
    expect([windOf(0), windOf(44), windOf(359), windOf(200)], ['north', 'north-east', 'north', 'south']);
  });

  test('a damaged line, or a place that is none, is refused', () {
    final l = _lines('iss_horizons.txt');
    expect(Tle.parse(l[0].replaceFirst('17273', '17274'), l[1]), isNull);
    expect(Tle.parse(l[0], 'x'), isNull);
    expect(Place.parse('50.11, 8.68')?.lat, 50.11);
    for (final bad in ['', '50.11', '95,8', '50,200', 'nan,8']) {
      expect(Place.parse(bad), isNull, reason: bad);
    }
  });

  test('orbits: from whoever answers, once a day, and not for ever', () async {
    var now = DateTime.now().millisecondsSinceEpoch;
    final asked = <String>[];
    var down = true;
    final t = _station(now - 3600000);
    final of = SatelliteOrbits(
        keeps: false,
        nowMs: () => now,
        fetch: (u) async {
          asked.add(u.host);
          if (down || u.host.startsWith('celestrak')) throw StateError('away');
          return 'AO-7\r\n1 07530U damaged\r\n2 07530\r\nISS\r\n${t.line1}\r\n${t.line2}\r\n';
        });
    expect(await of.refresh(25544), isFalse);
    expect(of.of(25544), isNull);
    down = false;
    expect(await of.refresh(25544), isFalse, reason: 'not at every look');
    expect(asked, hasLength(2));
    of.uplink();
    expect(await of.refresh(25544), isTrue);
    expect(of.of(25544)?.tle.norad, 25544);
    asked.clear();
    now += 3 * 3600000;
    await of.refresh(25544);
    expect(asked, isEmpty);
    now += 86400000;
    await of.refresh(25544);
    expect(asked, isNotEmpty);
    now += 21 * 86400000;
    expect(of.of(25544), isNull, reason: 'an old orbit says nothing about today');
  });

  group('on the simulated air', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('sky_'));
    tearDown(() => dir.deleteSync(recursive: true));
    Uint8List frame(String from, String text) =>
        Ax25Frame(from, 'APRS', const ['RS0ISS*'], Uint8List.fromList(utf8.encode(text))).encode();

    test('a sender that flies past is heard because the receiver goes with it', () async {
      const hz = 437825000;
      final air = SimulatedAir(dir.path);
      final now = DateTime.now().millisecondsSinceEpoch;
      Future<int> heard(List<(int, int)> drift) async {
        final got = <RadioEvent>[], ready = Completer<void>(), ended = Completer<void>();
        final c = RadioCapture.start(
            RadioDevice(id: 'a', path: dir.path, name: 'a', permitted: true, simulated: true),
            [RadioTuning(hz, const ['ax25'], drift: drift)], 50, onEvent: (_, e) {
          if (e.kind == RadioEventKind.level && !ready.isCompleted) ready.complete();
          if (e.kind == RadioEventKind.frame) got.add(e);
          if (e.kind == RadioEventKind.ended) ended.complete();
        });
        await ready.future;
        for (var k = 0; k < 4; k++) {
          air.send(frame('CT2XYZ-9', 'over the station $k'), 'ax25', hz + 9000);
        }
        await Future<void>.delayed(const Duration(seconds: 4));
        c.stop();
        await ended.future;
        expect(got.every((e) => e.hz == hz), isTrue, reason: 'the frequency it is set to, not where it was found');
        return got.length;
      }

      expect(await heard(const []), 0, reason: '9 kHz off');
      expect(await heard([(now - 1000, 9000)]), greaterThanOrEqualTo(3));
    });

    test('a radio leaves its frequency for a pass, hears it, and goes back', () async {
      final now = DateTime.now().millisecondsSinceEpoch;
      final was = SatelliteOrbits.instance;
      final t = _station(now), o = Orbit(t), here = _below(o, now + 20000);
      SatelliteOrbits.instance = SatelliteOrbits(keeps: false, fetch: (_) async => throw StateError('no internet'))..debugTake(t);
      final s = RadioService.instance;
      final wasDeliver = s.deliver, got = <XprsPacket>[];
      s.deliver = (wire, _, _) => got.add(XprsPacket.parse(utf8.decode(wire))!);
      final call = s.debugAdd('sky', simulated: true, air: dir.path);
      addTearDown(() async {
        s
          ..set({'radio': call, 'on': false})
          ..debugRemove('sky')
          ..deliver = wasDeliver;
        SatelliteOrbits.instance = was;
        await Future<void>.delayed(const Duration(milliseconds: 500));
      });
      Map radio() => (s.stateJson()['radios'] as List).cast<Map>().firstWhere((r) => r['call'] == call);
      Map sky() => (radio()['sky'] as List).first as Map;
      Future<void> until(bool Function() done) async {
        for (var k = 0; k < 100 && !done(); k++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        expect(done(), isTrue);
      }

      expect(sky()['follow'], isFalse);
      s.set({'radio': call, 'on': true});
      expect(s.set({'radio': call, 'place': 'here'}), contains('two numbers'));
      expect(s.set({'radio': call, 'place': '${here.lat} ${here.lon}'}), '');
      expect(radio()['placed'], 'radio');
      expect(s.set({'radio': call, 'sky': 'iss', 'at': '437.825'}), '');
      await until(() => sky()['up'] != null);
      expect(sky()['up'], greaterThan(20));
      expect((sky()['passes'] as List).length, greaterThanOrEqualTo(3));
      expect([for (final c in radio()['tuned'] as List) c['freq']], ['144.800'], reason: 'what its owner chose stays');
      await until(() => radio()['listening'] == true && (radio()['error'] as String).isEmpty);
      await Future<void>.delayed(const Duration(seconds: 2));
      final air = SimulatedAir(dir.path);
      for (var k = 0; k < 3; k++) {
        final ms = DateTime.now().millisecondsSinceEpoch;
        air.send(frame('CT2XYZ-9', ':CQ       :hello from orbit $k'), 'ax25', 437825000 + o.look(here, ms).shift(437825000));
        await Future<void>.delayed(const Duration(seconds: 1));
      }
      await until(() => got.isNotEmpty);
      expect((got.first['f'], got.first['freq'], got.first['link']), ('CT2XYZ-9', '437.825MHz', 'uhf'));
      expect(sky()['got'], greaterThan(0));
      // No longer followed: back to where it was, and it says what that brought.
      expect(s.set({'radio': call, 'sky': 'iss', 'at': ''}), '');
      await until(() => sky()['up'] == null);
      expect(sky()['brought'], greaterThan(0));
      got.clear();
      await until(() => radio()['listening'] == true);
      await Future<void>.delayed(const Duration(seconds: 2));
      air.send(frame('CT3AAA', ':CQ       :on the ground'), 'ax25', 144800000);
      await until(() => got.isNotEmpty);
      expect(got.first['freq'], '144.800MHz');
    }, timeout: const Timeout(Duration(minutes: 2)));
  });
}
