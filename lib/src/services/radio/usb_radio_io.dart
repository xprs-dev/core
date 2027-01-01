/// The radios this program can drive itself, where the system has no driver for
/// them (every phone). They listen: there is no word here that makes one send.
library;

import 'dart:typed_data';

import 'radio_types.dart';
import 'rtl_stick_io.dart';
import 'usb_port_io.dart';

/// The driver of the device [vendor]:[product], one of [kUsbRadioNames].
UsbRadio? usbRadio(int vendor, int product, UsbPort port, String label) => switch (kUsbRadioNames[vendor << 16 | product]) {
      'RTL-SDR' => RtlStick(port, label),
      'HackRF One' => HackRf(port, label),
      _ => null,
    };

abstract class UsbRadio {
  /// Samples are signed bytes, and not unsigned ones.
  bool get signed;

  /// Where its samples come from.
  int get endpoint => 0x81;

  Future<void> open();
  void rate(int hz);

  /// False when it does not reach [hz].
  bool tune(int hz);

  /// 0 to 100.
  void gain(int percent);
  void start();
  void stop();
}

/// HackRF One. The requests are those of its firmware (`hackrf_usb`).
class HackRf extends UsbRadio {
  HackRf(this.port, String label);
  final UsbPort port;
  static const int _mode = 1, _rate = 6, _filter = 7, _freq = 16, _amp = 17, _lna = 19, _vga = 20, _power = 23;
  static const int _off = 0, _receive = 1;

  @override
  bool get signed => true;

  static Uint8List _words(int a, int b) =>
      (ByteData(8)..setUint32(0, a, Endian.little)..setUint32(4, b, Endian.little)).buffer.asUint8List();

  @override
  Future<void> open() async {
    port
      ..write(_mode, _off, 0)
      // No current into the antenna, and its amplifier off: a strong sender
      // nearby could harm it.
      ..write(_power, 0, 0)
      ..write(_amp, 0, 0);
  }

  @override
  void rate(int hz) {
    port.write(_rate, 0, 0, _words(hz, 1));
    const narrow = 1750000;
    port.write(_filter, narrow & 0xffff, narrow >> 16);
  }

  @override
  bool tune(int hz) {
    if (hz < 1000000 || hz > 6000000000) return false;
    port.write(_freq, 0, 0, _words(hz ~/ 1000000, hz % 1000000));
    return true;
  }

  @override
  void gain(int percent) {
    port
      ..read(_lna, 0, (40 * percent / 100 / 8).round() * 8, 1)
      ..read(_vga, 0, (62 * percent / 100 / 2).round() * 2, 1);
  }

  @override
  void start() => port.write(_mode, _receive, 0);

  @override
  void stop() => port.write(_mode, _off, 0);
}
