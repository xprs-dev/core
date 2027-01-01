// A radio plugged into a phone: seen, asked for, handed over, driven by this program.
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xprs_core/src/platform/core_host.dart';
import 'package:xprs_core/src/platform/usb_radio.dart';
import 'package:xprs_core/src/services/radio/radio_languages.dart';
import 'package:xprs_core/src/services/radio/radio_plan.dart';
import 'package:xprs_core/src/services/radio/radio_service.dart';
import 'package:xprs_core/src/services/radio/radio_types.dart';
import 'package:xprs_core/src/services/radio/rtl_stick_io.dart';
import 'package:xprs_core/src/services/radio/usb_port_io.dart';
import 'package:xprs_core/src/services/radio/usb_radio_io.dart';

/// A stick that is not there: it answers, and keeps what it was told.
class _Port implements UsbPort {
  _Port({this.tuner = 0x34, this.fine = 2});
  final int tuner, fine;
  final Map<(int, int), int> chip = {};
  final Map<int, int> regs = {};
  final List<(int, int, int, List<int>)> said = [];
  int _asked = 0;

  @override
  void write(int request, int value, int index, [List<int> data = const []]) {
    said.add((request, value, index, data));
    if (index == 0x610) {
      if (value != tuner) throw const UsbFailed('nobody');
      _asked = data.first;
      for (var k = 1; k < data.length; k++) {
        regs[data.first + k - 1] = data[k];
      }
    } else if (index & 0xff00 == 0 && value & 0xff == 0x20) {
      for (final (k, b) in data.indexed) {
        chip[(index & 0x0f, (value >> 8) + k)] = b;
      }
    }
  }

  @override
  Uint8List read(int request, int value, int index, int length) {
    final out = Uint8List(length);
    if (index == 0x600) {
      if (value != tuner) throw const UsbFailed('nobody');
      expect(_asked, 0, reason: 'it always begins at its first register');
      out[0] = 0x69; // as a real R820T answers
      out[2] = 0x02; // the frequency holds
      out[4] = (fine & 1) << 3 | (fine & 2) << 1;
    }
    return out;
  }

  @override
  dynamic noSuchMethod(Invocation i) => throw UnimplementedError('${i.memberName}');
}

class _Phone implements UsbRadioHost {
  List<UsbRadioFound> plugged = [];
  final List<String> did = [];
  bool yes = true;
  void Function()? changed;
  @override
  Future<List<UsbRadioFound>> list(List<int> kinds) async =>
      [for (final d in plugged) if (kinds.contains(d.vendor << 16 | d.product)) d];
  @override
  Future<bool> allow(String name) async {
    did.add('allow $name');
    return yes;
  }

  @override
  Future<int> open(String name) async {
    did.add('open $name');
    return 987654; // no such file: the driver will say so
  }

  @override
  Future<void> close(String name) async => did.add('close $name');
  @override
  set onChanged(void Function()? f) => changed = f;
}

void main() {
  /// The frequency the registers of the tuner stand for, by the arithmetic of its
  /// data sheet and not by ours.
  double tunedTo(_Port p) {
    final r = p.regs, div = 2 << (r[0x10]! >> 5);
    final whole = 4 * (r[0x14]! & 0x3f) + (r[0x14]! >> 6) + 13;
    final part = (r[0x16]! << 8 | r[0x15]!) / 65536;
    return 2 * 28800000 * (whole + part) / div;
  }

  test('a stick is tuned to what was asked, on every band', () async {
    for (final tuner in [0x34, 0x74]) {
      final p = _Port(tuner: tuner, fine: tuner == 0x34 ? 2 : 1);
      final s = RtlStick(p, '');
      await s.open();
      for (final hz in [30000000, 52000000, 88500000, 144390000, 144800000, 145825000, 261000000, 433920000, 439987500, 868000000, 1090000000, 1700000000]) {
        expect(s.tune(hz), isTrue, reason: '$hz');
        expect(tunedTo(p) - 3570000, closeTo(hz, 500), reason: '$hz on $tuner');
      }
      expect(s.tune(3000000), isFalse);
      expect(s.tune(2400000000), isFalse);
      // What is taken off again in the chip, so that the channel stands in the middle.
      final off = p.chip[(1, 0x19)]! << 16 | p.chip[(1, 0x1a)]! << 8 | p.chip[(1, 0x1b)]!;
      expect((0x400000 - off) * 28800000 / 4194304, closeTo(3570000, 10));
      for (final rate in [960000, 1920000]) {
        s.rate(rate);
        final ratio = p.chip[(1, 0x9f)]! << 24 | p.chip[(1, 0xa0)]! << 16 | p.chip[(1, 0xa1)]! << 8 | p.chip[(1, 0xa2)]!;
        expect(28800000 * 4194304 / ratio, closeTo(rate, 1));
      }
    }
  });

  test('a HackRF is told to receive, and never anything else', () async {
    final p = _Port();
    final h = HackRf(p, '');
    await h.open();
    h.rate(1920000);
    expect(h.tune(144800000), isTrue);
    h
      ..gain(60)
      ..start()
      ..stop();
    final modes = [for (final (r, v, _, _) in p.said) if (r == 1) v];
    expect(modes, [0, 1, 0], reason: '2 would be sending');
    expect([for (final (r, v, _, _) in p.said) if (r == 23 || r == 17) v], [0, 0], reason: 'no current into the antenna');
    expect(p.said.firstWhere((s) => s.$1 == 16).$4, [144, 0, 0, 0, 0, 53, 12, 0]);
  });

  test('every radio that is listed has a driver', () {
    for (final k in kUsbRadioNames.keys) {
      expect(usbRadio(k >> 16, k & 0xffff, _Port(), ''), isNotNull);
    }
  });

  test('plugged into a phone: seen, asked for once, handed over and given back', () async {
    final phone = CoreHost.usbRadio = _Phone(), s = RadioService.instance;
    addTearDown(() {
      CoreHost.usbRadio = null;
      for (final id in ['0bda:2838', '1d50:6089']) {
        s.debugRemove(id);
      }
    });
    s.debugKeepNothing();
    Map radio() => (s.stateJson()['radios'] as List).cast<Map>().firstWhere((r) => r['model'] == 'RTL-SDR');
    Future<void> settled() => Future<void>.delayed(const Duration(milliseconds: 400));
    phone.plugged = const [
      UsbRadioFound(name: '/dev/bus/usb/001/002', vendor: 0x0bda, product: 0x2838, label: 'RTL2838UHIDIR'),
      UsbRadioFound(name: '/dev/bus/usb/001/003', vendor: 0x303a, product: 0x1001),
    ];
    await s.scan();
    expect((radio()['plugged'], radio()['on'], phone.did.length), (true, false, 0), reason: 'nobody is asked unasked');
    final call = radio()['call'];

    phone.yes = false;
    s.set({'radio': call, 'on': true});
    expect(radio()['opening'], isTrue);
    await settled();
    expect((radio()['error'], radio()['on']), ('not allowed', false));
    expect(phone.did, ['allow /dev/bus/usb/001/002']);

    phone
      ..yes = true
      ..did.clear();
    s.set({'radio': call, 'on': true});
    await settled();
    expect(phone.did, ['allow /dev/bus/usb/001/002', 'open /dev/bus/usb/001/002', 'close /dev/bus/usb/001/002']);
    expect(radio()['error'], isNotEmpty, reason: 'the file is none, and it says so');
    s.set({'radio': call, 'on': false});

    phone.plugged = const [];
    await s.scan();
    expect(radio()['plugged'], isFalse);
    // Another port, the same radio.
    phone.plugged = const [UsbRadioFound(name: '/dev/bus/usb/001/009', vendor: 0x0bda, product: 0x2838)];
    await s.scan();
    expect((radio()['plugged'], radio()['call']), (true, call));
  });

  group('protocols are chosen, and the frequency is found', () {
    final s = RadioService.instance;
    late String call;
    setUp(() => call = s.debugAdd('p'));
    tearDown(() => s.debugRemove('p'));
    Map radio() => (s.stateJson()['radios'] as List).cast<Map>().firstWhere((r) => r['call'] == call);
    List tuned() => [for (final t in radio()['tuned'] as List) t['freq']];
    Map of(String id) => (radio()['protocols'] as List).cast<Map>().firstWhere((p) => p['id'] == id);
    String set(String id, bool on) => s.set({'radio': call, 'protocol': id, 'listen': on});

    test('pagers on, APRS off, and back', () {
      expect((of('aprs')['on'], of('xprs')['on'], of('pagers')['on']), (true, true, false));
      expect(of('pagers')['usual'], '439.9875');
      expect(set('pagers', true), '');
      expect(tuned(), ['144.800', '439.9875']);
      expect((of('pagers')['on'], of('pagers')['freqs']), (true, '439.9875'));
      expect(of('aprs')['freqs'], '144.800');
      expect(set('aprs', false), '');
      expect(tuned(), ['144.800', '439.9875'], reason: 'XPRS is listened for there');
      expect(set('xprs', false), '');
      expect(tuned(), ['439.9875']);
      expect(set('pagers', false), '');
      expect(tuned(), ['439.9875'], reason: 'a radio has one');
      expect([for (final p in radio()['protocols'] as List) p['on']], [false, false, false]);
      expect(set('aprs', true), '');
      expect(tuned().single, startsWith('14'));
      expect(set('xprs', true), '');
      expect(of('xprs')['freqs'], tuned().single, reason: 'on the same sound as APRS');
      expect(s.set({'radio': call, 'protocol': 'morse', 'listen': true}), contains('not known'));
    });

    test('the radio goes first where somebody just switched something on', () {
      final plan = RadioPlan([[144800000], [439987500]], (_) => RadioActivity());
      plan.wait(1000, 439987500);
      expect(plan.tick(2000, 144800000), 439987500);
      expect(plan.tick(4000, 439987500), isNull, reason: 'and stays a minute');
    });

    test('no room for another frequency: said, and nothing changed', () {
      for (final f in ['145.5', '433.5', '50.5']) {
        s.set({'radio': call, 'add': f});
      }
      expect(set('pagers', true), contains('at most'));
      expect(tuned(), hasLength(4));
    });

    test('what is usual depends on where the clock is', () {
      final aprs = kRadioLanguages.firstWhere((d) => d.id == 'aprs');
      expect([for (final h in [0, 1, -5, 9, 10]) radioUsual(aprs, h)!.hz], [144800000, 144800000, 144390000, 144640000, 145175000]);
      expect(radioUsual(kRadioLanguages.first, 0), isNull);
    });
  });
}
