import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/flash/esp_rom_loader.dart';
import 'package:xprs_core/src/services/flash/serial/serial_port.dart';

/// A C3 on its own USB running a firmware that is not reading its input:
/// every write is refused (Android's "short write") until the reset puts
/// the ROM loader there, which answers SYNC.
class RefusingUntilReset extends SerialPort {
  bool rts = false, inLoader = false, open_ = true;
  int refused = 0;
  final _rx = <int>[];

  @override
  Future<void> open(int baud) async {}
  @override
  Future<Uint8List> read(int max, int timeoutMs) async {
    final n = _rx.length < max ? _rx.length : max;
    final out = Uint8List.fromList(_rx.sublist(0, n));
    _rx.removeRange(0, n);
    return out;
  }

  @override
  Future<void> write(Uint8List data) async {
    if (!inLoader) {
      refused++;
      throw Exception('short write');
    }
    // The ROM's answer to SYNC: direction 1, op 8, value 0, status 0 0.
    if (data.length > 2 && data[2] == 0x08) {
      for (var i = 0; i < 8; i++) {
        _rx.addAll(EspRomLoader.slipEncode([0x01, 0x08, 0x04, 0x00, 0, 0, 0, 0, 0, 0, 0, 0]));
      }
    }
  }

  @override
  Future<void> setDtr(bool on) async {}
  @override
  Future<void> setRts(bool on) async {
    // Any reset sequence ends with RTS released after being asserted.
    if (rts && !on) inLoader = true;
    rts = on;
  }

  @override
  Future<void> setBaud(int baud) async {}
  @override
  Future<void> flushInput() async => _rx.clear();
  @override
  Future<void> close() async => open_ = false;
  @override
  bool get isOpen => open_;
}

void main() {
  test('a board that refuses the first write is reset, then synced', () async {
    final p = RefusingUntilReset();
    final log = <String>[];
    await EspRomLoader(p, nativeUsb: true, log: log.add).connect();
    expect(p.inLoader, isTrue);
    expect(p.refused, greaterThan(0));
    expect(log.join('\n'), contains('took nothing as it was'));
  });

  test('a cancel during the first write still stops', () async {
    final p = RefusingUntilReset();
    await expectLater(EspRomLoader(p, nativeUsb: true, cancelled: () => true).connect(),
        throwsA(isA<EspCancelled>()));
  });
}
