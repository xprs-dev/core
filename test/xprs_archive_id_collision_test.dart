// Six characters of hash name a packet among one author's (XPRS.md 5), not
// among every row of a large archive. Two packets of different authors that
// share an identifier are two packets: the better shelf keeps the id, then
// the newer. Before, the row already there won and a group rename filed on
// n5 was lost to somebody's old command (2026-12-22).
import 'dart:io';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:reticulum/reticulum.dart' show Tier;
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

/// Two packets of two authors with one identifier, found by birthday search.
(XprsPacket, XprsPacket) _collision() {
  final seen = <String, XprsPacket>{};
  for (var i = 0;; i++) {
    final mine = XprsPacket.parse(
        't:identity f:X5MINE ts:2026-12-22_09:07:28 nick:Name_$i')!;
    final theirs = XprsPacket.parse(
        't:command f:X1THEM d:X3OTHR ts:2026-12-18_04:24:17 cmd:history since:$i')!;
    for (final (p, other) in [(mine, 'X1THEM'), (theirs, 'X5MINE')]) {
      final id = xprsIdentifier(p);
      final hit = seen[id];
      if (hit != null && hit['f'] == other) {
        return p['f'] == 'X5MINE' ? (p, hit) : (hit, p);
      }
      seen[id] = p;
    }
  }
}

void main() {
  late Directory dir;
  final a = XprsArchive.instance;
  final pair = _collision();

  setUp(() {
    dir = Directory.systemTemp.createTempSync('xprs-collide');
    a.init('${dir.path}/a.zx');
  });
  tearDown(() {
    a.close();
    dir.deleteSync(recursive: true);
  });

  List<String> held() => [
        for (final r in a.query(id: xprsIdentifier(pair.$1), limit: 4))
          '${r['wire']}'.split(' ')[1],
      ];

  test('our newer packet takes the id from a stranger older one', () {
    a.admit(pair.$2, bearer: 'lan', tier: Tier.stranger);
    a.flush();
    a.admit(pair.$1, bearer: 'lan', own: true);
    a.flush();
    expect(held(), ['f:X5MINE']);
  });

  test('a stranger packet does not take the id from ours', () {
    a.admit(pair.$1, bearer: 'lan', own: true);
    a.flush();
    a.admit(pair.$2, bearer: 'lan', tier: Tier.stranger);
    a.flush();
    expect(held(), ['f:X5MINE']);
    expect(a.idCollisions, greaterThan(0));
  });

  test('the same packet heard twice is still one row', () {
    a.admit(pair.$1, bearer: 'lan', own: true);
    a.admit(pair.$1, bearer: 'ble', own: true);
    a.flush();
    expect(held(), ['f:X5MINE']);
  });
}
