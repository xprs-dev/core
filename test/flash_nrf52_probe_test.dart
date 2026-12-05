// An nRF52 station on a cable: its console says what it runs and who it is,
// its USB product id says which board it is (the P1-Pro's descriptor names
// the XIAO module whatever it runs).
import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/flash/flash_catalog.dart';
import 'package:xprs_core/src/services/flash/serial/serial_port.dart';
import 'package:xprs_core/src/services/flash/station_console.dart';
import 'package:xprs_core/src/services/xprs/xprs_fw_folder.dart';

/// The P1-Pro's console as main.cpp has it: `?` answers at once, `c` reads
/// the rest of the line as `fg get <key>`.
class FakeP1Console extends SerialPort {
  FakeP1Console({this.xprs = true});
  final bool xprs;
  final _rx = <int>[];
  String _line = '';
  final cfg = {'own1': 'npub1${'q' * 58}', 'own1c': 'X1WATT'};

  @override
  Future<void> open(int baud) async {}
  @override
  Future<Uint8List> read(int max, int timeoutMs) async {
    final n = _rx.length < max ? _rx.length : max;
    final out = Uint8List.fromList(_rx.sublist(0, n));
    _rx.removeRange(0, n);
    return out;
  }

  void _say(String s) => _rx.addAll(latin1.encode(s));

  @override
  Future<void> write(Uint8List data) async {
    if (!xprs) return;
    for (final c in latin1.decode(data).split('')) {
      if (_line.isEmpty && c == '?') {
        _say('call=X3S7S8 fw=0.7.1(probation) clock=0 key=1 lora=1(EU 869.525 MHz SF11)\n');
      } else if (c == '\n') {
        final l = _line;
        _line = '';
        if (l.startsWith('cfg get ')) {
          final k = l.substring(8).trim();
          _say('$k=${cfg[k] ?? ''}\n');
        }
      } else if (c != '?') {
        _line += c;
      }
    }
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

Future<void> _now(int ms) async {}

void main() {
  test('an XPRS P1 says its callsign, its version and its owner', () async {
    final a = await askNrf52OverConsole(FakeP1Console(), sleep: _now, answerMs: 5);
    expect(a, isNotNull);
    expect(a!.call, 'X3S7S8');
    expect(a.fw, '0.7.1');
    expect(a.station.answered, isTrue);
    expect(a.station.station, 'X3S7S8');
    expect(a.station.ownerCall, 'X1WATT');
  });

  test('a board that does not answer runs something else', () async {
    final a = await askNrf52OverConsole(FakeP1Console(xprs: false), sleep: _now, answerMs: 5);
    expect(a, isNull);
  });

  const p1 = FlashBoard(
      id: 'sensecap-p1-pro', name: 'SenseCAP Solar Node P1-Pro', family: 'nrf52',
      port: 'nrf52-dfu', version: '0.7.1', manifestUrl: '', usbPid: 0x8044);
  const t1000 = FlashBoard(
      id: 'sensecap-t1000e', name: 'SenseCAP T1000-E', family: 'nrf52',
      port: 'nrf52-dfu', version: '0.7.1', manifestUrl: '');

  test('the USB product id picks the P1-Pro among the nRF52 boards', () {
    final m = matchBoards(
        const FlashProbe('nrf52', 0, project: 'xprs', product: 'XIAO nRF52840', usbPid: 0x8044),
        const [t1000, p1]);
    expect(m.suggested?.id, 'sensecap-p1-pro');
    expect(m.likely.length, 2);
  });

  test('an unknown product id leaves the choice to the person', () {
    final m = matchBoards(
        const FlashProbe('nrf52', 0, product: 'XIAO nRF52840', usbPid: 0x1234), const [t1000, p1]);
    expect(m.suggested, isNull);
  });

  group('the cable offers what the folder publishes', () {
    const site = 'https://xprs.dev/firmware';
    const tdeck = FlashBoard(
        id: 'tdeck', name: 'T-Deck', family: 'esp32s3', port: 'native-usb', version: '0.6.0',
        manifestUrl: '$site/models/tdeck/prebuilt/manifest.json');
    const p1old = FlashBoard(
        id: 'sensecap-p1-pro', name: 'SenseCAP Solar Node P1-Pro', family: 'nrf52',
        port: 'nrf52-dfu', version: '0.1.0', manifestUrl: '$site/models/sensecap-p1-pro/prebuilt/manifest.json');
    final folder = xfwParseFolder("""{
      "stable": {"members": [{"board": "tdeck", "version": "0.6.0", "sha256": "${'a' * 64}", "size": 1, "url": "u"}]},
      "beta": {"members": [
        {"board": "tdeck", "version": "0.7.1", "sha256": "${'b' * 64}", "size": 1, "url": "u"},
        {"board": "sensecap-p1-pro", "version": "0.7.1", "sha256": "${'c' * 64}", "size": 1, "url": "u"}]}
    }""");

    test('on stable: the catalogue as it is', () {
      final b = boardsWithFolder(const [tdeck, p1old], folder, 'stable', site: site);
      expect(b[0].version, '0.6.0');
      expect(b[1].version, '0.1.0');
    });

    test('on beta: the newest beta, its manifest in prebuilt-beta', () {
      final b = boardsWithFolder(const [tdeck, p1old], folder, 'beta', site: site);
      expect(b[0].version, '0.7.1');
      expect(b[0].manifestUrl, '$site/models/tdeck/prebuilt-beta/manifest.json');
      expect(b[1].version, '0.7.1');
      expect(b[1].manifestUrl, '$site/models/sensecap-p1-pro/prebuilt-beta/manifest.json');
      expect(b[1].usbPid, p1old.usbPid);
    });

    test('a stable newer than the beta wins on beta too', () {
      final f = xfwParseFolder("""{
        "stable": {"members": [{"board": "tdeck", "version": "0.8.0", "sha256": "${'a' * 64}", "size": 1, "url": "u"}]},
        "beta": {"members": [{"board": "tdeck", "version": "0.7.1", "sha256": "${'b' * 64}", "size": 1, "url": "u"}]}
      }""");
      final b = boardsWithFolder(const [tdeck], f, 'beta', site: site);
      expect(b[0].version, '0.8.0');
      expect(b[0].manifestUrl, '$site/models/tdeck/prebuilt/manifest.json');
    });
  });
}
