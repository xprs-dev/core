// What `ls` shows under /chat: the groups of the person who logged in, their
// folders inside them, and nothing of anybody else.
import 'package:test/test.dart';
import 'package:xprs_core/src/services/terminal/term_shell.dart';
import 'package:xprs_core/src/services/terminal/term_tree.dart';
import 'package:xprs_core/src/services/xprs/xprs_groups.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_vocab.dart';

import 'support/founded_group.dart';

void main() {
  setUp(() => XprsGroups.instance.clear());

  test('groups by nick, folders inside, two of one name by callsign', () async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final a = TestPerson('X2KARM');
    final m = TestPerson('X1MEMB');
    const hold = [kTestWitness];
    final groups = XprsGroups.instance;
    groups.isOurs = (c) => c == kTestWitness;
    groups.keyResolver = (c) => c == m.call ? m.pub : null;
    TestGroup found(String nick, int ago) =>
        TestGroup.found(a, nick: nick, hold: hold, nowMs: now - ago);
    void join(TestGroup g) {
      final grant = g.act('grant:${m.call}', xprsNowTs(now - 1800000));
      expect(groups.offer(grant), isTrue);
      expect(
          groups.offer(m.sign('t:moderate f:${m.call} d:${g.call} '
              'ts:${xprsNowTs(now - 1700000)} accept:member r:${xprsIdentifier(grant)}')),
          isTrue);
    }

    final club = found('Radio club', 7200000);
    final bands = found('Bands', 7100000);
    final one = found('Family', 7000000), two = found('Family', 6900000);
    found('Not mine', 6800000);
    join(club);
    join(one);
    join(two);
    expect(
        groups.offer(club.act('grant:${bands.call} role:sub', xprsNowTs(now - 1600000))),
        isTrue);

    final t = XprsTermTree('x1memb');
    expect((await t.list([]))!.map((e) => e.name), ['chat']);
    final chat = (await t.list(['chat']))!;
    expect(chat.map((e) => e.name).toSet(), {'Radio_club', one.call, two.call});
    expect(chat.every((e) => e.dir), isTrue);
    expect((await t.list(['chat', 'Radio_club']))!.single.name, 'Bands');
    expect(await t.list(['chat', 'Radio_club', 'Bands']), isEmpty);
    expect(t.callAt(['chat', 'Radio_club', 'Bands']), bands.call);
    expect(await t.list(['chat', 'Not_mine']), isNull);
    expect(await XprsTermTree('X1OUTS').list(['chat']), isEmpty);

    // Through the shell, as it is typed.
    final out = StringBuffer();
    final sh = TermShell(
        user: 'X1MEMB', host: 'X3HOST', tree: t, out: out.write, exit: () {});
    await sh.run('cd chat/Radio_club');
    await sh.run('ls');
    expect(out.toString(), 'Bands/\r\n');
  });
}
