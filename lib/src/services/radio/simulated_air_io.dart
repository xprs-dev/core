/// A radio that is not there: two devices on one simulated air, to try sending
/// and receiving without a transmitter, a licence or an antenna.
///
/// The air is a folder. Sending writes a file into it with the frequency and
/// the frame; every other simulated radio on that folder turns the frame into
/// samples as a sender would have put them there (tones, FM, its place on the
/// band, noise) and works them through the same receiver as a real one. Only
/// the electromagnetic wave is missing, so what is seen here is what a radio
/// shows. Copying the files to a second machine joins the two.
///
/// It shows up only where somebody made the folder: `XPRS_RADIO_AIR`, or
/// `station/air` where XPRS keeps its files, or `radio-air` among the files a
/// phone shares over its cable.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'fm_receiver.dart';
import 'packet_modem.dart';

const int simulatedRate = 960000;

/// The folder of the air on this machine, or null. [base] is where XPRS keeps
/// its files.
String? simulatedAir(String base) {
  final phone = RegExp(r'^/data/(?:user/\d+|data)/([\w.]+)/').firstMatch(base);
  for (final d in [
    Platform.environment['XPRS_RADIO_AIR'] ?? '',
    '$base/station/air',
    if (phone != null) '/storage/emulated/0/Android/data/${phone.group(1)}/files/radio-air',
  ]) {
    if (d.isNotEmpty && Directory(d).existsSync()) return d;
  }
  return null;
}

class SimulatedAir {
  SimulatedAir(this.dir) : me = '${DateTime.now().microsecondsSinceEpoch}-$pid';
  final String dir;
  final String me;
  int _n = 0;
  final Set<String> _seen = {};

  Iterable<File> _files() sync* {
    for (final e in Directory(dir).listSync()) {
      if (e is File && e.path.endsWith('.frame')) yield e;
    }
  }

  /// What is lying there already was said before we listened.
  void open() => _seen.addAll([for (final f in _files()) f.path.split('/').last]);

  /// Put [frame] on the air at [hz].
  void send(Uint8List frame, String carrier, int hz) {
    final name = '$me-${++_n}.frame';
    _seen.add(name); // nobody hears themselves
    final tmp = File('$dir/$name.part');
    tmp.writeAsStringSync(jsonEncode({'hz': hz, 'carrier': carrier, 'frame': base64Encode(frame)}));
    tmp.renameSync('$dir/$name');
    // The air does not keep anything: what is ten minutes old goes.
    final old = DateTime.now().subtract(const Duration(minutes: 10));
    for (final f in _files()) {
      try {
        if (f.lastModifiedSync().isBefore(old)) f.deleteSync();
      } catch (_) {}
    }
  }

  /// What was said since the last look, as the samples of a receiver on [hz];
  /// a sender too far from it is not heard, as on a real band.
  List<Uint8List> heard(int hz, math.Random rnd) {
    final out = <Uint8List>[];
    for (final f in _files()) {
      if (!_seen.add(f.path.split('/').last)) continue;
      try {
        final j = jsonDecode(f.readAsStringSync()) as Map;
        final off = (j['hz'] as num).toInt() - hz;
        if (j['carrier'] != 'ax25' || off.abs() > 12000) continue;
        out.add(samples(PacketModem.modulate(base64Decode('${j['frame']}')), rnd,
            offset: off + 300.0 - rnd.nextInt(600)));
      } catch (_) {
        // Half a file, or none of ours.
      }
    }
    return out;
  }

  static double _gauss(math.Random r) =>
      math.sqrt(-2 * math.log(1 - r.nextDouble())) * math.cos(2 * math.pi * r.nextDouble());

  /// [sound] as the samples an RTL2832 gives when it is tuned as FmReceiver
  /// asks. [silent] sound values of noise alone when there is none.
  static Uint8List samples(Float64List? sound, math.Random rnd,
      {int silent = 0, double offset = 0, double level = 24, double noise = 10}) {
    const per = simulatedRate ~/ kAudioRate;
    final n = sound?.length ?? silent;
    final out = Uint8List(n * per * 2);
    var turn = 0.0;
    var at = 0;
    for (var k = 0; k < n; k++) {
      for (var j = 0; j < per; j++) {
        turn += 2 * math.pi * (simulatedRate / 4 + (sound?[k] ?? 0) + offset) / simulatedRate;
        final a = sound == null ? 0.0 : level;
        out[at++] = (a * math.cos(turn) + noise * _gauss(rnd) + 127.5).round().clamp(0, 255);
        out[at++] = (a * math.sin(turn) + noise * _gauss(rnd) + 127.5).round().clamp(0, 255);
      }
    }
    return out;
  }
}
