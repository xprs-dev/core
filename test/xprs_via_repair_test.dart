/*
 * Copies damaged by mixing relays from before and after the 2026-12-08 order
 * (`via:` last): what n5 kept of a board's replays. The codec puts each one
 * back together as its author signed it, under the original identifier.
 */
import 'package:reticulum/reticulum.dart' show XprsCrypto;
import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';
import 'package:xprs_core/src/services/xprs/xprs_vocab.dart';

void main() {
  final d = BigInt.parse('1f2e3d4c5b6a79881f2e3d4c5b6a79881f2e3d4c5b6a79881f2e3d4c5b6a7988', radix: 16);
  final pub = XprsCrypto.publicKeyXOnly(d);
  final clean = xprsSign(
      XprsPacket.parse('t:message f:X1TEST ts:2026-12-10_08:49:02 m:there is a '
          'lot of development going on. This upcoming release is about the map. Have fun.')!,
      d);
  final sig = clean['sig']!;
  final id = xprsIdentifier(clean);

  void same(String damaged, {String? via}) {
    final p = XprsPacket.parse(damaged)!;
    expect(xprsIdentifier(p), id, reason: damaged);
    expect(p['m'], clean['m'], reason: damaged);
    expect(xprsVerify(p, pub), XprsSigState.verified, reason: damaged);
    expect(p['via'], via);
    // One via:, at the end, after sig: (XPRS.md 4).
    final w = p.encode();
    expect(' via:'.allMatches(w).length, via == null ? 0 : 1, reason: w);
    if (via != null) expect(w.endsWith(' via:$via'), isTrue, reason: w);
  }

  const head = 't:message f:X1TEST ts:2026-12-10_08:49:02';
  test('as signed, with a path', () {
    same('$head m:${clean['m']} sig:$sig via:X3SQS6', via: 'X3SQS6');
  });

  test('a via: an old relay put ahead of m:, and the new one at the end', () {
    same('$head via:X3N5K5 m:${clean['m']} sig:$sig via:X3SQS6,X1HETM',
        via: 'X3N5K5,X3SQS6,X1HETM');
  });

  test('via: runs an old receiver left inside the words when it rejoined parts', () {
    same('$head m:there is a lot of via:X3SQS6,X1HETM development going on. '
        'This upcoming via:X1PT9T release is about the map. via:X3SEP2 Have fun. '
        'sig:$sig via:X3SQS6,X1HETM', via: 'X3SQS6,X1HETM,X1PT9T,X3SEP2');
  });

  test('cut at 200 bytes: the start of a via: after the signature', () {
    for (final cut in [' v', ' vi', ' via', ' via:']) {
      same('$head via:X3SQS6 m:${clean['m']} sig:$sig$cut', via: 'X3SQS6');
    }
  });

  test('a stray word before the real via:', () {
    same('$head m:${clean['m']} sig:$sig via via:X3SQS6', via: 'X3SQS6');
  });

  test('a line end after the last field hid both trailing fields', () {
    same('$head m:${clean['m']} sig:$sig via:X3SQS6\r\n', via: 'X3SQS6');
    same('$head m:${clean['m']} sig:$sig via:X3SQS6\x00\x00', via: 'X3SQS6');
  });

  test('a relay appends to the one path, never a second via:', () {
    final p = xprsAppendVia(
        XprsPacket.parse('$head via:X3N5K5 m:${clean['m']} sig:$sig via:X3SQS6')!, 'X3PTZM');
    expect(p['via'], 'X3N5K5,X3SQS6,X3PTZM');
    expect(' via:'.allMatches(p.encode()).length, 1);
  });

  test('words that only mention via are left alone', () {
    for (final m in ['we went via: the old road', 'sent via:email to Bob', 'via:X1AB is short', 'go via:LONDON then']) {
      final p = XprsPacket.parse('$head m:$m')!;
      expect(p['m'], m);
      expect(p.has('via'), isFalse);
    }
  });

  test('the old order (sig: ahead of m:) still reads and keeps its form', () {
    final w = '$head sig:$sig via:X3SQS6 m:${clean['m']}';
    final p = XprsPacket.parse(w)!;
    expect(xprsIdentifier(p), id);
    expect(p.encode(), w);
  });
}
