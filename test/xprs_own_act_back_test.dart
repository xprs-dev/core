// A member whose copy of a group was lost (a reinstall, a new device of
// theirs) gets its own acceptance back from the group's archive. Dropped as
// an echo, the member stayed "invited" and was asked to join again
// (Embaixada, 2026-12-22).
import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_groups.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_ingest.dart';
import 'package:xprs_core/src/services/xprs/xprs_vocab.dart';

import 'support/founded_group.dart';

void main() {
  setUp(() => XprsGroups.instance.clear());
  tearDown(() => XprsArchive.instance.selfCallsign = '');

  test("our own acceptance, served back by the group's archive, counts",
      () {
    final now = DateTime.now().millisecondsSinceEpoch;
    final a = TestPerson('X2KARM');
    final m = TestPerson('X1MEMB');
    final g = TestGroup.found(a,
        nick: 'Bridge', hold: const [kTestWitness], nowMs: now - 7200000);
    final groups = XprsGroups.instance;
    groups.keyResolver = (c) => c == m.call ? m.pub : null;
    XprsArchive.instance.selfCallsign = m.call;
    final grant = g.act('grant:${m.call}', xprsNowTs(now - 1800000));
    expect(groups.offer(grant), isTrue);
    expect(groups.mayPostNow(g.call, m.call), isFalse, reason: 'invited');

    final accept = m.sign('t:moderate f:${m.call} d:${g.call} '
        'ts:${xprsNowTs(now - 1700000)} accept:member '
        'r:${xprsIdentifier(grant)}');
    XprsIngest.reticulum(kTestWitness,
        Uint8List.fromList(utf8.encode('${accept.encode()} via:$kTestWitness')));
    expect(groups.mayPostNow(g.call, m.call), isTrue);
  });
}
