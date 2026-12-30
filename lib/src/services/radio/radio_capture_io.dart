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

const int _oRdwrNonblock = 0x0002 | 0x0800;
const int _eagain = 11, _eacces = 13, _ebusy = 16;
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

/// Real radios are read on Linux; a simulated one works anywhere.
bool get radiosSupported => Platform.isLinux;

/// Something was plugged in or pulled out.
Stream<void> radioChanges() => !Platform.isLinux
    ? const Stream.empty()
    : Directory('/dev')
        .watch(events: FileSystemEvent.create | FileSystemEvent.delete)
        .where((e) => e.path.contains('swradio'));

/// The radios on USB now. Reads sysfs with blocking calls: run it off the
/// isolate that draws.
/// [base] is where XPRS keeps its files (for the simulated air).
List<RadioDevice> listRadios(String base) {
  final out = <RadioDevice>[];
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
      ));
    }
  }
  final air = simulatedAir(base);
  if (air != null) {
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
    int hz,
    int gain,
    List<String> carriers, {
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
          onEvent(c, RadioEvent.frame(l[4] as String, l[1] as Uint8List, l[2] as double, l[3] as double));
        case 'level':
          onEvent(c, RadioEvent.level(l[1] as double, l[2] as double, l[3] as int));
        case 'error':
          onEvent(c, RadioEvent.error(l[1] as String));
      }
    });
    unawaited(Isolate.spawn(_work, (inbox.sendPort, device.path, hz, gain, carriers),
            debugName: 'radio', onExit: inbox.sendPort)
        .then((_) {}, onError: (Object e) {
      onEvent(c, RadioEvent.error('$e'));
      inbox.close();
      onEvent(c, const RadioEvent.ended());
    }));
    return c;
  }

  /// Put [frame] on the air. Taken by a simulated radio alone.
  void send(Uint8List frame, String carrier) => _ctl?.send([frame, carrier]);

  void stop() {
    _stopped = true;
    _ctl?.send(null);
  }
}

Future<void> _work((SendPort, String, int, int, List<String>) a) async {
  final (out, path, hz, gain, carriers) = a;
  final ctl = ReceivePort();
  var stop = false;
  void Function(Uint8List frame, String carrier)? transmit;
  ctl.listen((m) {
    if (m is List) {
      transmit?.call(m[0] as Uint8List, m[1] as String);
    } else {
      stop = true;
    }
  });
  out.send(ctl.sendPort);

  FmReceiver? rx;
  var quiet = 0.0;
  final decoders = [
    for (final id in carriers)
      if (kRadioCarriers[id] case final d?)
        d.make((f) => out.send(['frame', f, rx!.levelDb, rx!.offsetHz, id])),
  ];
  final since = Stopwatch()..start();
  var peak = -120.0;
  void took(Uint8List b) {
    final sound = rx!.take(b);
    for (final d in decoders) {
      d.take(sound);
    }
    peak = math.max(peak, rx!.levelDb);
    if (since.elapsedMilliseconds < 2000) return;
    since.reset();
    // The noise of the channel: falls at once, rises slowly.
    quiet = quiet == 0 || rx!.levelDb < quiet ? rx!.levelDb : quiet + 0.05 * (rx!.levelDb - quiet);
    out.send(['level', peak, quiet, decoders.fold<int>(0, (n, d) => n + d.nearly)]);
    peak = -120;
  }

  try {
    if (!path.startsWith('/dev/')) {
      final air = SimulatedAir(path)..open();
      transmit = (frame, carrier) => air.send(frame, carrier, hz);
      rx = FmReceiver(rate: simulatedRate, signed: false);
      final rnd = math.Random();
      // A tenth of a second of an empty channel, again and again: the pace of
      // a radio, whose samples never stop.
      final empty = SimulatedAir.samples(null, rnd, silent: kAudioRate ~/ 10);
      for (final _ in Iterable<int>.generate(1 << 40)) {
        if (stop) return;
        took(empty);
        for (final b in air.heard(hz, rnd)) {
          for (var at = 0; at < b.length; at += 65536) {
            took(Uint8List.sublistView(b, at, math.min(at + 65536, b.length)));
          }
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      return;
    }
    await _device(path, hz, gain, out, () => stop, (r) => rx = r, took);
  } catch (e) {
    out.send(['error', '$e']);
  } finally {
    ctl.close();
  }
}

Future<void> _device(String path, int hz, int gain, SendPort out, bool Function() stopped,
    void Function(FmReceiver) made, void Function(Uint8List) took) async {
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

    // A HackRF does not go below a million samples; a stick is asked for as
    // few as it can, because each one costs the processor.
    final rate = signed ? 1920000 : 960000;
    if (!tune(4, 0, rate) || !tune(5, 1, FmReceiver.tuneFor(hz, rate))) {
      out.send(['error', c.errno == _ebusy ? 'in use by another program' : 'does not take this frequency']);
      return;
    }
    clear();
    d.setUint32(0, 1, Endian.host);
    d.setUint32(4, 5, Endian.host);
    if (c.ioctl(fd, _gFreq, arg) == 0) {
      final got = d.getUint32(8, Endian.host);
      if ((got - FmReceiver.tuneFor(hz, rate)).abs() > 1000) {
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
    made(FmReceiver(rate: rate, signed: signed));
    pfd.ref
      ..fd = fd
      ..events = _pollin;
    var silent = 0;
    // The first read starts the radio.
    while (!stopped()) {
      final n = c.read(fd, buf, 65536);
      if (n > 0) {
        silent = 0;
        took(buf.asTypedList(n));
      } else if (n == 0 || c.errno != _eagain) {
        out.send(['error', c.errno == _ebusy ? 'in use by another program' : 'the radio was unplugged']);
        return;
      } else if (c.poll(pfd, 1, 500) == 0 && ++silent > 10) {
        out.send(['error', 'the radio sends nothing']);
        return;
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
