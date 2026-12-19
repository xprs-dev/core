// A group states the Telegram group it is (XPRS.md 6.3.3 applied to a group,
// 10.1): signed by its admin, `k:` naming the admin's key, kept under the
// group's callsign. When two groups state the same Telegram group, the one
// founded first is the group (10.6.2), so everybody names the same X5.
import 'package:test/test.dart';
import 'package:xprs_core/src/services/people/xprs_people.dart';
import 'package:xprs_core/src/services/receive/wapp_delivery.dart';
import 'package:xprs_core/src/services/xprs/xprs_groups.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_profiles.dart';
import 'package:xprs_core/src/services/xprs/xprs_publisher.dart';
import 'package:xprs_core/src/services/xprs/xprs_vocab.dart';

import 'support/founded_group.dart';

XprsPacket statement(TestGroup g, TestPerson by, String value, int atMs) =>
    XprsPacket.parse(XprsPublisher.composeIdentityStatement(
      call: g.call,
      idtype: 'telegram',
      values: [value],
      ts: xprsNowTs(atMs),
      signingKey: by.d,
      key: by.npub,
    )!)!;

void main() {
  setUp(() {
    XprsGroups.instance.clear();
  });
  gatewayTests();

  test('the admin states the Telegram group and the group is found by it', () {
    final now = DateTime.now().millisecondsSinceEpoch;
    final a = TestPerson('X2KARM');
    final g = TestGroup.found(a, nick: 'Bridge_test', nowMs: now - 3600000);
    final p = statement(g, a, 'TG1234567890H', now - 60000);
    expect(p['k'], a.npub);
    XprsProfiles.instance.offer(g.call, p);
    expect(XprsPeople.instance.valuesOf(g.call, 'telegram'),
        ['TG1234567890H']);
    expect(XprsGroups.instance.statingGroup('telegram', 'TG1234567890H'),
        g.call);
    expect(XprsGroups.instance.statingGroup('telegram', 'TG1234567890H57'),
        isNull);
  });

  test('a statement signed in the founding second is no second founding', () {
    final a = TestPerson('X2KARM');
    final g = TestGroup.found(a, nick: 'Bands', hold: const [kTestWitness, 'X3HOLD']);
    final at = xprsParseTs(g.founding['ts'])!;
    final p = statement(g, a, 'TG1234567890H19', at);
    expect(p['ts'], g.founding['ts']);
    XprsGroups.instance.offerIdentity(p);
    XprsProfiles.instance.offer(g.call, p);
    expect(XprsGroups.instance.foundingOf(g.call)!.id, xprsIdentifier(g.founding));
    expect(XprsGroups.instance.nickOf(g.call), 'Bands');
    expect(XprsGroups.instance.holdOf(g.call), [kTestWitness, 'X3HOLD']);
  });

  test('somebody who is not the admin states nothing for the group', () {
    final now = DateTime.now().millisecondsSinceEpoch;
    final a = TestPerson('X2KARM');
    final g = TestGroup.found(a, nowMs: now - 3600000);
    final stranger = TestPerson('X1EVIL');
    XprsProfiles.instance
        .offer(g.call, statement(g, stranger, 'TG2234567890H', now - 60000));
    expect(XprsGroups.instance.statingGroup('telegram', 'TG2234567890H'),
        isNull);
  });

  test('two groups stating one Telegram group: the first founded wins', () {
    final now = DateTime.now().millisecondsSinceEpoch;
    final a = TestPerson('X2KARM');
    final b = TestPerson('X1OTHR');
    final older = TestGroup.found(a, nowMs: now - 7200000);
    final newer = TestGroup.found(b, nowMs: now - 3600000);
    XprsProfiles.instance
        .offer(newer.call, statement(newer, b, 'TG3234567890H', now - 60000));
    XprsProfiles.instance
        .offer(older.call, statement(older, a, 'TG3234567890H', now - 30000));
    expect(XprsGroups.instance.statingGroup('telegram', 'TG3234567890H'),
        older.call);
  });

  test('a Telegram group address is a Telegram identity, a topic too', () {
    expect(XprsIdType.normalise('telegram', 'tg1234567890h'), 'TG1234567890H');
    expect(XprsIdType.normalise('telegram', 'TG1234567890H57'),
        'TG1234567890H57');
    expect(XprsIdType.normalise('telegram', 'TG4512345678G'), 'TG4512345678G');
    expect(XprsIdType.normalise('telegram', 'TG1234567890X'), '');
  });
}

// Telegram words carried into the X5 by a gateway (9.11.5): they stand when
// the group states that it is the Telegram group and the gateway may post.
void gatewayTests() {
  test('a gateway member carries Telegram words into the group that states it',
      () {
    final now = DateTime.now().millisecondsSinceEpoch;
    final a = TestPerson('X2KARM');
    final g = TestGroup.found(a, nowMs: now - 3600000, ours: true);
    // Not yet stated: nobody carries Telegram words in.
    expect(
        WappDelivery.groupAuthorMayPost(g.call, 'TG512345678',
            gateway: 'X2KARM'),
        isFalse);
    expect(
        WappDelivery.groupAuthorMayPost(g.call, 'TG512345678',
            ownSession: true),
        isFalse);
    XprsProfiles.instance
        .offer(g.call, statement(g, a, 'TG4234567890H', now - 60000));
    expect(
        WappDelivery.groupAuthorMayPost(g.call, 'TG512345678',
            gateway: 'X2KARM'),
        isTrue);
    // Through this person's own Telegram session: the group states it.
    expect(
        WappDelivery.groupAuthorMayPost(g.call, 'TG512345678',
            ownSession: true),
        isTrue);
    // No gateway named: refused. (A gateway nobody can check against the
    // roster passes, as every author does while the roster is unverified.)
    expect(WappDelivery.groupAuthorMayPost(g.call, 'TG512345678'), isFalse);
  });
}
