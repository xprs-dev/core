// How weak a sender the packet receiver still reads, and what it costs.
//
//   dart compile exe tool/radio_bench.dart -o /tmp/radio_bench && /tmp/radio_bench
//   /tmp/radio_bench send FOLDER CT1ABC-9 ':CT7ME    :hello{1' [144.800]
//     a handheld that speaks APRS, on the simulated air of FOLDER
//   /tmp/radio_bench page FOLDER 1234567 'words' 439.9875
//     a message to a pager, on the simulated air
//   /tmp/radio_bench listen 144.800,145.825 600
//     the radio plugged in here, for ten minutes: what it hears, and whether it lasts
//   DRIVE='/dev/bus/usb/003/029|1d50|6089|' /tmp/radio_bench listen 144.800 20
//     the same with our own driver, as on a phone
//   /tmp/radio_bench tape FILE 960000 unsigned [OUT]
//     what a recording of a radio holds (v4l2-ctl --stream-to), tuned a quarter of its
//     rate below the channel; OUT gets the sound of what was strong, 16 bit, 48000
//   /tmp/radio_bench weather FOLDER 36000 [137.9]
//     the satellites METEOR-M, for ten hours: every pass it hears, and its pictures
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:xprs_core/src/services/radio/ax25.dart';
import 'package:xprs_core/src/services/radio/fm_receiver.dart';
import 'package:xprs_core/src/services/radio/lrpt/lrpt_receiver.dart';
import 'package:xprs_core/src/services/radio/packet_modem.dart';
import 'package:xprs_core/src/services/radio/pocsag.dart';
import 'package:xprs_core/src/services/radio/radio_capture_io.dart';
import 'package:xprs_core/src/services/radio/radio_pictures.dart';
import 'package:xprs_core/src/services/radio/radio_plan.dart';
import 'package:xprs_core/src/services/radio/radio_types.dart';
import 'package:xprs_core/src/services/radio/simulated_air_io.dart';

final _rnd = math.Random(7);
Ax25Frame _frame(String from, String info, [List<String> path = const ['WIDE1-1', 'WIDE2-1']]) =>
    Ax25Frame(from, 'APRS', path, Uint8List.fromList(utf8.encode(info)));

Future<void> _listen(List<int> hz, int seconds) async {
  final own = Platform.environment['DRIVE'];
  final radio = own != null
      ? RadioDevice(id: 'own', path: 'usb:$own', name: 'driven by us', permitted: true)
      : listRadios('/nonexistent').firstWhere((d) => !d.simulated);
  final done = Completer<void>();
  final levels = <int, int>{}, floor = <int, double>{};
  final since = Stopwatch()..start();
  final said = <int, RadioActivity>{};
  RadioPlan? plan;
  var at = 0;

  final c = RadioCapture.start(radio, [for (final h in hz) RadioTuning(h, h > 400000000 && h < 470000000 ? const ['ax25', 'pocsag'] : const ['ax25'], ears: const [0])], int.parse(Platform.environment['GAIN'] ?? '60'), onEvent: (c, e) {
    final now = DateTime.now().millisecondsSinceEpoch;
    switch (e.kind) {
      case RadioEventKind.groups:
        plan = RadioPlan(e.together, (hz) => said.putIfAbsent(hz, RadioActivity.new));
        stdout.writeln('${DateTime.now()} heard together: ${e.together}');
      case RadioEventKind.level:
        if (plan?.tick(now, e.hz) case final to?) c.go(to);
        if (e.hz != at) stdout.writeln('${DateTime.now()} now on ${at = e.hz}');
        levels[e.hz] = (levels[e.hz] ?? 0) + 1;
        final up = e.level - e.floor;
        if (up > 6) stdout.writeln('${DateTime.now()} ${e.hz} something at ${e.level.toStringAsFixed(1)} dB, ${up.toStringAsFixed(1)} above the noise, nearly read ${e.nearly}');
        floor[e.hz] = e.floor;
      case RadioEventKind.frame:
        plan?.heard(now, e.hz);
        stdout.writeln('${DateTime.now()} ${e.hz} ${e.offset.round()} Hz off, ${e.level.toStringAsFixed(1)} dB: ${e.carrier == 'pocsag' ? utf8.decode(e.bytes!) : Ax25Frame.parse(e.bytes!)}');
      case RadioEventKind.error:
        stdout.writeln('after ${since.elapsed.inSeconds} s: ${e.why}');
      case RadioEventKind.ended:
        done.complete();
    }
  });
  Timer(Duration(seconds: seconds), c.stop);
  await done.future;
  stdout.writeln('${radio.name}: ${since.elapsed.inSeconds} s, levels told $levels, noise ${floor.map((k, v) => MapEntry(k, v.round()))}');
}

Future<void> _weather(String folder, int seconds, int hz) async {
  final own = Platform.environment['DRIVE'];
  final radio = own != null
      ? RadioDevice(id: 'own', path: 'usb:$own', name: 'driven by us', permitted: true)
      : listRadios('/nonexistent').firstWhere((d) => !d.simulated);
  final pass = RadioPictures(), done = Completer<void>();
  var said = 0, loud = -200.0, floor = 0.0;
  Future<void> end() async {
    final from = DateTime.fromMillisecondsSinceEpoch(pass.startMs), frames = pass.frames;
    final got = await pass.end();
    stdout.writeln('${DateTime.now()} a pass since $from: $frames frames, ${got?.satellite} ${got?.lines} lines, channels ${got?.channels}');
    for (final (kind, jpg) in got?.pictures ?? const <(String, Uint8List)>[]) {
      File('$folder/${from.toString().substring(0, 16).replaceAll(':', '-')} $kind.jpg').writeAsBytesSync(jpg);
    }
  }

  final c = RadioCapture.start(radio, [RadioTuning(hz, const ['lrpt'])], int.parse(Platform.environment['GAIN'] ?? '60'), onEvent: (c, e) {
    final now = DateTime.now().millisecondsSinceEpoch;
    switch (e.kind) {
      case RadioEventKind.frame:
        pass.take(e.bytes!, e.level, now);
        if (now - said > 10000) {
          said = now;
          stdout.writeln('${DateTime.now()} ${e.offset.round()} Hz off, ${e.level.toStringAsFixed(1)} dB, ${pass.frames} frames');
        }
      case RadioEventKind.level:
        if (e.level > loud) loud = e.level;
        floor = e.floor;
        if (pass.over(now)) unawaited(end());
        if (now - said > 300000) {
          said = now;
          stdout.writeln('${DateTime.now()} nothing; noise ${floor.toStringAsFixed(1)}, strongest ${loud.toStringAsFixed(1)}');
          loud = -200;
        }
      case RadioEventKind.error:
        stdout.writeln('${DateTime.now()} ${e.why}');
      case RadioEventKind.ended:
        done.complete();
      case RadioEventKind.groups:
    }
  });
  Timer(Duration(seconds: seconds), c.stop);
  await done.future;
  if (pass.on) await end();
  exit(0);
}

void _tape(String file, int rate, bool signed, String? out) {
  final f = File(file).openSync();
  final sound = out == null ? null : File(out).openSync(mode: FileMode.write);
  final rx = FmReceiver(rate: rate, signed: signed);
  var at = 0.0;
  final p = Pocsag((b) => stdout.writeln('${at.toStringAsFixed(1)} s, ${rx.offsetHz.round()} Hz off: ${utf8.decode(b)}'));
  final m = PacketModem((b) => stdout.writeln('${at.toStringAsFixed(1)} s: ${Ax25Frame.parse(b)}'));
  final piece = Uint8List(rate * 2 ~/ 10);
  var floor = 0.0, strong = false;
  while (f.readIntoSync(piece) == piece.length) {
    final s = rx.take(piece);
    p.take(s);
    m.take(s);
    at += 0.1;
    final now = rx.levelDb;
    if (floor == 0 || now < floor) floor = now;
    floor += 0.02;
    final up = now > floor + 8;
    if (up != strong) {
      stdout.writeln('${at.toStringAsFixed(1)} s: ${up ? 'a signal' : 'gone'}, ${now.toStringAsFixed(1)} dB over ${floor.toStringAsFixed(1)}, ${rx.offsetHz.round()} Hz off, nearly ${p.nearly}');
      strong = up;
    }
    if (strong && sound != null) {
      sound.writeFromSync(Uint8List.sublistView(Int16List.fromList([for (final v in s) v.clamp(-32000, 32000).round()])));
    }
  }
}

Future<void> main(List<String> args) async {
  if (args.length >= 3 && args[0] == 'listen') {
    await _listen([for (final m in args[1].split(',')) (double.parse(m) * 1e6).round()], int.parse(args[2]));
    return;
  }
  if (args.length >= 3 && args[0] == 'weather') {
    await _weather(args[1], int.parse(args[2]), ((args.length > 3 ? double.parse(args[3]) : 137.9) * 1e6).round());
    return;
  }
  if (args.length >= 4 && args[0] == 'tape') {
    _tape(args[1], int.parse(args[2]), args[3] == 'signed', args.length > 4 ? args[4] : null);
    return;
  }
  if (args.length >= 5 && args[0] == 'page') {
    SimulatedAir(args[1]).send(PagerMessage(int.parse(args[2]), 3, 1200, args[3], raw: args[3]).encode(), 'pocsag', (double.parse(args[4]) * 1e6).round());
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
    final w = LrptReceiver(192000, (_) {}, sums: rx.sums);
    rx.wide = true;
    sw.reset();
    for (var k = 0; k < 5; k++) {
      rx.take(b);
      w.take(rx.band);
    }
    stdout.writeln('the same, waiting for a weather satellite: ${(sw.elapsedMilliseconds / 50).toStringAsFixed(1)}%');
    if (Platform.environment['TAPE'] case final t? when !signed) {
      var n = 0;
      final all = File(t).readAsBytesSync(), rx = FmReceiver(rate: rate, signed: false)..wide = true;
      final w = LrptReceiver(192000, (_) => n++, sums: rx.sums);
      sw.reset();
      for (var k = 0; k + 65536 <= all.length; k += 65536) {
        rx.take(Uint8List.sublistView(all, k, k + 65536));
        w.take(rx.band);
      }
      stdout.writeln('receiving one: ${(sw.elapsedMilliseconds / (all.length / 2 / rate) / 10).toStringAsFixed(1)}%, $n frames, ${w.broken} broken');
    }
  }
}
