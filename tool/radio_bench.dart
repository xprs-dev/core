// How weak a sender the packet receiver still reads, and what it costs.
//
//   dart compile exe tool/radio_bench.dart -o /tmp/radio_bench && /tmp/radio_bench
//   /tmp/radio_bench send FOLDER CT1ABC-9 ':CT7ME    :hello{1' [144.800]
//     a handheld that speaks APRS, on the simulated air of FOLDER
//   /tmp/radio_bench listen 144.800,145.825 600
//     the radio plugged in here, for ten minutes: what it hears, and whether it lasts
//   /tmp/radio_bench passes 50.11,8.68
//     when the space station passes there, from its orbit as published now
//   /tmp/radio_bench pass 50.11,8.68 145.825
//     the radio plugged in here follows its next pass, or the one going on
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:xprs_core/src/services/radio/ax25.dart';
import 'package:xprs_core/src/services/radio/fm_receiver.dart';
import 'package:xprs_core/src/services/radio/orbit.dart';
import 'package:xprs_core/src/services/radio/packet_modem.dart';
import 'package:xprs_core/src/services/radio/radio_capture_io.dart';
import 'package:xprs_core/src/services/radio/radio_types.dart';
import 'package:xprs_core/src/services/radio/satellites.dart';
import 'package:xprs_core/src/services/radio/simulated_air_io.dart';

final _rnd = math.Random(7);
Ax25Frame _frame(String from, String info, [List<String> path = const ['WIDE1-1', 'WIDE2-1']]) =>
    Ax25Frame(from, 'APRS', path, Uint8List.fromList(utf8.encode(info)));

Future<Orbit> _orbit() async {
  final of = SatelliteOrbits(keeps: false);
  await of.refresh(kSatellites.first.norad);
  return of.of(kSatellites.first.norad) ?? (throw StateError('no orbit'));
}

String _hm(int ms) => DateTime.fromMillisecondsSinceEpoch(ms).toIso8601String().substring(5, 19);

Future<void> _pass(Place here, int hz) async {
  final o = await _orbit(), p = o.passes(here, DateTime.now().millisecondsSinceEpoch).first;
  stdout.writeln('${_hm(p.start)} to ${_hm(p.end)}, up to ${p.top.round()} degrees');
  await Future<void>.delayed(Duration(milliseconds: math.max(0, p.start - 5000 - DateTime.now().millisecondsSinceEpoch)));
  await _listen([hz], (p.end - DateTime.now().millisecondsSinceEpoch) ~/ 1000 + 5, drift: [
    for (var ms = p.start - 5000; ms <= p.end; ms += 1000) (ms, o.look(here, ms).shift(hz)),
  ]);
}

Future<void> _listen(List<int> hz, int seconds, {List<(int, int)> drift = const []}) async {
  final radio = listRadios('/nonexistent').firstWhere((d) => !d.simulated);
  final done = Completer<void>();
  final levels = <int, int>{};
  var best = 0.0, nearly = 0;
  final since = Stopwatch()..start();
  final c = RadioCapture.start(radio, [for (final h in hz) RadioTuning(h, const ['ax25'], drift: drift)], 60, onEvent: (_, e) {
    switch (e.kind) {
      case RadioEventKind.level:
        levels[e.hz] = (levels[e.hz] ?? 0) + 1;
        best = math.max(best, e.level - e.floor);
        nearly = e.nearly;
      case RadioEventKind.frame:
        stdout.writeln('${e.hz} ${Ax25Frame.parse(e.bytes!)}');
      case RadioEventKind.error:
        stdout.writeln('after ${since.elapsed.inSeconds} s: ${e.why}');
      case RadioEventKind.ended:
        done.complete();
    }
  });
  Timer(Duration(seconds: seconds), c.stop);
  await done.future;
  stdout.writeln('${radio.name}: ${since.elapsed.inSeconds} s, levels told $levels, strongest ${best.toStringAsFixed(1)} dB above the noise, nearly read $nearly');
}

Future<void> main(List<String> args) async {
  if (args.length >= 3 && args[0] == 'listen') {
    await _listen([for (final m in args[1].split(',')) (double.parse(m) * 1e6).round()], int.parse(args[2]));
    return;
  }
  if (args.length >= 2 && args[0] == 'passes') {
    for (final p in (await _orbit()).passes(Place.parse(args[1])!, DateTime.now().millisecondsSinceEpoch)) {
      stdout.writeln('${_hm(p.start)} to ${_hm(p.end)}  ${p.top.round()} degrees  ${windOf(p.from)} to ${windOf(p.to)}');
    }
    return;
  }
  if (args.length >= 3 && args[0] == 'pass') {
    await _pass(Place.parse(args[1])!, (double.parse(args[2]) * 1e6).round());
    return;
  }
  if (args.length >= 4 && args[0] == 'send') {
    final air = SimulatedAir(args[1]);
    final mhz = args.length > 4 ? double.parse(args[4]) : 144.8;
    air.send(_frame(args[2], args[3]).encode(), 'ax25', (mhz * 1e6).round());
    return;
  }
  stdout.writeln('of 40 frames, by carrier over noise in 15 kHz, high tone x0.5 / x1 / x2');
  for (final cn in [6, 8, 10, 12, 15, 20]) {
    final row = <String>[];
    for (final lift in [0.5, 1.0, 2.0]) {
      var ok = 0;
      final rx = FmReceiver(rate: 960000, signed: false);
      final m = PacketModem((_) => ok++);
      const amp = 12.0;
      final noise = amp / math.sqrt(2 * math.pow(10, cn / 10) * 15000 / 960000);
      for (var k = 0; k < 40; k++) {
        final f = _frame('CT1ABC-9', '>number $k, a line of a usual length for APRS');
        m.take(rx.take(SimulatedAir.samples(PacketModem.modulate(f.encode(), lift: lift, deviation: 2500), _rnd,
            level: amp, noise: noise)));
      }
      row.add('$ok');
    }
    stdout.writeln('${'$cn'.padLeft(3)} dB  ${row.join(' / ')}');
  }
  for (final (rate, signed) in [(960000, false), (1920000, true)]) {
    final b = Uint8List.fromList([for (var k = 0; k < rate * 2; k++) _rnd.nextInt(256)]);
    final rx = FmReceiver(rate: rate, signed: signed);
    final m = PacketModem((_) {});
    m.take(rx.take(b));
    final sw = Stopwatch()..start();
    for (var k = 0; k < 5; k++) {
      m.take(rx.take(b));
    }
    stdout.writeln('$rate samples a second: ${(sw.elapsedMilliseconds / 50).toStringAsFixed(1)}% of one core');
  }
}
