// Copyright 2024 Jacobo Tarrio Barreiro. All rights reserved.
// Copyright 2013 Google Inc. All rights reserved.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//
// Changed for XPRS: written again in Dart from webrtlsdr
// (github.com/jtarrio/webrtlsdr, src/rtlsdr), on blocking calls, for listening
// above 28.8 MHz only. The license is in third_party/webrtlsdr/LICENSE.

/// The sticks made for television that hear nearly everything: a RTL2832U, which
/// turns the signal into samples, behind a tuner (R820T, R860 or R828D).
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'usb_port_io.dart';
import 'usb_radio_io.dart';

class RtlStick extends UsbRadio {
  /// [label]: what it calls itself; one model is wired in its own way.
  RtlStick(this.port, this.label);
  final UsbPort port;
  final String label;
  static const int _xtal = 28800000, _if = 3570000;

  @override
  bool get signed => false;

  // ── the chip ────────────────────────────────────────────────────────

  void _reg(int block, int reg, int value, int length) => port.write(0, reg, block | 0x10,
      [for (var k = 0; k < length; k++) value >> 8 * k & 0xff]);

  void _usb(int reg, int value, int length) => _reg(0x100, reg, value, length);
  void _sys(int reg, int value) => _reg(0x200, reg, value, 1);

  void _demod(int page, int reg, int value, [int length = 1]) {
    port.write(0, reg << 8 | 0x20, page | 0x10, [for (var k = length - 1; k >= 0; k--) value >> 8 * k & 0xff]);
    // Reading it back is how it is known to have arrived.
    port.read(0, 0x0120, 0x0a, 8);
  }

  @override
  Future<void> open() async {
    _usb(0x2000, 0x09, 1);
    _usb(0x2158, 0x0200, 2);
    _usb(0x2148, 0x0210, 2);
    _sys(0x300b, 0x22);
    _sys(0x3000, 0xe8);
    _reset();
    _demod(1, 0x15, 0);
    for (var r = 0x16; r <= 0x1b; r++) {
      _demod(1, r, 0);
    }
    const filter = [
      0xca, 0xdc, 0xd7, 0xd8, 0xe0, 0xf2, 0x0e, 0x35, 0x06, 0x50, //
      0x9c, 0x0d, 0x71, 0x11, 0x14, 0x71, 0x74, 0x19, 0x41, 0xa5,
    ];
    for (final (k, v) in filter.indexed) {
      _demod(1, 0x1c + k, v);
    }
    _demod(0, 0x19, 0x05);
    _demod(1, 0x93, 0xf0);
    _demod(1, 0x94, 0x0f);
    _demod(1, 0x11, 0);
    _demod(1, 0x04, 0);
    _demod(0, 0x61, 0x60);
    _demod(0, 0x06, 0x80);
    _demod(1, 0xb1, 0x1b);
    _demod(0, 0x0d, 0x83);
    _i2c(true);
    for (final (at, big) in const [(0x34, false), (0x74, true)]) {
      try {
        if (_tunerRead(at, 1).first != 0x69) continue; // as it comes, its bits not turned round
        _at = at;
        _big = big;
        break;
      } on UsbFailed {
        continue; // nobody at that address
      }
    }
    _i2c(false);
    if (_at == 0) throw const UsbFailed('this stick has a tuner that is not known here');
    _v4 = _big && label.contains('Blog V4');
    await _openTuner();
    final m = -(_if * (1 << 22) ~/ _xtal);
    _demod(1, 0x19, m >> 16 & 0x3f);
    _demod(1, 0x1a, m >> 8 & 0xff);
    _demod(1, 0x1b, m & 0xff);
  }

  void _reset() {
    _demod(1, 0x01, 0x14);
    _demod(1, 0x01, 0x10);
  }

  /// The tuner listens to what it is told only while this is open: closed, it is
  /// not disturbed by it.
  void _i2c(bool open) => _demod(1, 0x01, open ? 0x18 : 0x10);

  @override
  void rate(int hz) {
    final ratio = (_xtal * (1 << 22) ~/ hz) & 0x0ffffffc;
    _demod(1, 0x9f, ratio >> 16 & 0xffff, 2);
    _demod(1, 0xa1, ratio & 0xffff, 2);
    _reset();
  }

  @override
  bool tune(int hz) {
    if (hz < 28800000 || hz > 1770000000) return false;
    _i2c(true);
    try {
      _bands(hz + _if);
      final ok = _pll(hz + _if);
      if (_big) _input(hz);
      return ok;
    } finally {
      _i2c(false);
    }
  }

  @override
  void gain(int percent) {
    // Steps of 2.3 and 1.2 dB, one of each in turn.
    final db = percent / 2, full = math.min(15, db ~/ 3.5);
    final half = full < 15 && db - 3.5 * full >= 2.3 ? 1 : 0;
    _i2c(true);
    _set(0x05, 0x10, 0x10);
    _set(0x07, 0x00, 0x10);
    // 26 dB behind them: with 16 the noise of the air drowns in that of the chip.
    _set(0x0c, 0x0b, 0x9f);
    _set(0x05, full + half, 0x0f);
    _set(0x07, full, 0x0f);
    _i2c(false);
  }

  @override
  void start() {
    _usb(0x2148, 0x0210, 2);
    _usb(0x2148, 0, 2);
  }

  @override
  void stop() {
    _i2c(true);
    // Everything in the tuner that takes current.
    for (final (r, v) in const [
      (0x06, 0xb1), (0x05, 0xb3), (0x07, 0x3a), (0x08, 0x40), (0x09, 0xc0), (0x0a, 0x3a), //
      (0x0c, 0x35), (0x0f, 0x68), (0x11, 0x03), (0x17, 0xf4), (0x19, 0x0c),
    ]) {
      _set(r, v, 0xff);
    }
    _i2c(false);
  }

  // ── the tuner ───────────────────────────────────────────────────────

  int _at = 0;
  bool _big = false, _v4 = false;
  int _path = -1;

  /// What registers 5 to 31 begin with, and what was written to them.
  static const List<int> _first = [
    0x83, 0x32, 0x75, 0xc0, 0x40, 0xd6, 0x6c, 0xf5, 0x63, 0x75, 0x68, 0x64, 0x83, 0x80, //
    0x00, 0x0f, 0x00, 0xc0, 0x30, 0x48, 0xcc, 0x60, 0x00, 0x54, 0xae, 0x4a, 0xc0,
  ];
  final Uint8List _regs = Uint8List.fromList(_first);

  Uint8List _tunerRead(int at, int length) {
    port.write(0, at, 0x610, const [0]);
    return Uint8List.sublistView(port.read(0, at, 0x600, math.max(8, length)), 0, length);
  }

  static int _turned(int b) {
    var out = 0;
    for (var k = 0; k < 8; k++) {
      out = out << 1 | (b >> k & 1);
    }
    return out;
  }

  Uint8List _state(int length) => Uint8List.fromList([for (final b in _tunerRead(_at, length)) _turned(b)]);

  void _send(int from, int length) {
    for (var k = 0; k < length; k += 7) {
      final n = math.min(7, length - k);
      port.write(0, _at, 0x610, [from + k, ..._regs.sublist(from + k - 5, from + k - 5 + n)]);
    }
  }

  void _keep(int reg, int value, int mask) => _regs[reg - 5] = _regs[reg - 5] & ~mask | value & mask;

  void _set(int reg, int value, int mask) {
    _keep(reg, value, mask);
    _send(reg, 1);
  }

  Future<void> _openTuner() async {
    _demod(1, 0xb1, 0x1a);
    _demod(0, 0x08, 0x4d);
    _demod(1, 0x15, 0x01);
    _i2c(true);
    _send(5, _regs.length);
    await Future<void>.delayed(const Duration(milliseconds: 5));
    _set(0x0c, 0x00, 0x0f);
    _set(0x13, 0x31, 0x3f);
    _set(0x1d, 0x00, 0x38);
    final cap = _calibrate();
    for (final (r, v, m) in [
      (0x0a, 0x10 | cap, 0x1f), (0x0b, 0x6b, 0xef), (0x07, 0x00, 0x80), (0x06, 0x10, 0x30), //
      (0x1e, 0x40, 0x60), (0x05, 0x00, 0x80), (0x1f, 0x00, 0x80), (0x0f, 0x00, 0x80),
      (0x19, 0x60, 0x60), (0x1d, 0xe5, 0xc7), (0x1c, 0x24, 0xf8), (0x0d, 0x53, 0xff),
      (0x0e, 0x75, 0xff), (0x05, 0x00, 0x60), (0x06, 0x00, 0x08), (0x11, 0x38, 0x08),
      (0x17, 0x30, 0x30), (0x0a, 0x40, 0x60), (0x1d, 0x00, 0x38), (0x1c, 0x00, 0x04),
      (0x06, 0x00, 0x40), (0x1a, 0x30, 0x30), (0x1d, 0x18, 0x38), (0x1c, 0x24, 0x04),
      (0x1e, 0x0d, 0x1f), (0x1a, 0x20, 0x30),
    ]) {
      _set(r, v, m);
    }
    _i2c(false);
  }

  /// The filter of each piece is a little different: it measures its own.
  int _calibrate() {
    var cap = 0;
    for (var k = 0; k < 2; k++) {
      _set(0x0b, 0x60, 0x60);
      _set(0x0f, 0x04, 0x04);
      _set(0x10, 0x00, 0x03);
      if (!_pll(56000000)) throw const UsbFailed('the tuner of this stick does not start');
      _set(0x0b, 0x10, 0x10);
      _set(0x0b, 0x00, 0x10);
      _set(0x0f, 0x00, 0x04);
      cap = _state(5)[4] & 0x0f;
      if (cap == 0x0f) cap = 0;
      if (cap == 0) break;
    }
    return cap;
  }

  /// From this many MHz: the open drain, the filter of the band, its two corners.
  static const List<(double, int, int, int)> _usual = [
    (0, 8, 0x02, 0xdf), (50, 8, 0x02, 0xbe), (55, 8, 0x02, 0x8b), (60, 8, 0x02, 0x7b), (65, 8, 0x02, 0x69), //
    (70, 8, 0x02, 0x58), (75, 0, 0x02, 0x44), (90, 0, 0x02, 0x34), (110, 0, 0x02, 0x24), (140, 0, 0x02, 0x14),
    (180, 0, 0x02, 0x13), (250, 0, 0x02, 0x11), (280, 0, 0x02, 0x00), (310, 0, 0x41, 0x00), (588, 0, 0x40, 0x00),
  ];
  static const List<(double, int, int, int)> _blogV4 = [
    (0, 0, 0x02, 0xdf), (2.2, 8, 0x02, 0xdf), (50, 8, 0x02, 0xbe), (55, 8, 0x02, 0x8b), (60, 8, 0x02, 0x7b), //
    (65, 8, 0x02, 0x69), (70, 8, 0x02, 0x58), (75, 8, 0x02, 0x44), (85, 0, 0x02, 0x44), (90, 0, 0x02, 0x34),
    (110, 0, 0x02, 0x24), (112, 8, 0x02, 0x24), (140, 8, 0x02, 0x14), (172, 0, 0x02, 0x14), (180, 0, 0x02, 0x13),
    (242, 8, 0x02, 0x13), (250, 8, 0x02, 0x11), (280, 8, 0x02, 0x00), (310, 8, 0x41, 0x00), (588, 8, 0x40, 0x00),
  ];

  void _bands(int hz) {
    final b = (_v4 ? _blogV4 : _usual).lastWhere((b) => b.$1 <= hz / 1e6);
    _set(0x17, b.$2, 0x08);
    _set(0x1a, b.$3, 0xc3);
    _set(0x1b, b.$4, 0xff);
    _set(0x10, 0x00, 0x0b);
    _set(0x08, 0x00, 0x3f);
    _set(0x09, 0x00, 0x3f);
  }

  /// Which of its inputs the antenna is on, for the tuner that has three.
  void _input(int hz) {
    final low = _v4 ? hz < 250000000 : hz <= 345000000;
    if (_path == (low ? 1 : 0)) return;
    _path = low ? 1 : 0;
    if (_v4) _set(0x06, 0x00, 0x08);
    _set(0x05, low ? 0x60 : 0x00, 0x60);
    if (!_v4) return;
    // Its converter for short wave off.
    int sys(int r) => port.read(0, r, 0x200, 8).first;
    _sys(0x3004, sys(0x3004) & ~0x20);
    _sys(0x3003, sys(0x3003) | 0x20);
    _sys(0x3001, sys(0x3001) | 0x20);
  }

  bool _pll(int hz) {
    _set(0x10, 0x00, 0x10);
    _set(0x1a, 0x00, 0x0c);
    _set(0x12, 0x80, 0xe0);
    var div = (math.log(1770000000 / hz) / math.ln2).floor().clamp(0, 6);
    final mix = 1 << div + 1;
    final fine = _state(5)[4] >> 4 & 3, usual = _big ? 1 : 2;
    if (fine > usual) {
      div = math.max(0, div - 1);
    } else if (fine < usual) {
      div = math.min(6, div + 1);
    }
    final vco = hz * mix, whole = vco ~/ (2 * _xtal), rest = vco % (2 * _xtal);
    if (whole > 63) return false;
    final sdm = math.min(65535, 32768 * rest ~/ _xtal);
    _keep(0x10, div << 5, 0xe0);
    _keep(0x12, rest == 0 ? 8 : 0, 0x08);
    _keep(0x14, (whole - 13) ~/ 4 + ((whole - 13) % 4 << 6), 0xff);
    _keep(0x15, sdm & 0xff, 0xff);
    _keep(0x16, sdm >> 8, 0xff);
    _send(0x10, 7);
    var locked = false;
    for (var k = 0; k < 2 && !locked; k++) {
      // Each question takes it about a millisecond: no wait is needed between them.
      for (var n = 0; n < 40 && !locked; n++) {
        locked = _state(3)[2] & 0x40 != 0;
      }
      if (!locked) _set(0x12, 0x60, 0xe0);
    }
    _set(0x1a, 0x08, 0x08);
    return locked;
  }
}
