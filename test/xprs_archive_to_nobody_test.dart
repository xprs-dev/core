// What was sent to nobody is read on (toc, type, pts): a file with much mail
// and few posts gave up its posts by walking all the mail.
import 'dart:io';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

void main() {
  test('few posts among much mail: the same rows, and no walk', () {
    final dir = Directory.systemTemp.createTempSync('xprs-to-nobody');
    final a = XprsArchive.instance..init('${dir.path}/a.zx');
    addTearDown(() {
      a.close();
      dir.deleteSync(recursive: true);
    });
    final t0 = DateTime.utc(2026, 11, 23, 10);
    const n = 30000;
    for (var i = 0; i < n; i++) {
      final at = t0.add(Duration(seconds: i));
      final ts = at.toIso8601String().substring(0, 19).replaceFirst('T', '_');
      final post = i % 3000 == 7;
      a.admit(
          XprsPacket.parse('t:status f:X1N${i % 7} '
              '${post ? '' : 'd:X1DEST '}ts:$ts m:${post ? 'post' : 'mail'} $i')!,
          bearer: 'lan',
          nowMs: at.millisecondsSinceEpoch);
    }
    a.flush();
    expect(a.callTypeIndexReady, isTrue);
    List<String> ask(int limit) => [
          for (final r in a.query(
              types: const ['status'], to: const [''], limit: limit))
            '${r['wire']}'.split(' m:').last
        ];
    ask(3); // the code and the pages are warm
    final sw = Stopwatch()..start();
    final got = ask(100);
    final ms = sw.elapsedMilliseconds;
    expect(got, [for (var k = 9; k >= 0; k--) 'post ${k * 3000 + 7}']);
    printOnFailure('took $ms ms');
    expect(ms, lessThan(60));
    // Every type still answers with a time window and with several types.
    expect(
        a.query(
            types: const ['status', 'message'],
            to: const [''],
            sinceMs: t0.add(const Duration(seconds: 20000)).millisecondsSinceEpoch,
            limit: 100).length,
        3);
  });
}
