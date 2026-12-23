// A message longer than one packet, joined where it was kept, leaves again as
// its parts (7.6): under its author's signature, cut as the author cut it.
// Until 2026-12-23 it was refused ("cannot split") on every lane of single
// packets, 2,732 times a day on n5.
import 'dart:convert';

import 'package:reticulum/reticulum.dart' show XprsCrypto;
import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_body.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_parts.dart';
import 'package:xprs_core/src/services/xprs/xprs_publisher.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';

XprsReassembled? join(Iterable<String> wires) {
  final table = XprsPartTable();
  XprsReassembled? whole;
  for (final w in wires) {
    final p = XprsPacket.parse(w)!;
    whole = table.offer(p, clear: p['m'] ?? '') ?? whole;
  }
  return whole;
}

void main() {
  test('a signed one: the author\'s own parts, and it verifies', () {
    final key = BigInt.parse('fedcba0987654321fedcba0987654321', radix: 16);
    final text = List.generate(70, (i) => 'word$i').join(' ');
    final head = XprsPacket.parse('t:message f:X1WATT ts:2026-12-23_01:08:49 r:93d649')!;
    final author = XprsPublisher.instance
        .debugCompose(head.encode(), text, signingKey: key);
    expect(author.wires.length, greaterThan(1));
    final parts = xprsPartsOf(author.whole!);
    expect(parts, author.wires);
    // Relayed: the same cuts, with the way it came.
    final relayed = xprsPartsOf(author.whole!.with_('via', 'X3N5K5'));
    expect([for (final w in relayed) XprsPacket.parse(w)!['m']],
        [for (final w in author.wires) XprsPacket.parse(w)!['m']]);
    final got = join(relayed.reversed)!;
    expect(got.text, text);
    expect(xprsIdentifier(got.packet), xprsIdentifier(author.whole!));
    expect(
        xprsVerify(got.packet.with_('sig', got.sig!), XprsCrypto.publicKeyXOnly(key)),
        XprsSigState.verified);
  });

  test('a built 1:1-style body from the shared builder cuts the same', () {
    final built = xprsBuildDirect(
        head: XprsPacket.parse('t:message f:X1WATT ts:2026-12-23_01:08:49')!,
        text: List.generate(60, (i) => 'word$i').join(' '),
        private: false,
        signingKey: BigInt.from(7));
    expect(built.packets.length, greaterThan(1));
  });

  test('another network\'s: the gateway on every part, a long address whole', () {
    final url = 'https://nypost.com/2026/12/10/tech/${'a' * 90}/';
    final p = XprsPacket.parse('t:message f:TG1732480042 d:X5QD48 '
        'ts:2026-12-22_17:08:16 zmid:2392110483-44715 m:$url  > Title of it — '
        '${List.generate(20, (i) => 'word$i').join(' ')} via:X2KARMA')!;
    expect(p.fits, isFalse);
    final parts = xprsPartsOf(p);
    expect(parts.length, greaterThan(1));
    for (final w in parts) {
      expect(utf8.encode(w).length, lessThanOrEqualTo(XprsPacket.maxBytes));
      expect(XprsPacket.parse(w)!['via'], 'X2KARMA');
    }
    final got = join(parts.reversed)!;
    expect(got.packet['zmid'], '2392110483-44715');
    expect(xprsIdentifier(got.packet), xprsIdentifier(p));
    // More relays on the way: cut in the same places.
    final far = xprsPartsOf(p.with_('via', 'X2KARMA,X3N5K5,X1V7L6'));
    expect([for (final w in far) XprsPacket.parse(w)!['m']],
        [for (final w in parts) XprsPacket.parse(w)!['m']]);
  });

  test('what cannot be cut at a space is not cut', () {
    expect(xprsPartsOf(XprsPacket.parse('t:message f:TG1 d:X5QD48 ts:2026-12-22_17:08:16 m:${'a' * 400}')!), isEmpty);
    expect(xprsPartsOf(XprsPacket.parse('t:message f:TG1 d:X5QD48 ts:2026-12-22_17:08:16 m:short')!), isEmpty);
  });

  test('two long messages of one Telegram second are not mixed', () {
    XprsPacket m(int n, String w) => XprsPacket.parse('t:message f:TG1732480042 d:X5QD48 '
        'ts:2026-12-22_17:08:16 zmid:2392110483-$n m:${List.generate(40, (i) => '$w$i').join(' ')} via:X2KARMA')!;
    final a = xprsPartsOf(m(1, 'red')), b = xprsPartsOf(m(2, 'blue'));
    final table = XprsPartTable();
    final got = <String>[];
    for (var i = 0; i < a.length || i < b.length; i++) {
      for (final l in [a, b]) {
        if (i >= l.length) continue;
        final p = XprsPacket.parse(l[i])!;
        final whole = table.offer(p, clear: p['m']);
        if (whole != null) got.add(whole.text);
      }
    }
    expect(got.toSet(), {m(1, 'red')['m'], m(2, 'blue')['m']});
  });
}
