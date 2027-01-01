/// A USB device spoken to directly, without a driver of the system: the calls
/// Linux has for that (`usbdevice_fs.h`), and Android, which is Linux too. The
/// device is a file that is open already: on Android the system opens it once the
/// person allowed it (UsbRadio.kt) and hands over its number; on a computer it is
/// `/dev/bus/usb/003/029`.
///
/// Every call blocks. Used on the worker isolate of a radio alone.
library;

import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

final class _Control extends Struct {
  @Uint8()
  external int type;
  @Uint8()
  external int request;
  @Uint16()
  external int value;
  @Uint16()
  external int index;
  @Uint16()
  external int length;
  @Uint32()
  external int timeout;
  external Pointer<Uint8> data;
}

final class _Urb extends Struct {
  @Uint8()
  external int type;
  @Uint8()
  external int endpoint;
  @Int32()
  external int status;
  @Uint32()
  external int flags;
  external Pointer<Uint8> buffer;
  @Int32()
  external int length;
  @Int32()
  external int actual;
  @Int32()
  external int startFrame;
  @Int32()
  external int packets;
  @Int32()
  external int errors;
  @Uint32()
  external int signal;
  external Pointer<Void> context;
}

final class _Nested extends Struct {
  @Int32()
  external int interface;
  @Int32()
  external int code;
  external Pointer<Void> data;
}

final class _Poll extends Struct {
  @Int32()
  external int fd;
  @Int16()
  external int events;
  @Int16()
  external int revents;
}

class UsbFailed implements Exception {
  const UsbFailed(this.why);
  final String why;
  @override
  String toString() => why;
}

class UsbPort {
  /// [fd]: the open device. [owned]: closed with this port.
  UsbPort(this.fd, {this.owned = false});

  factory UsbPort.open(String path) {
    final name = path.toNativeUtf8();
    try {
      final fd = _open(name, 2);
      if (fd < 0) throw const UsbFailed('no permission');
      return UsbPort(fd, owned: true);
    } finally {
      malloc.free(name);
    }
  }

  final int fd;
  final bool owned;

  static final DynamicLibrary _c = DynamicLibrary.process();
  static final _open = _c.lookupFunction<Int32 Function(Pointer<Utf8>, Int32), int Function(Pointer<Utf8>, int)>('open');
  static final _close = _c.lookupFunction<Int32 Function(Int32), int Function(int)>('close');
  static final _ioctl = _c.lookupFunction<Int32 Function(Int32, UnsignedLong, Pointer<Void>),
      int Function(int, int, Pointer<Void>)>('ioctl');
  static final _poll = _c.lookupFunction<Int32 Function(Pointer<_Poll>, UnsignedLong, Int32),
      int Function(Pointer<_Poll>, int, int)>('poll');

  static int _io(int dir, int nr, int size) => dir << 30 | size << 16 | 0x55 << 8 | nr;
  static final int _control = _io(3, 0, sizeOf<_Control>()),
      _submit = _io(2, 10, sizeOf<_Urb>()),
      _discard = _io(0, 11, 0),
      _reapNow = _io(1, 13, sizeOf<Pointer<Void>>()),
      _claim = _io(2, 15, 4),
      _release = _io(2, 16, 4),
      _other = _io(3, 18, sizeOf<_Nested>()),
      _disconnect = _io(0, 22, 0),
      _connect = _io(0, 23, 0);

  final Pointer<Uint8> _small = calloc<Uint8>(256);
  final Pointer<_Control> _ctl = calloc<_Control>();
  final Pointer<_Poll> _pfd = calloc<_Poll>();
  final Pointer<Pointer<_Urb>> _done = calloc<Pointer<_Urb>>();
  final List<Pointer<_Urb>> _urbs = [];
  bool _tookOver = false, _claimed = false;

  int _transfer(int type, int request, int value, int index, int length) {
    _ctl.ref
      ..type = type
      ..request = request
      ..value = value
      ..index = index
      ..length = length
      ..timeout = 1000
      ..data = _small;
    return _ioctl(fd, _control, _ctl.cast());
  }

  /// Tells the device something; tried again when it was busy.
  void write(int request, int value, int index, [List<int> data = const []]) {
    _small.asTypedList(256).setAll(0, data);
    for (var k = 0; k < 4; k++) {
      if (_transfer(0x40, request, value, index, data.length) >= 0) return;
    }
    throw const UsbFailed('the radio does not answer');
  }

  Uint8List read(int request, int value, int index, int length) {
    for (var k = 0; k < 4; k++) {
      final n = _transfer(0xC0, request, value, index, length);
      if (n >= 0) return Uint8List.fromList(_small.asTypedList(length));
    }
    throw const UsbFailed('the radio does not answer');
  }

  void claim() {
    _tookOver = _ask(_disconnect);
    _small.cast<Uint32>().value = 0;
    if (_ioctl(fd, _claim, _small.cast()) < 0) throw const UsbFailed('in use by another program');
    _claimed = true;
  }

  /// A driver of the system may have it: asked to let go, and later to come back.
  bool _ask(int code) {
    final n = _small.cast<_Nested>();
    n.ref
      ..interface = 0
      ..code = code
      ..data = nullptr;
    return _ioctl(fd, _other, n.cast()) >= 0;
  }

  /// Keeps [count] reads of [size] bytes waiting at [endpoint], so that nothing is
  /// lost between two of them.
  void listen(int endpoint, {int count = 24, int size = 32768}) {
    for (var k = 0; k < count; k++) {
      final u = calloc<_Urb>();
      u.ref
        ..type = 3
        ..endpoint = endpoint
        ..buffer = malloc<Uint8>(size)
        ..length = size;
      _urbs.add(u);
      if (_ioctl(fd, _submit, u.cast()) < 0) {
        _urbs.removeLast();
        malloc.free(u.ref.buffer);
        calloc.free(u);
        if (_urbs.length < 4) throw const UsbFailed('the radio sends nothing');
        return;
      }
    }
  }

  /// What came in next: given to [take], valid only during the call. False when
  /// nothing came within [ms]. Throws when the device is gone.
  bool next(void Function(Uint8List b) take, {int ms = 500}) {
    _pfd.ref
      ..fd = fd
      ..events = 4
      ..revents = 0;
    if (_poll(_pfd, 1, ms) == 0) return false;
    if (_ioctl(fd, _reapNow, _done.cast()) < 0) {
      if (_pfd.ref.revents & 0x18 != 0) throw const UsbFailed('the radio was unplugged');
      return false;
    }
    final u = _done.value, status = u.ref.status;
    if (status == -19 || status == -108 || status == -71) throw const UsbFailed('the radio was unplugged');
    if (u.ref.actual > 0) take(u.ref.buffer.asTypedList(u.ref.actual));
    u.ref
      ..status = 0
      ..actual = 0;
    if (_ioctl(fd, _submit, u.cast()) < 0) throw const UsbFailed('the radio was unplugged');
    return true;
  }

  void close() {
    for (final u in _urbs) {
      _ioctl(fd, _discard, u.cast());
    }
    // The system writes into these until it has given each back.
    var left = _urbs.length;
    for (var quiet = 0; left > 0 && quiet < 5;) {
      _pfd.ref
        ..fd = fd
        ..events = 4;
      _poll(_pfd, 1, 100);
      _ioctl(fd, _reapNow, _done.cast()) >= 0 ? left-- : quiet++;
    }
    if (_claimed) {
      _small.cast<Uint32>().value = 0;
      _ioctl(fd, _release, _small.cast());
    }
    if (_tookOver) _ask(_connect);
    if (owned) _close(fd);
    // One never given back may still be written to: then its memory stays.
    if (left == 0) {
      for (final u in _urbs) {
        malloc.free(u.ref.buffer);
        calloc.free(u);
      }
    }
    _urbs.clear();
    calloc
      ..free(_small)
      ..free(_ctl)
      ..free(_pfd)
      ..free(_done);
  }
}
