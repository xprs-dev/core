// A message is cut for the radio of the device that sends it. It was cut at
// 250 bytes whatever the phone: one that carries 184 refused every longer
// part, and boards read 248 (app/docs/ble5.md 3; 2026-12-25).
import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_body.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:reticulum/reticulum.dart';

void main() {
  final was = xprsRadioCeiling;
  tearDown(() => xprsRadioCeiling = was);
  final head = XprsPacket.of({
    't': 'message', 'f': 'X1M1NE', 'd': 'X1TH3M', 'ts': '2026-12-25_10:00:00', //
  });
  final d = BigInt.from(12345);
  final pub = NostrCrypto.derivePublicKey(
      BigInt.from(6789).toRadixString(16).padLeft(64, '0'));
  final long = List.filled(12, 'the boat leaves at nine').join(' ');
  XprsBodyResult build(String text, {bool private = false}) => xprsBuildDirect(
      head: head,
      text: text,
      private: private,
      recipientKeyHex: pub,
      signingKey: d);
  int biggest(XprsBodyResult r) =>
      r.packets.map((p) => p.byteLength).reduce((a, b) => a > b ? a : b);

  for (final private in [false, true]) {
    test('248 bytes: parts fit, with room for a repeater (private: $private)', () {
      xprsRadioCeiling = () => 248;
      final r = build(long, private: private);
      expect(r.ok, isTrue);
      expect(biggest(r), lessThanOrEqualTo(236));
      expect(r.rejoined!['m'], long);
    });
  }

  test('184 bytes: plain parts fit', () {
    xprsRadioCeiling = () => 184;
    final r = build(long);
    expect(biggest(r), lessThanOrEqualTo(184));
    expect(r.rejoined!['m'], long);
  });

  test('184 bytes: a sealed message that cannot be cut small enough still goes, '
      'for the link and the other bearers', () {
    xprsRadioCeiling = () => 184;
    final r = build(long, private: true);
    expect(r.ok, isTrue);
    expect(r.packets.length, lessThanOrEqualTo(9));
    expect(r.rejoined!['m'], long);
  });

  test('a web address is not cut to fit a small radio', () {
    xprsRadioCeiling = () => 184;
    final url = 'https://example.org/${'a' * 60}';
    final r = build('look at $url ${'and more words ' * 6}');
    expect(r.packets.any((p) => (p['m'] ?? '').contains(url)), isTrue);
  });

  test('no radio: as before, up to 250', () {
    xprsRadioCeiling = () => 0;
    final free = build(long).packets.length;
    expect(biggest(build(long)), lessThanOrEqualTo(XprsPacket.maxBytes));
    xprsRadioCeiling = () => 184;
    expect(build(long).packets.length, greaterThan(free));
    xprsRadioCeiling = () => 0;
    expect(build('short').packets, hasLength(1));
  });
}
