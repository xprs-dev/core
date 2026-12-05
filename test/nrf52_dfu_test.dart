// The Adafruit nRF52 bootloader's serial DFU framing (nrf52_dfu.dart),
// checked against nrfutil's definitions: the CRC is CCITT with init 0xFFFF
// (check value 0x29B1 for "123456789"), the HCI header's checksum makes the
// four bytes sum to zero, SLIP escapes C0 and DB, and the packets carry
// their type as a little-endian u32.
import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/flash/nrf52_dfu.dart';
import 'package:xprs_core/src/services/flash/serial/serial_port.dart';

class FakeBootloader extends SerialPort {
  final writes = <Uint8List>[];
  final _rx = <int>[];
  int seqSeen = 0;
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
    writes.add(data);
    final body = slipUnescape(data.sublist(1, data.length - 1));
    seqSeen = body[0] & 0x07;
    // Ack: a header-only packet whose ack number is the next sequence.
    final ack = ((seqSeen + 1) % 8) << 3;
    _rx.addAll([0xC0, ack, 0, 0, (-(ack) & 0xFF), 0xC0]);
  }

  @override
  Future<void> setDtr(bool on) async {}
  @override
  Future<void> setRts(bool on) async {}
  @override
  Future<void> setBaud(int baud) async {}
  @override
  Future<void> flushInput() async {}
  @override
  Future<void> close() async {}
  @override
  bool get isOpen => true;
}

void main() {
  test('CRC-16 is nrfutil\'s (CCITT, init 0xFFFF)', () {
    expect(nrfCrc16(ascii.encode('123456789')), 0x29B1);
  });

  test('SLIP escapes and back', () {
    final raw = [1, 0xC0, 2, 0xDB, 3];
    expect(slipEscape(raw), [1, 0xDB, 0xDC, 2, 0xDB, 0xDD, 3]);
    expect(slipUnescape(slipEscape(raw)), raw);
  });

  test('the HCI header: sequence, ack, flags, length, checksum', () {
    final h = nrfHciHeader(1, 20);
    expect(h[0], 1 | (2 << 3) | (1 << 6) | (1 << 7));
    expect(h[1], 14 | ((20 & 0xF) << 4));
    expect(h[2], (20 & 0xFF0) >> 4);
    expect((h[0] + h[1] + h[2] + h[3]) & 0xFF, 0);
    final f = nrfHciFrame(1, [0xC0]);
    expect(f.first, 0xC0);
    expect(f.last, 0xC0);
    expect(f.sublist(1, f.length - 1).contains(0xC0), isFalse);
  });

  test('DFU packets', () {
    expect(nrfStartPayload(0x1234), [3, 0, 0, 0, 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x34, 0x12, 0, 0]);
    expect(nrfInitPayload([9, 9]), [1, 0, 0, 0, 9, 9, 0, 0]);
    expect(nrfDataPayload([7]), [4, 0, 0, 0, 7]);
    expect(nrfStopPayload(), [5, 0, 0, 0]);
    expect(nrfAckOf([0xC0, 2 << 3, 0, 0, 0, 0xC0]), 2);
    expect(isNrf52UsbVendor(0x239A), isTrue);
    expect(isNrf52UsbVendor(0x2886), isTrue);
    expect(isNrf52UsbVendor(0x303A), isFalse);
  });

  test('a package from its zip, and a whole session against a fake bootloader', () async {
    final bin = Uint8List.fromList(List<int>.generate(1500, (i) => i & 0xFF));
    final dat = Uint8List.fromList([1, 2, 3, 4]);
    final a = Archive()
      ..addFile(ArchiveFile('manifest.json', 0,
          utf8.encode('{"manifest":{"application":{"bin_file":"app.bin","dat_file":"app.dat"}}}')))
      ..addFile(ArchiveFile('app.bin', bin.length, bin))
      ..addFile(ArchiveFile('app.dat', dat.length, dat));
    final zip = ZipEncoder().encode(a)!;
    final pkg = Nrf52Package.fromZip(zip)!;
    expect(pkg.bin, bin);
    expect(pkg.dat, dat);
    expect(Nrf52Package.fromZip([1, 2, 3]), isNull);

    final port = FakeBootloader();
    var last = 0;
    await Nrf52Dfu(port, delay: (_) async {}).run(pkg, onProgress: (d, t) => last = d);
    // START, INIT, three DATA (512+512+476), STOP.
    expect(port.writes.length, 6);
    expect(last, 1500);
    int typeOf(Uint8List w) {
      final b = slipUnescape(w.sublist(1, w.length - 1));
      return b[4];
    }
    expect(port.writes.map(typeOf).toList(), [3, 1, 4, 4, 4, 5]);
    // Sequence numbers run 1, 2, 3...
    expect(slipUnescape(port.writes[2].sublist(1))[0] & 7, 3);
  });
}
