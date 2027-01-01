// How often peers are asked for old posts, for the whole app: without it a
// round of twelve questions left every five seconds while any wapp was open
// (TANK2, 2027-01-01).
import 'package:test/test.dart';
import 'package:xprs_core/src/services/social/backfill_pace.dart';

void main() {
  const min = 60000;

  test('a round that brought nothing makes the next wait longer, to half an hour', () {
    final p = BackfillPace();
    expect(p.mayAsk('activity', 0), isTrue);
    p.round('activity', 0, got: 0);
    expect(p.mayAsk('activity', min - 1), isFalse);
    expect(p.mayAsk('activity', min), isTrue);
    p.round('activity', min, got: 0);
    expect(p.mayAsk('activity', 2 * min), isFalse);
    expect(p.mayAsk('activity', 3 * min), isTrue);
    for (var i = 0; i < 20; i++) {
      p.round('activity', 0, got: 0);
    }
    expect(p.mayAsk('activity', 30 * min - 1), isFalse);
    expect(p.mayAsk('activity', 30 * min), isTrue);
  });

  test('an answer ends the wait, and topics and peers are apart', () {
    final p = BackfillPace()
      ..round('a', 0, got: 0)
      ..round('a', min, got: 3)
      ..peer('a', 'p1', 0, got: 0);
    expect(p.mayAsk('a', min), isTrue);
    expect(p.mayAsk('b', 0), isTrue);
    expect(p.mayAskPeer('a', 'p1', 1), isFalse);
    expect(p.mayAskPeer('a', 'p2', 1), isTrue);
    expect(p.mayAskPeer('b', 'p1', 1), isTrue);
  });

  test('a new way out asks again; a silent peer keeps its pause', () {
    final p = BackfillPace()
      ..round('a', 0, got: 0)
      ..peer('a', 'p1', 0, got: 0)
      ..forgetRounds();
    expect(p.mayAsk('a', 1), isTrue);
    expect(p.mayAskPeer('a', 'p1', 1), isFalse);
  });

  test('bounded: the oldest is forgotten', () {
    final p = BackfillPace();
    for (var i = 0; i < 5000; i++) {
      p.peer('a', 'p$i', 0, got: 0);
    }
    expect(p.mayAskPeer('a', 'p0', 1), isTrue);
    expect(p.mayAskPeer('a', 'p4999', 1), isFalse);
  });
}
