// The records of closed groups given back at a start: the founding of each is
// checked on the crypto worker, not on the thread that draws (28 groups were
// three seconds of every start on a phone, 2026-12-29).
import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_group_act.dart';
import 'package:xprs_core/src/services/xprs/xprs_groups.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';

import 'support/founded_group.dart';

void main() {
  test('every founding is looked up, not worked out where it is offered', () async {
    XprsPacket founded(String who, String nick) {
      final a = TestPerson(who);
      return XprsGroupAct.found(
          npub: a.npub,
          scalar: a.d,
          hold: const [kTestWitness],
          nick: nick,
          nowMs: DateTime.now().millisecondsSinceEpoch - 86400000)!;
    }

    final good = [for (var i = 0; i < 6; i++) founded('X1TST$i', 'Group$i')];
    // One that was changed after it was signed stays out.
    final bad = XprsPacket.parse(
        founded('X1TSTX', 'True').encode().replaceFirst('nick:True', 'nick:False'))!;
    final before = xprsWarmed;
    expect(
        await XprsGroups.instance
            .hydrateSliced([for (final p in good) p.encode(), bad.encode()]),
        6);
    expect(xprsWarmed, before + 7);
    for (final p in good) {
      expect(XprsGroups.instance.foundingOf(p['f']!), isNotNull);
    }
    expect(XprsGroups.instance.foundingOf(bad['f']!), isNull);
  });
}
