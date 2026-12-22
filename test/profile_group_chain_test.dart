// A group's name signed after its founding is checked against the group's
// chain (10.1). When the archive is read before the chain is known, the
// name is held back until the chain arrives, not dropped for good: n5 showed
// folders by their founding names after a start (2026-12-22).

import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_group_act.dart';
import 'package:xprs_core/src/services/xprs/xprs_groups.dart';
import 'package:xprs_core/src/services/xprs/xprs_vocab.dart';
import 'package:xprs_core/src/services/xprs/xprs_profiles.dart';

import 'support/founded_group.dart';

void main() {
  tearDown(() {
    XprsProfiles.instance.identityRows = null;
    XprsGroups.instance.clear();
  });

  test('a later name stands once the group chain arrives', () async {
    final a = TestPerson('X2KARM');
    final g = TestGroup.found(a, nick: 'Espa');
    final at = xprsParseTs(g.founding['ts'])!;
    final named = XprsGroupAct.named(
        group: g.call,
        npub: a.npub,
        scalar: a.d,
        nick: 'Teoria da conspiração',
        nowMs: at + 60000)!;
    // A start: the profiles read the archive before the groups know the
    // founding.
    XprsGroups.instance.clear();
    XprsProfiles.instance.identityRows = (c) => c == g.call
        ? [
            {'from': g.call, 'wire': named.encode(), 'sig': ''},
            {'from': g.call, 'wire': g.founding.encode(), 'sig': ''},
          ]
        : const [];
    expect(XprsProfiles.instance.nickFor(g.call), isNot('Teoria_da_conspiração'));
    XprsGroups.instance.offerIdentity(g.founding);
    await pumpEventQueue();
    expect(XprsProfiles.instance.nickFor(g.call), 'Teoria_da_conspiração');
  });
}
