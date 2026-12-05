/// The Adafruit nRF52 bootloader's serial DFU, for an nRF52 board on a cable
/// (SenseCAP P1-Pro, SenseCAP T1000-E; `firmware/docs/update-carriers.md`
/// section 2.8).
///
/// The bootloader speaks the legacy Nordic `nrfutil` protocol over SLIP at
/// 115200: every frame is an HCI packet (4-byte header with sequence and ack
/// numbers, payload, CRC-16), and the payload is a DFU packet: START (mode
/// and image sizes, then the bootloader erases), INIT (the `.dat` from the
/// package), DATA (the image in 512-byte pieces), STOP (validate and
/// activate). This mirrors `adafruit-nrfutil`'s `dfu_transport_serial.py`
/// byte for byte; the bootloader answers each packet with an ack whose
/// number is the next sequence.
///
/// The pure half (framing, CRC, packets, the package) is here, tested
/// against the reference vectors; [Nrf52Dfu.run] drives a [SerialPort].
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';

import 'serial/serial_port.dart';

/// Adafruit and Seeed: the USB vendors of the nRF52 boards XPRS runs on.
/// Their ports are never probed with the ESP32 ROM protocol.
const Set<int> kNrf52UsbVendors = {0x239A, 0x2886};

bool isNrf52UsbVendor(int vid) => kNrf52UsbVendors.contains(vid);

/// CRC-16 as nrfutil computes it (CCITT, polynomial 0x1021, init 0xFFFF).
int nrfCrc16(List<int> data, {int crc = 0xFFFF}) {
  for (final b in data) {
    crc = ((crc >> 8) & 0x00FF) | ((crc << 8) & 0xFF00);
    crc ^= b & 0xFF;
    crc ^= (crc & 0x00FF) >> 4;
    crc ^= (crc << 8) << 4;
    crc ^= ((crc & 0x00FF) << 4) << 1;
    crc &= 0xFFFF;
  }
  return crc & 0xFFFF;
}

/// SLIP escapes (RFC 1055 bytes): 0xC0 -> DB DC, 0xDB -> DB DD.
List<int> slipEscape(List<int> data) {
  final out = <int>[];
  for (final b in data) {
    if (b == 0xC0) {
      out..add(0xDB)..add(0xDC);
    } else if (b == 0xDB) {
      out..add(0xDB)..add(0xDD);
    } else {
      out.add(b);
    }
  }
  return out;
}

List<int> slipUnescape(List<int> data) {
  final out = <int>[];
  for (var i = 0; i < data.length; i++) {
    if (data[i] == 0xDB && i + 1 < data.length) {
      out.add(data[i + 1] == 0xDC ? 0xC0 : 0xDB);
      i++;
    } else {
      out.add(data[i]);
    }
  }
  return out;
}

const int nrfDfuInit = 1;
const int nrfDfuStart = 3;
const int nrfDfuData = 4;
const int nrfDfuStop = 5;
const int nrfModeApplication = 4;
const int nrfDfuPacketMax = 512;

/// The 4-byte HCI header (`slip_parts_to_four_bytes`).
List<int> nrfHciHeader(int seq, int length,
    {int dip = 1, int reliable = 1, int type = 14}) {
  final b0 = (seq | (((seq + 1) % 8) << 3) | (dip << 6) | (reliable << 7)) & 0xFF;
  final b1 = (type | ((length & 0x000F) << 4)) & 0xFF;
  final b2 = ((length & 0x0FF0) >> 4) & 0xFF;
  final b3 = ((~(b0 + b1 + b2)) + 1) & 0xFF;
  return [b0, b1, b2, b3];
}

/// One framed HCI packet: C0, escaped(header + payload + crc16 LE), C0.
Uint8List nrfHciFrame(int seq, List<int> payload) {
  final body = <int>[...nrfHciHeader(seq, payload.length), ...payload];
  final crc = nrfCrc16(body);
  body..add(crc & 0xFF)..add((crc >> 8) & 0xFF);
  return Uint8List.fromList([0xC0, ...slipEscape(body), 0xC0]);
}

List<int> _u32(int v) =>
    [v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF, (v >> 24) & 0xFF];

List<int> nrfStartPayload(int appSize,
        {int mode = nrfModeApplication, int sdSize = 0, int blSize = 0}) =>
    [..._u32(nrfDfuStart), ..._u32(mode), ..._u32(sdSize), ..._u32(blSize), ..._u32(appSize)];

List<int> nrfInitPayload(List<int> dat) => [..._u32(nrfDfuInit), ...dat, 0x00, 0x00];

List<int> nrfDataPayload(List<int> piece) => [..._u32(nrfDfuData), ...piece];

List<int> nrfStopPayload() => _u32(nrfDfuStop);

/// The ack number in a bootloader answer frame (with or without the C0s).
int? nrfAckOf(List<int> frame) {
  final raw = frame.where((b) => b != 0xC0).toList();
  if (raw.isEmpty) return null;
  final d = slipUnescape(raw);
  return (d[0] >> 3) & 0x07;
}

/// An `adafruit-nrfutil dfu genpkg` package: the application image and its
/// init packet.
class Nrf52Package {
  final Uint8List bin;
  final Uint8List dat;
  const Nrf52Package(this.bin, this.dat);

  static Nrf52Package? fromZip(List<int> zipBytes) {
    final Archive a;
    try {
      a = ZipDecoder().decodeBytes(zipBytes);
    } catch (_) {
      return null;
    }
    ArchiveFile? named(String n) {
      for (final f in a.files) {
        if (f.name == n || f.name.endsWith('/$n')) return f;
      }
      return null;
    }

    final man = named('manifest.json');
    if (man == null) return null;
    final Map<String, dynamic> m;
    try {
      m = jsonDecode(utf8.decode(man.content as List<int>)) as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
    final app = (m['manifest'] as Map?)?['application'] as Map?;
    if (app == null) return null;
    final bin = named('${app['bin_file']}');
    final dat = named('${app['dat_file']}');
    if (bin == null || dat == null) return null;
    return Nrf52Package(Uint8List.fromList(bin.content as List<int>),
        Uint8List.fromList(dat.content as List<int>));
  }
}

/// Erase and write times the bootloader needs (adafruit-nrfutil's figures).
class Nrf52Timing {
  static const pageSize = 4096;
  static const pageEraseMs = 90;
  static const pageWriteMs = 103; // 1024 words at 100 us

  static int eraseWaitMs(int size) {
    final t = ((size ~/ pageSize) + 1) * pageEraseMs;
    return t < 500 ? 500 : t;
  }
}

class Nrf52DfuException implements Exception {
  final String message;
  const Nrf52DfuException(this.message);
  @override
  String toString() => message;
}

/// One DFU session on an open bootloader port.
class Nrf52Dfu {
  Nrf52Dfu(this.port, {this.delay = _realDelay});
  final SerialPort port;
  final Future<void> Function(int ms) delay;
  int _seq = 0;

  static Future<void> _realDelay(int ms) =>
      Future<void>.delayed(Duration(milliseconds: ms));

  /// The 1200-baud touch: opening the application's CDC port at 1200 baud
  /// and closing it makes the Adafruit core reset into its bootloader, which
  /// comes back as a new port. [port] must be closed.
  static Future<void> touch1200(SerialPort port) async {
    await port.open(1200);
    try {
      await port.setDtr(false);
    } catch (_) {}
    await port.close();
  }

  Future<void> _send(List<int> payload) async {
    _seq = (_seq + 1) % 8;
    final frame = nrfHciFrame(_seq, payload);
    for (var attempt = 0; attempt < 4; attempt++) {
      await port.write(frame);
      final ack = await _readAck(1000);
      if (ack != null) return;
    }
    throw const Nrf52DfuException('the bootloader stopped answering');
  }

  Future<int?> _readAck(int timeoutMs) async {
    final buf = <int>[];
    final until = DateTime.now().millisecondsSinceEpoch + timeoutMs;
    var started = false;
    while (DateTime.now().millisecondsSinceEpoch < until) {
      final got = await port.read(64, 200);
      for (final b in got) {
        if (b == 0xC0) {
          if (started && buf.isNotEmpty) return nrfAckOf(buf);
          started = true;
          buf.clear();
        } else if (started) {
          buf.add(b);
        }
      }
    }
    return null;
  }

  /// Write [pkg]; [onProgress] gets bytes written of the image.
  Future<void> run(Nrf52Package pkg, {void Function(int done, int total)? onProgress}) async {
    final size = pkg.bin.length;
    await _send(nrfStartPayload(size));
    await delay(Nrf52Timing.eraseWaitMs(size));
    await _send(nrfInitPayload(pkg.dat));
    var count = 0;
    for (var off = 0; off < size; off += nrfDfuPacketMax) {
      final end = off + nrfDfuPacketMax > size ? size : off + nrfDfuPacketMax;
      await _send(nrfDataPayload(pkg.bin.sublist(off, end)));
      count++;
      // A 4 KB page is 8 packets: give the flash its write time.
      if (count % 8 == 0) await delay(Nrf52Timing.pageWriteMs);
      onProgress?.call(end, size);
    }
    await delay(Nrf52Timing.pageWriteMs);
    await _send(nrfStopPayload());
  }
}
