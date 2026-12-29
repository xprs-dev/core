// The cards of other archives that an archive gives (XPRS.md 12.9, 13.0.5) are
// taken in slices: three hundred in one go held the drawing thread of a phone.
import 'dart:async';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/mesh/mesh_service.dart';
import 'package:xprs_core/src/services/xprs/xprs_ingest.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

void main() {
  test('the thread has its turns between the cards, and keys come first', () async {
    String card(String type, int i) => XprsPacket.of({
          't': type,
          'f': 'X3${(1000 + i).toRadixString(36).toUpperCase().padLeft(4, '0')}',
          'ts': '2026-12-29_10:00:00',
          if (type == 'service') 'serve': 'archive',
          if (type == 'identity') 'k': 'npub1xyz',
        }).encode();
    final heard = <String>[];
    void on(XprsPacket p) => heard.add(p.type);
    XprsIngest.heardListeners.add(on);
    addTearDown(() => XprsIngest.heardListeners.remove(on));
    var turns = 0, done = false;
    void tick() {
      if (done) return;
      turns++;
      Timer.run(tick);
    }

    Timer.run(tick);
    final n = await MeshService.takeCards(
        'X3AAAA',
        [
          for (var i = 0; i < 120; i++) ...[card('service', i), card('identity', i)],
          card('message', 1),
          'not a packet',
          7,
        ],
        sliceMs: 0);
    done = true;
    expect(n, 120);
    expect(turns, greaterThan(200), reason: 'one turn after each');
    expect(heard, isNot(contains('message')));
    if (heard.contains('service') && heard.contains('identity')) {
      expect(heard.indexOf('service'), greaterThan(heard.lastIndexOf('identity')));
    }
  });
}
