/*
 * What a station carries for somebody else over Bluetooth (XprsMailbox
 * .worthCarrying): what a person said to a person, and nothing of the
 * machinery between two stations. A bench pair held 1,352 rows of asks,
 * answers and file pieces and not one message (performance.md 8.37).
 */
import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_mailbox.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

bool carried(String wire) => XprsMailbox.worthCarrying(XprsPacket.parse(wire)!);

void main() {
  test('what a person said is carried', () {
    expect(carried('t:message f:X1A67X d:X1RD89 ts:2026-12-09_10:00:00 m:hi'),
        isTrue);
    expect(carried('t:receipt f:X1RD89 d:X1A67X ts:2026-12-09_10:01:00 r:ab12'),
        isTrue);
    expect(
        carried('t:file f:X1A67X d:X1RD89 ts:2026-12-09_10:00:00 '
            'file:nYxKzGm4vT2pQ8dW5jR7cL0aFbNs9hUe3oXiC6EkM1w.jpg size:2048'),
        isTrue,
        reason: "a picture's description");
  });

  test('asks, answers and file pieces are not', () {
    expect(
        carried('t:command f:X18RXT d:X3KPQE ts:2026-12-09_10:00:00 '
            'cmd:history kind:identity,message only:X5NNW3'),
        isFalse,
        reason: "a stranger's history ask");
    expect(
        carried('t:command f:X1EPZ2 d:X1WATT ts:2026-12-09_10:00:00 '
            'cmd:file file:nYxKzGm4vT2pQ8dW5jR7cL0aFbNs9hUe3oXiC6EkM1w.jpg'),
        isFalse);
    expect(carried('t:result f:X3XZTZ d:X1WATT ts:2026-12-09_10:00:00 code:404'),
        isFalse);
    expect(
        carried('t:request f:X1QZ3N d:X3RLY7 ts:2026-12-09_10:00:00 '
            'q:mail only:X1QZ3N'),
        isFalse);
    expect(
        carried('t:file f:X1A67X d:X1RD89 ts:2026-12-09_10:00:00 '
            'file:nYxKzGm4vT2pQ8dW5jR7cL0aFbNs9hUe3oXiC6EkM1w.jpg off:96 b:AAAA'),
        isFalse,
        reason: 'a piece of a file');
  });
}
