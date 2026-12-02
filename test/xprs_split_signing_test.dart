// XPRS.md 6.6 and 9.1.1: a split plain message is signed ONCE, over the
// packet its parts reassemble into, and that signature rides on the last
// part. The publisher's "a station signs by default" (9.1) must not add a
// signature of its own to the other parts: on 2026-12-01 every part of a long
// Global post went out signed over itself, and the archive filed them
// unverified.
import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_body.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_parts.dart';
import 'package:xprs_core/src/services/xprs/xprs_publisher.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';

void main() {
  final key = BigInt.parse('fedcba0987654321fedcba0987654321', radix: 16);
  // The post that showed twice, paragraph breaks and all.
  const text = 'The global chat here is a collection of messages on multiple '
      'servers (archivers) so messages don\'t get deleted unless flagged '
      'messages for spam/abuse.  On smaller devices like the esp32 '
      'without memory card it can store about 4000 messages on the weakest '
      'model.  The raspberry pi at X3PTZM is archiving half million '
      'misc messages (e.g. observations, pings) and used abou 50MB so storage '
      'isn\'t an issue.';
  final head = XprsPacket.parse(
      't:message f:X1WATT ts:2026-12-01_20:11:23 r:4fb3d2')!;

  test('the publisher signs a whole packet of ours, never a part', () {
    expect(xprsSignsByDefault(XprsPacket.parse('$head m:short')!), isTrue);
    expect(xprsSignsByDefault(XprsPacket.parse('$head n:1/4 m:first')!), isFalse);
    expect(xprsSignsByDefault(xprsSign(XprsPacket.parse('$head m:x')!, key)), isFalse,
        reason: 'signed already');
  });

  test('a split post leaves the sender with one signature, on the last part, '
      'and rejoins into the message the sender named', () {
    final built = xprsBuildDirect(head: head, text: text, private: false, signingKey: key);
    expect(built.packets.length, greaterThan(1));
    // What goes on the air: each part as the publisher would sign it.
    final aired = [
      for (final p in built.packets) xprsSignsByDefault(p) ? xprsSign(p, key) : p
    ];
    for (var i = 0; i < aired.length - 1; i++) {
      expect(aired[i].has('sig'), isFalse, reason: 'part ${i + 1} signed on its own');
    }
    expect(aired.last.has('sig'), isTrue);

    // A receiver: the parts in any order, rejoined.
    final table = XprsPartTable();
    XprsReassembled? whole;
    for (final p in aired.reversed) {
      whole = table.offer(p, clear: p['m'] ?? '') ?? whole;
    }
    expect(whole, isNotNull);
    expect(whole!.text, text, reason: 'every word, the breaks kept');
    expect(xprsIdentifier(whole.packet), xprsIdentifier(built.identityPacket!),
        reason: 'the sender and every receiver name the same message');
    final signed = whole.packet.with_('sig', whole.sig!);
    expect(xprsVerify(signed, XprsCrypto.publicKeyXOnly(key)), XprsSigState.verified);
  });
}
