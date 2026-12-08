// XPRS.md 6.3.2 and 15.1: where a station says it is, `pos:` and `acc:` as a
// decoration field (newest per field, `-` clears), set by its administrator.
import 'dart:convert';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_publisher.dart';

final _d = BigInt.parse(
    '3f2a9c1d7e5b4a6c8d0e1f2a3b4c5d6e7f8091a2b3c4d5e6f708192a3b4c5d6e',
    radix: 16);

List<XprsPacket> _compose(
        {String? url, String? place, int placeAcc = 0, String about = ''}) => [
      for (final w in XprsPublisher.composeDecoration(
          call: 'X3PTZM',
          nick: 'XPRS-server',
          fileToken: '',
          about: about,
          ts: '2026-11-14_09:00:00',
          signingKey: _d,
          url: url,
          place: place,
          placeAcc: placeAcc))
        XprsPacket.parse(w)!,
    ];

void main() {
  _deviceBinding();
  test('no place: the field is not stated', () {
    expect(_compose().any((p) => p.has('pos')), isFalse);
  });

  test('a country: its centre with no decimals and its radius, with the name', () {
    final ps = _compose(place: '40,-8', placeAcc: 171000);
    final at = ps.where((p) => p.has('pos')).toList();
    expect(at, hasLength(1));
    expect(at.single['pos'], '40,-8');
    expect(at.single['acc'], '171000');
    expect(at.single['nick'], 'XPRS-server');
  });

  test('cleared: pos:- so the removal travels', () {
    expect(_compose(place: '').where((p) => p['pos'] == '-'), hasLength(1));
  });

  test('with a long address and description: split, every packet fits, nothing lost', () {
    const v6 = 'https://2a02-908-2616-da20-2ecf-67ff-fe14-d505.nip.io/';
    final ps = _compose(url: v6, place: '-33.86882,151.20929', about: 'x' * 120);
    expect(ps.where((p) => p['pos'] == '-33.86882,151.20929'), hasLength(1));
    expect(ps.where((p) => p['url'] == v6), hasLength(1));
    for (final p in ps) {
      expect(utf8.encode(p.encode()).length, lessThanOrEqualTo(XprsPacket.maxBytes));
    }
  });

  // 6.2.1: a phone states the digits everyone may read and bars the rest.
  // The identity carries the bars with no `xr:` (the map needs no code).
  test('hidden digits: the bars travel signed, and no blob with them', () {
    final ps = _compose(place: '38█████,-9█████', placeAcc: 100000, url: 'https://x1phone.xprs.dev/');
    final at = ps.where((p) => p.has('pos')).toList();
    expect(at, hasLength(1));
    expect(at.single['pos'], '38█████,-9█████');
    expect(at.single['acc'], '100000');
    expect(at.single.has('xr'), isFalse);
    expect(at.single.has('sig'), isTrue);
    for (final p in ps) {
      expect(utf8.encode(p.encode()).length, lessThanOrEqualTo(XprsPacket.maxBytes));
    }
  });
}

// The archiver on a phone is its device (`X3`): its key binding carries the
// place its owner shares, the same square, so a map finds the archiver.

final _bar = '█';
XprsPacket? _binding({String? place, int placeAcc = 0}) {
  final w = XprsPublisher.instance.identityWire('X3DEV1',
      'npub1qhn4njvvuka3palv8dsd2kjcv8vv6temvwd6mx585ec2f5dkw3wsuuct0z',
      ts: '2026-11-25_09:00:00', key: _d, place: place, placeAcc: placeAcc);
  return w == null ? null : XprsPacket.parse(w);
}

void _deviceBinding() {
  test('a device binding carries the shared square, barred, with its range', () {
    final p = _binding(
        place: '49$_bar$_bar$_bar$_bar$_bar,8$_bar$_bar$_bar$_bar$_bar',
        placeAcc: 100000)!;
    expect(p['pos'], '49$_bar$_bar$_bar$_bar$_bar,8$_bar$_bar$_bar$_bar$_bar');
    expect(p['acc'], '100000');
    expect(p['k'], startsWith('npub1'));
    expect(p.has('sig'), isTrue);
  });
  test('sharing stopped: pos:- so the map takes it down', () {
    expect(_binding(place: '')!['pos'], '-');
  });
  test('never shared: no place stated', () {
    expect(_binding()!.has('pos'), isFalse);
  });
}
