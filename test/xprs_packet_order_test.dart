// XPRS.md section 4: a packet ends with the message, then its signature,
// then `via:`, the one field nobody signs and every relay appends to:
//   t:message f:X1QZ3N ts:... m:<text> sig:<sig> via:X3AAAA,X3BBBB
// Packets written in the old order (sig: and via: ahead of m:) still read,
// with the same identifier and the same signature.
import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';
import 'package:xprs_core/src/services/xprs/xprs_vocab.dart';

final _d = BigInt.parse(
    '3f2a9c1d7e5b4a6c8d0e1f2a3b4c5d6e7f8091a2b3c4d5e6f708192a3b4c5d6e',
    radix: 16);

void main() {
  final pub = XprsCrypto.publicKeyXOnly(_d);
  const head = 't:message f:X1QZ3N d:LISBOA ts:2026-12-08_10:00:00';

  test('signing puts sig: after the message; a relay puts via: at the end', () {
    final p = xprsSign(XprsPacket.parse('$head m:hello there: all of you')!, _d);
    final w = p.encode();
    expect(w, startsWith('$head m:hello there: all of you sig:'));
    final relayed = xprsAppendVia(XprsPacket.parse(w)!, 'X3AAAA');
    final w2 = xprsAppendVia(XprsPacket.parse(relayed.encode())!, 'X3BBBB').encode();
    expect(w2, endsWith(' via:X3AAAA,X3BBBB'));
    expect(w2, startsWith('$head m:hello there: all of you sig:'));
    final back = XprsPacket.parse(w2)!;
    expect(back['m'], 'hello there: all of you');
    expect(back['sig'], p['sig']);
    expect(xprsVia(back), ['X3AAAA', 'X3BBBB']);
    expect(xprsVerify(back, pub), XprsSigState.verified,
        reason: 'via: is not signed: appending to it breaks nothing');
    expect(xprsIdentifier(back), xprsIdentifier(p));
    expect(back.encode(), w2, reason: 'the new order round-trips');
  });

  test('the old order still reads, and is written in the new one', () {
    final signed = xprsSign(XprsPacket.parse('$head m:old style')!, _d);
    final sig = signed['sig']!;
    final old = XprsPacket.parse('$head sig:$sig via:X3AAAA m:old style')!;
    expect(old['m'], 'old style');
    expect(old['sig'], sig);
    expect(xprsVerify(old, pub), XprsSigState.verified);
    expect(xprsIdentifier(old), xprsIdentifier(signed));
    expect(old.encode(), '$head m:old style sig:$sig via:X3AAAA');
  });

  test('a message that only mentions sig: or via: stays whole', () {
    final p = XprsPacket.parse('$head m:the via: field and sig: are explained in 4')!;
    expect(p['m'], 'the via: field and sig: are explained in 4');
    expect(p.has('via'), isFalse);
    expect(p.has('sig'), isFalse);
    // A word at the end that is no list of callsigns is not a via: either.
    final q = XprsPacket.parse('$head m:meet me via: the bridge')!;
    expect(q['m'], 'meet me via: the bridge');
  });

  test('a packet without m: keeps sig: and via: at its end too', () {
    final p = xprsSign(
        XprsPacket.parse('t:identity f:X1QZ3N ts:2026-12-08_10:00:00 k:npub1x')!, _d);
    final w = xprsAppendVia(p, 'X3AAAA').encode();
    expect(w, matches(RegExp(r'^t:identity f:X1QZ3N ts:\S+ k:npub1x sig:\S+ via:X3AAAA$')));
    expect(xprsVerify(XprsPacket.parse(w)!, pub), XprsSigState.verified);
  });

  group('XprsPacket.of: the one way to make a packet (4.10)', () {
    test('keys in the order given, t first, empty values left out', () {
      final p = XprsPacket.of({
        'f': 'X1QZ3N', 't': 'command', 'd': 'X3AAAA', 'ts': '2026-12-08_10:00:00',
        'cmd': 'history', 'only': null, 'n': '',
      });
      expect(p.encode(), 't:command f:X1QZ3N d:X3AAAA ts:2026-12-08_10:00:00 cmd:history');
    });
    test('m: is placed before sig: and via:, whatever the map order', () {
      final p = XprsPacket.of({
        't': 'message', 'via': 'X3AAAA', 'm': 'hello there', 'f': 'X1QZ3N',
        'sig': 'K' * 60,
      });
      expect(p.encode(), 't:message f:X1QZ3N m:hello there sig:${'K' * 60} via:X3AAAA');
      expect(XprsPacket.parse(p.encode())!.toJson(), {
        't': 'message', 'f': 'X1QZ3N', 'm': 'hello there', 'sig': 'K' * 60, 'via': 'X3AAAA',
      });
    });
    test('a value with a space (but m:) or a bad key is refused', () {
      expect(() => XprsPacket.of({'t': 'identity', 'nick': 'two words'}), throwsArgumentError);
      expect(() => XprsPacket.of({'t': 'identity', 'Bad': 'x'}), throwsArgumentError);
      expect(() => XprsPacket.of({'f': 'X1QZ3N'}), throwsArgumentError);
    });
  });
}
