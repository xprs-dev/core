// The owner's "clear other people's messages" (station API, cmd:zstore
// zd:clear=others): only strangers' undirected traffic goes. What the
// station said, what its owners follow, identities and mail held for
// somebody away stay; the shares say so from the counters.
import 'dart:io';

import 'package:reticulum/reticulum.dart' show Tier;
import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

void main() {
  late Directory dir;
  final a = XprsArchive.instance;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('xprs-clear');
    a.init('${dir.path}/archive.zx');
  });
  tearDown(() {
    a.close();
    dir.deleteSync(recursive: true);
  });

  void pkt(String type, String from, String time, String rest,
          {Tier tier = Tier.stranger}) =>
      a.admit(XprsPacket.parse('t:$type f:$from ts:2026-11-29_$time $rest')!,
          bearer: 'lan', own: from == 'X1MEME', tier: tier);

  test('only strangers\' undirected messages go', () async {
    pkt('message', 'X1MEME', '10:00:00', 'm:my own words', tier: Tier.self);
    pkt('message', 'X1FRND', '10:00:01', 'm:a friend', tier: Tier.followed);
    pkt('message', 'X1STRA', '10:00:02', 'm:a stranger');
    pkt('message', 'X1STRB', '10:00:03', 'm:another stranger');
    pkt('message', 'X1STRA', '10:00:04', 'd:X1AWAY m:for somebody away');
    pkt('identity', 'X1STRC', '10:00:05', 'idtype:email data:c@example.org');
    a.flush();
    final before = a.shares();
    expect(before['others']![0], 2);
    expect(before['mail']![0], 1);
    final all = a.dataCount;
    await a.clearStrangers();
    final after = a.shares();
    expect(after['others'], [0, 0]);
    expect(after['mail']![0], 1, reason: 'mail held for somebody stays');
    expect(after['mine'], before['mine']);
    expect(after['followed'], before['followed']);
    expect(a.dataCount, all - 2, reason: 'the identity stays too');
  });
}
