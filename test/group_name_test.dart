// A group's name (XPRS.md 4.3 `name`, 10.1): words as people write them, in
// any script, up to 50 characters and 64 bytes, and every packet that says it
// within 250 bytes signed.
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_group_act.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';

BigInt _key(int seed) {
  final r = Random(seed);
  var d = BigInt.zero;
  for (var i = 0; i < 31; i++) {
    d = (d << 8) | BigInt.from(r.nextInt(256));
  }
  return d + BigInt.one;
}

void main() {
  final d = _key(11);
  final pub = Uint8List.fromList(XprsCrypto.publicKeyXOnly(d));
  final npub = NostrCrypto.encodeNpub(HEX.encode(pub));
  const lx = '0123456789abcdef0123456789abcdef';
  const hold = ['X36XK2', 'X3J0YH', 'X3N5K5'];
  const long = 'Teoria da conspiração (Nem todas são verdade)';

  tearDown(() => XprsGroupAct.ownLx = null);

  test('a name keeps its words, accents and punctuation', () {
    expect(xprsGroupName(long), 'Teoria_da_conspiração_(Nem_todas_são_verdade)');
    expect(xprsGroupNickShown(xprsGroupName(long)), long);
    expect(xprsGroupName('  Music / Videos '), 'Music_/_Videos');
    expect(xprsGroupName('a\nb c'), 'a_b_c', reason: 'no control characters');
    expect(xprsGroupName(xprsGroupName(long)), xprsGroupName(long),
        reason: 'a name in wire form comes back unchanged');
  });

  test('at most 50 characters and 64 bytes', () {
    expect(xprsGroupName('a' * 80).length, 50);
    final cyr = xprsGroupName('ж' * 50);
    expect(utf8.encode(cyr).length, lessThanOrEqualTo(64));
    expect(cyr.runes.length, 32);
  });

  test('a long name founds a group that fits, and is said whole after it', () {
    XprsGroupAct.ownLx = () => lx;
    final f = XprsGroupAct.found(npub: npub, scalar: d, hold: hold, nick: long)!;
    expect(f.fits, isTrue, reason: 'founding within 250 bytes signed');
    expect(xprsVerify(f, pub), XprsSigState.verified);
    expect(xprsGroupName(long).startsWith(f['nick'] ?? ''), isTrue);
    final ids = XprsGroupAct.identities(
        group: f['f']!, npub: npub, scalar: d, nick: long, hold: hold);
    expect(ids, hasLength(2), reason: 'the name does not fit beside hold and lx');
    expect(ids.first.has('nick'), isFalse);
    expect(ids.first['hold'], hold.join(','));
    expect(ids.last['nick'], xprsGroupName(long));
    for (final p in ids) {
      expect(p.fits, isTrue);
      expect(xprsVerify(p, pub), XprsSigState.verified);
    }
  });

  test('a short name rides in the one identity', () {
    XprsGroupAct.ownLx = () => lx;
    final ids = XprsGroupAct.identities(
        group: 'X5TEST', npub: npub, scalar: d, nick: 'Economy', hold: hold);
    expect(ids.single['nick'], 'Economy');
    expect(ids.single.fits, isTrue);
  });

  test('the name alone fits the longest name allowed', () {
    final p = XprsGroupAct.named(
        group: 'X5TEST', npub: npub, scalar: d, nick: 'é' * 50)!;
    expect(p.fits, isTrue);
    expect(utf8.encode(p['nick']!).length, 64, reason: 'never cut within bounds');
  });
}
