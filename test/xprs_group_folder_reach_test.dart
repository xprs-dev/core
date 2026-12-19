// A folder (XPRS.md 10.2) keeps its messages with the archivers its group
// chose: whoever is in the group asks those archivers for the folder too,
// and keeps what is said in it, with no invitation folder by folder.
import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_groups.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_vocab.dart';

import 'support/founded_group.dart';

void main() {
  setUp(() => XprsGroups.instance.clear());

  test('a member of the group asks its archivers for its folders and keeps '
      'their messages', () {
    final now = DateTime.now().millisecondsSinceEpoch;
    final a = TestPerson('X2KARM');
    final m = TestPerson('X1MEMB');
    const hold = [kTestWitness, 'X3HOLD'];
    final g = TestGroup.found(a, nick: 'Bridge', hold: hold, nowMs: now - 7200000);
    final f = TestGroup.found(a, nick: 'Bands', hold: hold, nowMs: now - 3600000);
    final groups = XprsGroups.instance;
    groups.isOurs = (c) => c == kTestWitness;
    groups.keyResolver = (c) => c == m.call ? m.pub : null;
    final grant = g.act('grant:${m.call}', xprsNowTs(now - 1800000));
    expect(groups.offer(grant), isTrue);
    expect(
        groups.offer(m.sign('t:moderate f:${m.call} d:${g.call} '
            'ts:${xprsNowTs(now - 1700000)} accept:member r:${xprsIdentifier(grant)}')),
        isTrue);
    expect(groups.offer(g.act('grant:${f.call} role:sub', xprsNowTs(now - 1600000))),
        isTrue);

    final pairs = groups.witnessPairs(m.call);
    expect(pairs, contains((group: g.call, peer: 'X3HOLD')));
    expect(pairs, contains((group: f.call, peer: 'X3HOLD')));
    final said = XprsPacket.parse('t:message f:TG512345678 d:${f.call} '
        'ts:${xprsNowTs(now - 60000)} zmid:5234567890-21 m:words via:X2KARM')!;
    expect(groups.concernsUs(said, m.call), isTrue);
    // A folder whose founding is not here yet is asked of the group's
    // archivers all the same: they hand the founding back with the rest.
    expect(groups.offer(g.act('grant:X5LATE role:sub', xprsNowTs(now - 1500000))),
        isTrue);
    expect(groups.witnessPairs(m.call),
        contains((group: 'X5LATE', peer: 'X3HOLD')));
    expect(groups.keptWith('X5LATE'), hold);
    expect(groups.keeps('X5LATE'), isTrue);
    expect(groups.keeps('X5NONE'), isFalse);
    expect(groups.foldersUnder([g.call]), containsAll([f.call, 'X5LATE']));
    expect(groups.foldersUnder(['X5OTHR']), isEmpty);
    expect(groups.inFolderOf(f.call, m.call), isTrue);
    // And writes in it, as in the group.
    expect(groups.mayPostNow(f.call, m.call), isTrue);
    expect(groups.mayPost(f.call, m.call), isTrue);
    expect(groups.postStands(f.call, m.call, now - 60000), isTrue);
    expect(groups.mayPostNow(f.call, 'X1OUTS'), isFalse);
    expect(groups.inFolderOf(f.call, 'X1OUTS', invited: true), isFalse);
    // Invited to the group (not yet in): its folders are asked for, so what
    // comes back is kept.
    final inv = g.act('grant:X1INVT', xprsNowTs(now - 1400000));
    expect(groups.offer(inv), isTrue);
    expect(groups.concernsUs(said, 'X1INVT'), isTrue);
    // Somebody outside the group is not asked for the folder.
    expect(groups.witnessPairs('X1OUTS').map((p) => p.group), isNot(contains(f.call)));
    expect(groups.concernsUs(said, 'X1OUTS'), isFalse);
  });
}
