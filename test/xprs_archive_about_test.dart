// What a few people said or were sent (XPRS.md 12.9.9): the question a
// partner archive asks about the people both hold for. As one OR it walked
// every message of the window, 550 ms for one row on a phone (TANK2,
// 2026-12-26); an index range per person, side and type gives the same rows.
import 'dart:io';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

void main() {
  late Directory dir;
  final a = XprsArchive.instance;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('xprs-about');
    a.init('${dir.path}/archive.zx');
  });
  tearDown(() {
    a.close();
    dir.deleteSync(recursive: true);
  });

  void pkt(String type, String from, String time, String rest) => a.admit(
      XprsPacket.parse('t:$type f:$from ts:2026-11-22_$time $rest')!,
      bearer: 'lan');

  String two(int n) => n.toString().padLeft(2, '0');

  test('the index gives the rows the walk gives, newest first, each once', () {
    for (var i = 0; i < 120; i++) {
      pkt('message', 'X1OTHR', '10:${two(i ~/ 60)}:${two(i % 60)}', 'm:n $i');
    }
    pkt('message', 'X1ANNA', '09:00:00', 'm:from Anna');
    pkt('message', 'X1OTHR', '09:10:00', 'd:X1ANNA m:to Anna');
    pkt('message', 'X1ANNA', '09:20:00', 'd:X1BERT m:both of them');
    pkt('status', 'X1BERT', '11:00:00', 'm:a status');
    pkt('reaction', 'X1BERT', '11:10:00', 'r:abcdef add:like');
    pkt('message', 'X1BERT', '08:00:00', 'm:before the window');
    a.flush();

    const types = ['message', 'moderate', 'status', 'mailbox', 'file'];
    final since = DateTime.utc(2026, 11, 22, 8, 30).millisecondsSinceEpoch;
    List<Object?> ask(Set<String> who, {int limit = 48}) => [
          for (final r in a.query(
              types: types, about: who, sinceMs: since, limit: limit))
            r['wire']
        ];

    a.aboutAsks = 0;
    final byIndex = ask({'X1ANNA', 'X1BERT'});
    expect(a.aboutAsks, 1, reason: 'answered from the index');
    // Enough people nobody heard of, and the same question is one walk.
    final byWalk = ask({
      'X1ANNA', 'X1BERT', //
      for (var i = 0; i < 40; i++) 'X1N${two(i)}Z'
    });
    expect(a.aboutAsks, 1, reason: 'many people: one statement');

    expect(byIndex, byWalk);
    expect([for (final w in byIndex) '$w'.split(' m:').last],
        ['a status', 'both of them', 'to Anna', 'from Anna']);
    expect(ask({'X1ANNA', 'X1BERT'}, limit: 2), byIndex.take(2));
  });
}
