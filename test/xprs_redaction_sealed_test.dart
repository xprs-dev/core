// A 1:1 with hidden text is sealed like any 1:1 (XPRS.md 9.2 + 6.2.1).
//
// Reported 2026-11-29: a hidden-text message to one person went out with its
// `m:` in the clear -- the bubble showed an open lock and everything outside
// the (( )) was readable by anybody in range. Now the barred words travel
// inside `x:` for the recipient, `xr:` beside them, and both ends can still
// open the bars: the reader against the author's key, the author against the
// reader's.
import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart'
    show NostrCrypto, NostrKeyGenerator, XprsCrypto;
import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_body.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_redaction.dart';

BigInt scalarOf(String nsec) {
  var d = BigInt.zero;
  for (final b in HEX.decode(NostrCrypto.decodeNsec(nsec))) {
    d = (d << 8) | BigInt.from(b);
  }
  return d;
}

class Who {
  Who(String prefix) {
    final k = NostrKeyGenerator.generateKeyPair();
    key = scalarOf(k.nsec);
    pubHex = NostrKeyGenerator.getPublicKeyHex(k.npub)!;
    call = '$prefix${k.npub.substring(5, 9).toUpperCase()}';
  }
  late String call, pubHex;
  late BigInt key;
}

void main() {
  final pete = Who('X1');
  final max = Who('X1');
  String? keys(String c) =>
      {pete.call: pete.pubHex, max.call: max.pubHex}[c];

  XprsPacket plain(String text, {String pass = 'hunter2', String parent = ''}) {
    final red = XprsCrypto.redact(text, passphrase: pass)!;
    return XprsPacket.parse(XprsRedaction.redactedWire(
        self: pete.call,
        convo: max.call,
        ts: '2026-11-29_20:10:00',
        xr: red.$2,
        barred: red.$1,
        parent: parent))!;
  }

  test('the words and the bars travel sealed, xr: beside them', () {
    final s = XprsRedaction.sealedRedaction(
        plain('meet at ((Room 12)) by the door', parent: '5cdb7e'),
        recipientKeyHex: max.pubHex,
        signingKey: pete.key);
    expect(s.refusal, isNull);
    final p = s.packet!;
    final w = p.encode();
    expect(p.has('x'), isTrue);
    expect(p.has('xr'), isTrue);
    expect(p.has('m'), isFalse);
    expect(p['d'], max.call);
    expect(p['r'], '5cdb7e', reason: 'a reply still names its parent');
    expect(w, isNot(contains('meet at')));
    expect(w, isNot(contains('by the door')));
    expect(w, isNot(contains('█')), reason: 'not even the bars show');
    expect(p.fits, isTrue);
    // The recipient reads the barred words like any sealed 1:1.
    expect(
        xprsReadBody(p, ownKey: max.key, senderKeyHex: pete.pubHex).clear,
        'meet at ███████ by the door');
  });

  test('the reader opens the bars against the author', () {
    final p = XprsRedaction.sealedRedaction(plain('meet at ((Room 12))'),
            recipientKeyHex: max.pubHex, signingKey: pete.key)
        .packet!;
    final opened =
        XprsRedaction.openedWire(p.encode(), ownKey: max.key, keyOf: keys)!;
    final xr = XprsPacket.parse(opened)!['xr']!;
    expect(XprsCrypto.restore(opened, xr, 'hunter2'), contains('m:meet at Room 12'));
    expect(XprsCrypto.restore(opened, xr, 'wrong'), isNull);
  });

  test('the author opens their own against the reader', () {
    final p = XprsRedaction.sealedRedaction(plain('meet at ((Room 12))'),
            recipientKeyHex: max.pubHex, signingKey: pete.key)
        .packet!;
    final opened = XprsRedaction.openedWire(p.encode(),
        ownKey: pete.key, keyOf: (c) => c == max.call ? max.pubHex : null)!;
    expect(XprsPacket.parse(opened)!['m'], 'meet at ███████');
  });

  test('somebody else cannot open it', () {
    final eve = Who('X1');
    final p = XprsRedaction.sealedRedaction(plain('meet at ((Room 12))'),
            recipientKeyHex: max.pubHex, signingKey: pete.key)
        .packet!;
    expect(XprsRedaction.openedWire(p.encode(), ownKey: eve.key, keyOf: keys),
        isNull);
  });

  test('a plain wire (a room, a group) is opened as it is', () {
    final w = plain('meet at ((Room 12))').encode();
    expect(XprsRedaction.openedWire(w, ownKey: max.key, keyOf: keys), w);
  });

  test('no key for the recipient: refused, never sent plain', () {
    expect(
        XprsRedaction.sealedRedaction(plain('meet at ((Room 12))'),
                recipientKeyHex: '', signingKey: pete.key)
            .refusal,
        XprsSealRefusal.noRecipientKey);
  });

  test('too long for one packet once sealed: refused, never split', () {
    final s = XprsRedaction.sealedRedaction(
        plain('${'a long sentence that goes on ' * 4}((x))'),
        recipientKeyHex: max.pubHex,
        signingKey: pete.key);
    expect(s.packet, isNull);
    expect(s.refusal, XprsSealRefusal.tooLong);
  });

}
