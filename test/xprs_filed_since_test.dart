// What was filed since a place (XprsArchive.filedSince, hal_xprs_history
// `after`): a reader that keeps its place reads each row once, whatever its
// time of writing, and is told when the archive does not know the place.
import 'dart:io';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_wapp_answers.dart';

void main() {
  late Directory dir;
  final a = XprsArchive.instance;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('filed-since');
    a.init('${dir.path}/archive.zx');
  });
  tearDown(() {
    a.close();
    dir.deleteSync(recursive: true);
  });

  void pkt(String type, String from, String time, String rest) => a.admit(
      XprsPacket.parse('t:$type f:$from ts:2026-11-22_$time $rest')!,
      bearer: 'lan');

  test('each row once, in the order filed, late ones too', () {
    final start = a.filedSince(-1);
    expect(start.reset, isTrue);
    pkt('status', 'X1AAA', '10:00:00', 'm:one');
    pkt('observation', 'X3BBB', '10:00:01', 'uptime:5');
    pkt('status', 'X1AAA', '10:00:02', 'm:two');
    a.flush();
    final first = a.filedSince(start.next, types: ['status']);
    expect([for (final r in first.rows) r['type']], ['status', 'status']);
    expect(first.more, isFalse);
    expect(a.filedSince(first.next, types: ['status']).rows, isEmpty);
    // Written long ago, filed now.
    pkt('status', 'X1AAA', '08:00:00', 'm:late');
    a.flush();
    final late_ = a.filedSince(first.next, types: ['status']);
    expect(late_.rows, hasLength(1));
    expect(late_.rows.single['wire'], contains('m:late'));
    // The same post heard again is no news.
    pkt('status', 'X1AAA', '08:00:00', 'm:late');
    a.flush();
    expect(a.filedSince(late_.next, types: ['status']).rows, isEmpty);
  });

  test('in pieces, and past rows of other types', () {
    for (var i = 0; i < 9; i++) {
      pkt('status', 'X1AAA', '10:00:0$i', 'm:s$i');
      pkt('observation', 'X3BBB', '10:01:0$i', 'uptime:$i');
    }
    a.flush();
    var at = 0;
    final got = <String>[];
    var asks = 0;
    while (true) {
      final r = a.filedSince(at, types: ['status'], limit: 4, walk: 5);
      got.addAll([for (final x in r.rows) '${x['wire']}'.split('m:').last]);
      at = r.next;
      asks++;
      if (!r.more) break;
    }
    expect(got, [for (var i = 0; i < 9; i++) 's$i']);
    expect(asks, lessThan(8));
  });

  test('a wapp is given the place, and an unknown one is said', () {
    pkt('status', 'X1AAA', '10:00:00', 'm:one');
    a.flush();
    final r = xprsWappAnswer(
        XprsHistoryAsk.parse('{"after":0,"types":["status"],"limit":60}'));
    expect((r.first['packet'] as Map)['m'], 'one');
    expect(r.last, {'next': 1, 'more': false, 'reset': false});
    final far = xprsWappAnswer(XprsHistoryAsk.parse('{"after":999}'));
    expect(far, [
      {'next': 1, 'more': false, 'reset': true}
    ]);
    // Without a place: the newest, as ever.
    expect(xprsWappAnswer(XprsHistoryAsk.parse('{"limit":5}')).last.containsKey('next'), isFalse);
  });
}
