/// Linux serial over libc termios, through dart:ffi. No library beyond
/// libc, which is always there.
///
/// Ported from geogram's `native_serial_linux.dart`, trimmed to what the ROM
/// loader uses. Every call here blocks the isolate it runs on (`poll`, `read`,
/// `write`), which is why FlashService runs the whole Linux session on a
/// worker isolate (docs/performance.md: nothing blocking on the UI isolate).
/// Reached only from flash_service_io.dart, never from the web build.
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'serial_port.dart';

// fcntl.h
const _oRdwr = 0x0002;
const _oNoctty = 0x0100;
const _oNonblock = 0x0800;

// termios.h (Linux, glibc)
const _tcsanow = 0;
const _tcioflush = 2;
const _csize = 0x0030;
const _cs8 = 0x0030;
const _cstopb = 0x0040;
const _cread = 0x0080;
const _parenb = 0x0100;
const _parodd = 0x0200;
const _clocal = 0x0800;
const _crtscts = 0x80000000;
const _vtime = 5;
const _vmin = 6;

// ioctl modem lines
const _tiocmbis = 0x5416;
const _tiocmbic = 0x5417;
const _tiocoutq = 0x5411; // bytes still waiting to leave
const _tiocmDtr = 0x002;
const _tiocmRts = 0x004;

const _pollin = 0x0001;

/// Bxxx constants (asm-generic/termbits.h).
const Map<int, int> _baudCodes = {
  // 1200 is not a rate anybody talks at here: it is the Adafruit nRF52
  // bootloader's touch (Nrf52Dfu.touch1200). Without it the port opened at
  // 115200 instead, and the P1-Pro never entered its bootloader (2026-12-05).
  1200: 0x0009,
  2400: 0x000B,
  4800: 0x000C,
  9600: 0x000D,
  19200: 0x000E,
  38400: 0x000F,
  57600: 0x1001,
  115200: 0x1002,
  230400: 0x1003,
  460800: 0x1004,
  500000: 0x1005,
  921600: 0x1007,
  1000000: 0x1008,
  1500000: 0x100A,
  2000000: 0x100B,
};

/// glibc's struct termios (NCCS = 32). Field names are the C ones on
/// purpose, so the layout reads against `<termios.h>` line by line.
// ignore_for_file: non_constant_identifier_names
final class _Termios extends Struct {
  @Uint32()
  external int c_iflag;
  @Uint32()
  external int c_oflag;
  @Uint32()
  external int c_cflag;
  @Uint32()
  external int c_lflag;
  @Uint8()
  external int c_line;
  @Array(32)
  external Array<Uint8> c_cc;
  @Uint32()
  external int c_ispeed;
  @Uint32()
  external int c_ospeed;
}

final class _PollFd extends Struct {
  @Int32()
  external int fd;
  @Int16()
  external int events;
  @Int16()
  external int revents;
}

typedef _OpenN = Int32 Function(Pointer<Utf8>, Int32);
typedef _OpenD = int Function(Pointer<Utf8>, int);
typedef _CloseN = Int32 Function(Int32);
typedef _CloseD = int Function(int);
typedef _ReadN = IntPtr Function(Int32, Pointer<Uint8>, IntPtr);
typedef _ReadD = int Function(int, Pointer<Uint8>, int);
typedef _WriteN = IntPtr Function(Int32, Pointer<Uint8>, IntPtr);
typedef _WriteD = int Function(int, Pointer<Uint8>, int);
typedef _TcgetattrN = Int32 Function(Int32, Pointer<_Termios>);
typedef _TcgetattrD = int Function(int, Pointer<_Termios>);
typedef _TcsetattrN = Int32 Function(Int32, Int32, Pointer<_Termios>);
typedef _TcsetattrD = int Function(int, int, Pointer<_Termios>);
typedef _TcflushN = Int32 Function(Int32, Int32);
typedef _TcflushD = int Function(int, int);
typedef _CfsetspeedN = Int32 Function(Pointer<_Termios>, Uint32);
typedef _CfsetspeedD = int Function(Pointer<_Termios>, int);
typedef _IoctlN = Int32 Function(Int32, Uint64, Pointer<Int32>);
typedef _IoctlD = int Function(int, int, Pointer<Int32>);
typedef _PollN = Int32 Function(Pointer<_PollFd>, Uint64, Int32);
typedef _PollD = int Function(Pointer<_PollFd>, int, int);

class _Libc {
  static _Libc? _one;
  static _Libc get instance => _one ??= _Libc._();

  late final DynamicLibrary _lib;
  late final _OpenD open;
  late final _CloseD close;
  late final _ReadD read;
  late final _WriteD write;
  late final _TcgetattrD tcgetattr;
  late final _TcsetattrD tcsetattr;
  late final _TcflushD tcflush;
  late final _CfsetspeedD cfsetispeed;
  late final _CfsetspeedD cfsetospeed;
  late final _IoctlD ioctl;
  late final _PollD poll;
  late final Pointer<Int32> Function() errnoLocation;

  /// The errno of the last call that failed on this thread.
  int get errno => errnoLocation().value;

  _Libc._() {
    _lib = DynamicLibrary.process();
    open = _lib.lookupFunction<_OpenN, _OpenD>('open');
    errnoLocation =
        _lib.lookupFunction<Pointer<Int32> Function(), Pointer<Int32> Function()>('__errno_location');
    close = _lib.lookupFunction<_CloseN, _CloseD>('close');
    read = _lib.lookupFunction<_ReadN, _ReadD>('read');
    write = _lib.lookupFunction<_WriteN, _WriteD>('write');
    tcgetattr = _lib.lookupFunction<_TcgetattrN, _TcgetattrD>('tcgetattr');
    tcsetattr = _lib.lookupFunction<_TcsetattrN, _TcsetattrD>('tcsetattr');
    tcflush = _lib.lookupFunction<_TcflushN, _TcflushD>('tcflush');
    cfsetispeed = _lib.lookupFunction<_CfsetspeedN, _CfsetspeedD>('cfsetispeed');
    cfsetospeed = _lib.lookupFunction<_CfsetspeedN, _CfsetspeedD>('cfsetospeed');
    ioctl = _lib.lookupFunction<_IoctlN, _IoctlD>('ioctl');
    poll = _lib.lookupFunction<_PollN, _PollD>('poll');
  }
}

/// The USB serial devices sysfs knows: `ttyACM*` (CDC, every native-USB
/// Espressif board) and `ttyUSB*` (CP210x, CH34x, FTDI bridges).
List<SerialDevice> linuxListDevices() {
  final out = <SerialDevice>[];
  final tty = Directory('/sys/class/tty');
  if (!tty.existsSync()) return out;
  final names = tty
      .listSync()
      .map((e) => e.path.split('/').last)
      .where((n) => n.startsWith('ttyACM') || n.startsWith('ttyUSB'))
      .toList()
    ..sort();
  for (final name in names) {
    final sys = '/sys/class/tty/$name';
    var vid = 0, pid = 0;
    var product = '', manufacturer = '', serial = '';
    // The USB device directory sits one or two levels above the interface.
    for (final base in ['$sys/device/..', '$sys/device/../..']) {
      final v = File('$base/idVendor');
      if (!v.existsSync()) continue;
      String readOr(String f) {
        try {
          return File('$base/$f').readAsStringSync().trim();
        } catch (_) {
          return '';
        }
      }

      vid = int.tryParse(readOr('idVendor'), radix: 16) ?? 0;
      pid = int.tryParse(readOr('idProduct'), radix: 16) ?? 0;
      product = readOr('product');
      manufacturer = readOr('manufacturer');
      serial = readOr('serial');
      break;
    }
    final port = '/dev/$name';
    var permitted = true;
    try {
      // A member of dialout can open it; anyone else sees it and cannot.
      // writeOnly, not append: Dart seeks to the end of an append-mode file
      // and a tty cannot seek. O_TRUNC is nothing on a character device.
      final f = File(port).openSync(mode: FileMode.writeOnly);
      f.closeSync();
    } catch (_) {
      permitted = false;
    }
    out.add(SerialDevice(
      id: port,
      port: port,
      product: product,
      manufacturer: manufacturer,
      serial: serial,
      vid: vid,
      pid: pid,
      permitted: permitted,
    ));
  }
  return out;
}

class LinuxSerialPort implements SerialPort {
  final String path;
  int _fd = -1;
  int _baud = 115200;
  final _c = _Libc.instance;

  LinuxSerialPort(this.path);

  @override
  bool get isOpen => _fd >= 0;

  @override
  Future<void> open(int baud) async {
    if (_fd >= 0) await close();
    final p = path.toNativeUtf8();
    try {
      final fd = _c.open(p, _oRdwr | _oNoctty | _oNonblock);
      if (fd < 0) throw SerialException('cannot open $path (errno ${_c.errno})');
      _fd = fd;
      if (!_configure(baud)) {
        _c.close(fd);
        _fd = -1;
        throw SerialException('cannot configure $path');
      }
    } finally {
      calloc.free(p);
    }
  }

  bool _configure(int baud) {
    final t = calloc<_Termios>();
    try {
      if (_c.tcgetattr(_fd, t) != 0) return false;
      final r = t.ref;
      r.c_iflag = 0; // raw: no CR/NL mapping, no XON/XOFF
      r.c_oflag = 0;
      r.c_lflag = 0; // no canonical mode, no echo, no signals
      r.c_cflag &= ~(_csize | _parenb | _parodd | _cstopb | _crtscts);
      r.c_cflag |= _cs8 | _cread | _clocal;
      r.c_cc[_vmin] = 0;
      r.c_cc[_vtime] = 0;
      final code = _baudCodes[baud] ?? _baudCodes[115200]!;
      _baud = _baudCodes.containsKey(baud) ? baud : 115200;
      _c.cfsetispeed(t, code);
      _c.cfsetospeed(t, code);
      if (_c.tcsetattr(_fd, _tcsanow, t) != 0) return false;
      _c.tcflush(_fd, _tcioflush);
      return true;
    } finally {
      calloc.free(t);
    }
  }

  @override
  Future<Uint8List> read(int max, int timeoutMs) async {
    if (_fd < 0) throw const SerialException('port closed');
    final pfd = calloc<_PollFd>();
    final buf = calloc<Uint8>(max);
    try {
      pfd.ref.fd = _fd;
      pfd.ref.events = _pollin;
      pfd.ref.revents = 0;
      final n = _c.poll(pfd, 1, timeoutMs);
      if (n <= 0 || (pfd.ref.revents & _pollin) == 0) {
        // POLLERR/POLLHUP with no data: the device went away.
        if (n > 0 && (pfd.ref.revents & 0x18) != 0) {
          throw const SerialException('device unplugged');
        }
        return Uint8List(0);
      }
      final got = _c.read(_fd, buf, max);
      if (got < 0) throw const SerialException('read failed');
      if (got == 0) return Uint8List(0);
      return Uint8List.fromList(buf.asTypedList(got));
    } finally {
      calloc.free(buf);
      calloc.free(pfd);
    }
  }

  @override
  Future<void> write(Uint8List data) async {
    if (_fd < 0) throw const SerialException('port closed');
    final buf = calloc<Uint8>(data.length);
    try {
      buf.asTypedList(data.length).setAll(0, data);
      var off = 0;
      var spins = 0;
      while (off < data.length) {
        final n = _c.write(_fd, buf + off, data.length - off);
        if (n < 0) {
          // EAGAIN on a non-blocking fd: the USB pipe is full, give it a moment.
          if (++spins > 200) throw const SerialException('write stalled');
          await Future<void>.delayed(const Duration(milliseconds: 5));
          continue;
        }
        off += n;
      }
    } finally {
      calloc.free(buf);
    }
    await _drain(data.length);
  }

  /// Wait until the bytes have left, but not for ever. tcdrain had no
  /// limit: a native-USB board running its own firmware does not read the
  /// line, its pipe stays full, and the ROM loader's first SYNC frames sat
  /// 4 to 23 s each in tcdrain before the reset that wakes the ROM (an
  /// ESP32-S3 probe took 80 s on a Pi). What is still queued at the
  /// deadline is dropped by the next flushInput; the read that follows
  /// times out as it would for a silent board.
  Future<void> _drain(int bytes) async {
    // Twice the line time of these bytes, plus room for a USB frame or two.
    final deadline = DateTime.now().millisecondsSinceEpoch + 50 + bytes * 20000 ~/ _baud;
    final q = calloc<Int32>();
    try {
      while (_fd >= 0) {
        if (_c.ioctl(_fd, _tiocoutq, q) != 0 || q.value <= 0) return;
        if (DateTime.now().millisecondsSinceEpoch >= deadline) return;
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
    } finally {
      calloc.free(q);
    }
  }

  void _modem(int bit, bool on) {
    if (_fd < 0) return;
    final arg = calloc<Int32>();
    try {
      arg.value = bit;
      _c.ioctl(_fd, on ? _tiocmbis : _tiocmbic, arg);
    } finally {
      calloc.free(arg);
    }
  }

  @override
  Future<void> setDtr(bool on) async => _modem(_tiocmDtr, on);

  @override
  Future<void> setRts(bool on) async => _modem(_tiocmRts, on);

  @override
  Future<void> setBaud(int baud) async {
    if (_fd < 0) return;
    _configure(baud);
  }

  @override
  Future<void> flushInput() async {
    if (_fd >= 0) _c.tcflush(_fd, _tcioflush);
  }

  /// A local fd has no round trip to save: write and read are separate.
  @override
  Future<Uint8List?> transact(Uint8List data, int timeoutMs) async => null;
  @override
  Future<List<Uint8List>?> transactMany(List<Uint8List> frames, int timeoutMs) async => null;

  @override
  Future<void> close() async {
    if (_fd >= 0) {
      _c.close(_fd);
      _fd = -1;
    }
  }
}
