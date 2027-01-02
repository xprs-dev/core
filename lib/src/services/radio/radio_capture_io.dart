/// A software radio on USB, read through the driver Linux already has for it
/// (`/dev/swradio0`: HackRF One, and the RTL2832 sticks), so nothing has to
/// be installed.
///
/// Every call here blocks, and two million samples a second have to be
/// worked through, so all of it runs on a worker isolate of its own. What
/// comes back to the service is a frame when one was heard, and once in two
/// seconds how strong the channel is.
///
/// It listens. A HackRF has a second device for transmitting (index 1): it is
/// never listed and never opened, and there is no code here to write to one.
library;

import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'fm_receiver.dart';
import 'radio_languages.dart';
import 'radio_types.dart';
import 'simulated_air_io.dart';
import 'usb_port_io.dart';
import 'usb_radio_io.dart';

const int _oRdwrNonblock = 0x0002 | 0x0800;
const int _eacces = 13, _ebusy = 16, _enodev = 19;
const int _pollin = 1;

int _io(int dir, int nr, int size) => dir << 30 | size << 16 | 0x56 << 8 | nr;
final int _gFmt = _io(3, 4, 208);
final int _sCtrl = _io(3, 28, 8);
final int _queryCtrl = _io(3, 36, 68);
final int _gFreq = _io(3, 56, 44);
final int _sFreq = _io(1, 57, 44);

// The amplifiers, as the driver names them (linux/v4l2-controls.h).
const int _lnaGain = 0x00a2092a, _ifGain = 0x00a2093e;

final class _PollFd extends Struct {
  @Int32()
  external int fd;
  @Int16()
  external int events;
  @Int16()
  external int revents;
}

class _Libc {
  _Libc() : _lib = DynamicLibrary.process();
  final DynamicLibrary _lib;
  late final open = _lib
      .lookupFunction<Int32 Function(Pointer<Utf8>, Int32), int Function(Pointer<Utf8>, int)>('open');
  late final close = _lib.lookupFunction<Int32 Function(Int32), int Function(int)>('close');
  late final read = _lib.lookupFunction<IntPtr Function(Int32, Pointer<Uint8>, IntPtr),
      int Function(int, Pointer<Uint8>, int)>('read');
  late final ioctl = _lib.lookupFunction<Int32 Function(Int32, Uint64, Pointer<Uint8>),
      int Function(int, int, Pointer<Uint8>)>('ioctl');
  late final poll = _lib.lookupFunction<Int32 Function(Pointer<_PollFd>, Uint64, Int32),
      int Function(Pointer<_PollFd>, int, int)>('poll');
  late final _errno =
      _lib.lookupFunction<Pointer<Int32> Function(), Pointer<Int32> Function()>('__errno_location');
  int get errno => _errno().value;
}

/// Real radios are read through the driver of Linux, or driven by this program
/// where the platform hands them over ([CoreHost.usbRadio]: Android).
bool get radiosSupported => Platform.isLinux || Platform.isAndroid;

/// Where the simulated air of this device is ([base]: where XPRS keeps its files).
String radioAirAt(String base) => simulatedAirAt(base);

/// Something was plugged in or pulled out.
Stream<void> radioChanges(String base) {
  final out = StreamController<void>.broadcast();
  void look(String folder, bool Function(String path) radio) {
    if (!Directory(folder).existsSync()) return;
    Directory(folder)
        .watch(events: FileSystemEvent.create | FileSystemEvent.delete | FileSystemEvent.move)
        .where((e) => radio(e.path))
        .listen((_) => out.add(null), onError: (_) {});
  }

  if (Platform.isLinux) look('/dev', (p) => p.contains('swradio'));
  for (final air in simulatedAirs(base)) {
    look(File(air).parent.path, (p) => p == air);
  }
  return out.stream;
}

/// The radios on USB now. Reads sysfs with blocking calls: run it off the
/// isolate that draws.
/// [base] is where XPRS keeps its files (for the simulated air).
List<RadioDevice> listRadios(String base) {
  final out = <RadioDevice>[];
  final air = simulatedAir(base);
  final dir = Directory('/sys/class/video4linux');
  if (Platform.isLinux && dir.existsSync()) {
    final names = [
      for (final e in dir.listSync()) e.path.split('/').last,
    ].where((n) => n.startsWith('swradio')).toList()
      ..sort();
    for (final name in names) {
      final sys = '${dir.path}/$name';
      String readOr(String f) {
        try {
          return File(f).readAsStringSync().trim();
        } catch (_) {
          return '';
        }
      }

      if (readOr('$sys/index') != '0') continue; // the transmitting side
      var usb = '';
      for (final up in ['device', 'device/..', 'device/../..', 'device/../../..']) {
        if (File('$sys/$up/idVendor').existsSync()) {
          usb = '$sys/$up';
          break;
        }
      }
      if (usb.isEmpty) continue;
      final vid = readOr('$usb/idVendor'), pid = readOr('$usb/idProduct');
      final serial = readOr('$usb/serial');
      final product = readOr('$usb/product');
      // Sticks leave the factory with one serial number for all of them:
      // where it is plugged in tells two apart.
      final plain = serial.replaceAll('0', '').length < 4;
      final port = plain ? '@${Directory(usb).resolveSymbolicLinksSync().split('/').last}' : '';
      out.add(RadioDevice(
        id: '$vid:$pid:$serial$port',
        path: '/dev/$name',
        name: _model(vid, pid, product, readOr('$sys/name')),
        permitted: _mayOpen('/dev/$name'),
        air: air ?? simulatedAirAt(base),
      ));
    }
  }
  // A stand-in where there is no radio, so that a phone or a second machine can
  // be the other end; a radio that is there simulates itself.
  if (air != null && (out.isEmpty || Platform.environment.containsKey('XPRS_RADIO_AIR'))) {
    out.add(RadioDevice(
        id: 'simulated', path: air, name: 'Simulated radio', permitted: true, simulated: true));
  }
  return out;
}

String _model(String vid, String pid, String product, String driver) {
  if (vid == '1d50' && pid == '6089') return 'HackRF One';
  if (vid == '1d50' && pid == 'cc15') return 'rad1o';
  if (vid == '0bda' && (pid == '2838' || pid == '2832')) return 'RTL-SDR';
  return product.isNotEmpty ? product : driver;
}

bool _mayOpen(String path) {
  final c = _Libc();
  final p = path.toNativeUtf8();
  try {
    final fd = c.open(p, _oRdwrNonblock);
    if (fd < 0) return c.errno != _eacces;
    c.close(fd);
    return true;
  } finally {
    malloc.free(p);
  }
}

/// A radio at work. [events] says what it heard until [stop].
class RadioCapture {
  RadioCapture._();
  SendPort? _ctl;
  bool _stopped = false;

  /// Returned at once, so that whoever asked holds it before the first event.
  static RadioCapture start(
    RadioDevice device,
    List<RadioTuning> on,
    int gain, {
    required void Function(RadioCapture from, RadioEvent e) onEvent,
  }) {
    final inbox = ReceivePort();
    final c = RadioCapture._();
    inbox.listen((m) {
      if (m is SendPort) {
        c._ctl = m;
        if (c._stopped) m.send(null);
        return;
      }
      if (m == null) {
        inbox.close(); // the worker has ended
        onEvent(c, const RadioEvent.ended());
        return;
      }
      final l = m as List;
      switch (l[0]) {
        case 'frame':
          onEvent(c, RadioEvent.frame(l[5] as int, l[4] as String, l[1] as Uint8List, l[2] as double, l[3] as double));
        case 'level':
          onEvent(c, RadioEvent.level(l[4] as int, l[1] as double, l[2] as double, l[3] as int));
        case 'groups':
          onEvent(c, RadioEvent.groups([for (final g in l[1] as List) (g as List).cast<int>()]));
        case 'error':
          onEvent(c, RadioEvent.error(l[1] as String));
      }
    });
    unawaited(Isolate.spawn(_work, (inbox.sendPort, device.path, on, gain),
            debugName: 'radio', onExit: inbox.sendPort)
        .then((_) {}, onError: (Object e) {
      onEvent(c, RadioEvent.error('$e'));
      inbox.close();
      onEvent(c, const RadioEvent.ended());
    }));
    return c;
  }

  /// Put [frame] on the air. Taken by a simulated radio alone.
  void send(Uint8List frame, String carrier, int hz) => _ctl?.send([frame, carrier, hz]);

  /// Go to [hz], when what is being said has ended. For frequencies that cannot be
  /// heard at once.
  void go(int hz) => _ctl?.send(hz);

  void stop() {
    _stopped = true;
    _ctl?.send(null);
  }
}

/// One channel at work: its receiver, its decoders and how strong it is.
class _Channel {
  _Channel(RadioTuning on, int rate, bool signed, int centre, this.out)
      : hz = on.hz,
        rx = FmReceiver(rate: rate, signed: signed, shift: on.hz - centre, ears: on.ears) {
    decoders = [
      for (final ear in rx.ears)
        [
          for (final id in on.carriers)
            if (kRadioCarriers[id] case final d? when !d.wide) d.make((f) => _heard(f, ear, id), rx.sums),
        ],
    ];
    for (final id in on.carriers) {
      if (kRadioCarriers[id] case final d? when d.wide) {
        late final WideCarrier c;
        c = d.make((f) => out.send(['frame', f, c.quality, c.offset, id, hz]), rx.sums) as WideCarrier;
        wide.add(c);
      }
    }
    rx.wide = wide.isNotEmpty;
  }

  /// What takes the band and not the sound of an ear.
  final List<RadioCarrier> wide = [];

  /// Two ears that stand side by side may read the same frame: it is one.
  void _heard(Uint8List f, FmEar ear, String carrier) {
    final now = _clock.elapsedMilliseconds, same = String.fromCharCodes(f);
    if (same == _last && now - _lastMs < 700) return;
    _last = same;
    _lastMs = now;
    out.send(['frame', f, ear.levelDb, ear.offsetHz, carrier, hz]);
  }

  final Stopwatch _clock = Stopwatch()..start();
  String _last = '';
  int _lastMs = 0;
  final int hz;
  final SendPort out;
  final FmReceiver rx;
  late final List<List<RadioCarrier>> decoders;
  double peak = -120, quiet = 0, level = -120;

  void take(Uint8List b) {
    rx.take(b);
    for (final c in wide) {
      c.take(rx.band);
    }
    level = -120;
    for (var k = 0; k < rx.ears.length; k++) {
      for (final d in decoders[k]) {
        d.take(rx.ears[k].sound);
      }
      level = math.max(level, rx.ears[k].levelDb);
    }
    peak = math.max(peak, level);
  }

  /// Somebody is speaking there now.
  bool get busy => quiet != 0 && level > quiet + 8;

  void say() {
    // The noise of the channel: falls at once, rises slowly.
    quiet = quiet == 0 || level < quiet ? level : quiet + 0.05 * (level - quiet);
    out.send(['level', peak, quiet, decoders.first.followedBy(wide).fold<int>(0, (n, d) => n + d.nearly), hz]);
    peak = -120;
  }
}

/// The channels of a radio, turn by turn. What it is given are the samples of
/// the frequency [centre] says.
class _Listening {
  _Listening(List<RadioTuning> on, int rate, bool signed, SendPort out)
      : turns = radioTurns([for (final c in on) c.hz], rate) {
    for (final t in turns) {
      channels.add([
        for (final c in on)
          if (t.hz.contains(c.hz)) _Channel(c, rate, signed, t.centre, out),
      ]);
    }
    out.send(['groups', [for (final t in turns) t.hz]]);
  }

  /// How long at most it waits for the end of what is being said.
  static const int holdMs = 15000;

  final List<RadioTurn> turns;
  final List<List<_Channel>> channels = [];
  final Stopwatch _said = Stopwatch()..start(), _turn = Stopwatch()..start();
  final Stopwatch _calm = Stopwatch()..start(), _asked = Stopwatch();
  int _at = 0;

  /// A frequency to go to (radio_plan.dart decides), 0 for none.
  int _want = 0;
  void go(int hz) {
    if (_want == hz) return;
    _want = hz;
    _asked
      ..reset()
      ..start();
  }

  int get centre => turns[_at].centre;

  /// Takes [b]; true when the radio has to be tuned to [centre], which is new.
  bool take(Uint8List b) {
    // Just tuned: what was on its way is still from before.
    if (turns.length > 1 && _turn.elapsedMilliseconds < 80) return false;
    final now = channels[_at];
    for (final c in now) {
      c.take(b);
    }
    if (now.any((c) => c.busy)) _calm.reset();
    if (_said.elapsedMilliseconds >= 2000) {
      _said.reset();
      for (final c in now) {
        c.say();
      }
    }
    if (_want == 0) return false;
    // To its end, and a little longer: a decoder reads the last words from what
    // comes after them.
    if (_calm.elapsedMilliseconds < 300 && _asked.elapsedMilliseconds < holdMs) return false;
    final there = turns.indexWhere((t) => t.hz.contains(_want));
    _want = 0;
    if (there < 0 || there == _at) return false;
    _at = there;
    _turn.reset();
    _said.reset();
    return true;
  }
}

Future<void> _work((SendPort, String, List<RadioTuning>, int) a) async {
  final (out, path, on, gain) = a;
  final ctl = ReceivePort();
  var stop = false;
  void Function(Uint8List frame, String carrier, int hz)? transmit;
  _Listening? at;
  ctl.listen((m) {
    if (m is int) {
      at?.go(m);
    } else if (m is List) {
      transmit?.call(m[0] as Uint8List, m[1] as String, m[2] as int);
    } else {
      stop = true;
    }
  });
  out.send(ctl.sendPort);

  try {
    if (path.startsWith('usb:')) {
      await _driven(path, on, gain, out, () => stop, (l) => at = l);
      return;
    }
    if (!path.startsWith('/dev/')) {
      Directory(path).createSync(recursive: true);
      final air = SimulatedAir(path)..open();
      transmit = air.send;
      final rate = radioRate([for (final c in on) c.hz], signed: false);
      final l = at = _Listening(on, rate, false, out);
      final rnd = math.Random();
      // A tenth of a second of an empty channel, again and again: the pace of
      // a radio, whose samples never stop.
      final empty = SimulatedAir.samples(null, rnd, rate: rate, silent: kAudioRate ~/ 10);
      for (final _ in Iterable<int>.generate(1 << 40)) {
        if (stop) return;
        final said = air.heard(l.centre, rate, rnd);
        for (final b in said) {
          for (var at = 0; at < b.length; at += 65536) {
            l.take(Uint8List.sublistView(b, at, math.min(at + 65536, b.length)));
          }
        }
        l.take(empty);
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      return;
    }
    await _device(path, on, gain, out, () => stop, (l) => at = l);
  } catch (e) {
    final gone = !path.startsWith('/dev/') && !path.startsWith('usb:') && !Directory(path).existsSync();
    out.send(['error', gone ? kRadioUnplugged : '$e']);
  } finally {
    ctl.close();
  }
}

/// A radio this program drives itself (usb_radio_io.dart). [path] is
/// `usb:` and the number of the open device or its file, its vendor, its product
/// and what it calls itself, with `|` between.
Future<void> _driven(String path, List<RadioTuning> on, int gain, SendPort out,
    bool Function() stopped, void Function(_Listening l) at) async {
  final p = path.substring(4).split('|');
  final fd = int.tryParse(p[0]);
  final port = fd == null ? UsbPort.open(p[0]) : UsbPort(fd);
  UsbRadio? radio;
  try {
    port.claim();
    final r = usbRadio(int.parse(p[1], radix: 16), int.parse(p[2], radix: 16), port, p.last);
    if (r == null) throw const UsbFailed('a radio that is not known here');
    await r.open();
    radio = r;
    final rate = radioRate([for (final c in on) c.hz], signed: r.signed);
    final l = _Listening(on, rate, r.signed, out);
    at(l);
    r
      ..rate(rate)
      ..gain(gain);
    if (!r.tune(l.centre)) throw const UsbFailed('does not reach this frequency');
    r.start();
    port.listen(r.endpoint);
    var silent = 0;
    while (!stopped()) {
      var move = false;
      if (port.next((b) => move = l.take(b))) {
        silent = 0;
      } else if (++silent > 10) {
        throw const UsbFailed('the radio sends nothing');
      }
      if (move && !r.tune(l.centre)) throw const UsbFailed('does not reach this frequency');
      // Let a stop in: a turn of this isolate, not a wait.
      await Future<void>.delayed(Duration.zero);
    }
  } finally {
    try {
      radio?.stop();
    } catch (_) {
      // Pulled out: nothing to switch off.
    }
    port.close();
  }
}

Future<void> _device(String path, List<RadioTuning> on, int gain, SendPort out,
    bool Function() stopped, void Function(_Listening l) at) async {
  final c = _Libc();
  final name = path.toNativeUtf8();
  final buf = malloc<Uint8>(65536);
  final arg = calloc<Uint8>(256);
  final pfd = calloc<_PollFd>();
  final fd = c.open(name, _oRdwrNonblock);
  try {
    if (fd < 0) {
      out.send(['error', c.errno == _eacces ? 'no permission' : 'cannot open (${c.errno})']);
      return;
    }
    final d = ByteData.sublistView(arg.asTypedList(256));
    void clear() => arg.asTypedList(256).fillRange(0, 256, 0);
    clear();
    d.setUint32(0, 11, Endian.host); // samples of a software radio
    c.ioctl(fd, _gFmt, arg);
    final four = String.fromCharCodes(arg.asTypedList(12).sublist(8));
    if (four != 'CU08' && four != 'CS08') {
      out.send(['error', 'samples of an unknown kind ($four)']);
      return;
    }
    final signed = four == 'CS08';
    bool tune(int kind, int tuner, int value) {
      clear();
      d.setUint32(0, tuner, Endian.host);
      d.setUint32(4, kind, Endian.host);
      d.setUint32(8, value, Endian.host);
      return c.ioctl(fd, _sFreq, arg) == 0;
    }

    final rate = radioRate([for (final c in on) c.hz], signed: signed);
    final l = _Listening(on, rate, signed, out);
    at(l);
    if (!tune(4, 0, rate) || !tune(5, 1, l.centre)) {
      out.send(['error', c.errno == _ebusy ? 'in use by another program' : 'does not take this frequency']);
      return;
    }
    clear();
    d.setUint32(0, 1, Endian.host);
    d.setUint32(4, 5, Endian.host);
    if (c.ioctl(fd, _gFreq, arg) == 0) {
      final got = d.getUint32(8, Endian.host);
      if ((got - l.centre).abs() > 1000) {
        out.send(['error', 'does not reach this frequency']);
        return;
      }
    }
    // The amplifiers this radio lets us set; one that has none sets itself.
    for (final id in const [_lnaGain, _ifGain]) {
      clear();
      d.setUint32(0, id, Endian.host);
      if (c.ioctl(fd, _queryCtrl, arg) != 0) continue;
      final lo = d.getInt32(40, Endian.host), hi = d.getInt32(44, Endian.host);
      final step = math.max(1, d.getInt32(48, Endian.host));
      clear();
      d.setUint32(0, id, Endian.host);
      d.setInt32(4, lo + ((hi - lo) * gain / 100 / step).round() * step, Endian.host);
      c.ioctl(fd, _sCtrl, arg);
    }
    pfd.ref
      ..fd = fd
      ..events = _pollin;
    var silent = 0, failed = 0;
    // The first read starts the radio. Why a read gave nothing is not believed
    // the first time: the runtime makes calls of its own between ours, and the
    // reason left behind may be that of another (a radio still plugged in
    // was called unplugged once in ten minutes, on the Pi, 31 December). Asked
    // whether there is something to read, a radio that is gone says so at once,
    // every time.
    while (!stopped()) {
      final n = c.read(fd, buf, 65536);
      if (n > 0) {
        silent = failed = 0;
        if (l.take(buf.asTypedList(n)) && !tune(5, 1, l.centre)) {
          out.send(['error', 'does not reach this frequency']);
          return;
        }
      } else {
        final why = c.errno;
        if (c.poll(pfd, 1, 500) == 0) {
          if (++silent > 10) {
            out.send(['error', 'the radio sends nothing']);
            return;
          }
        } else if (++failed > 50) {
          out.send([
            'error',
            switch (why) {
              _ebusy => 'in use by another program',
              _enodev => kRadioUnplugged,
              _ => 'reading failed ($why)',
            }
          ]);
          return;
        }
      }
      // Let a stop in: a turn of this isolate, not a wait.
      await Future<void>.delayed(Duration.zero);
    }
  } finally {
    if (fd >= 0) c.close(fd);
    malloc.free(name);
    malloc.free(buf);
    calloc.free(arg);
    calloc.free(pfd);
  }
}
