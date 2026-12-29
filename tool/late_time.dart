// What an ask costs on 320,000 packets, a tenth of the talk listed as come
// late: `dart tool/late_time.dart`. The list must read as an index range.
import 'dart:io';
import 'dart:math';

import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/storage/store_db.dart';

void main() {
  final dir = Directory.systemTemp.createTempSync('late-time');
  final path = '${dir.path}/a.zx';
  final a = XprsArchive.instance..init(path);
  a.close();
  final db = openStoreDb(path, autoCompact: false);
  final now = DateTime.now().millisecondsSinceEpoch, rnd = Random(1);
  var listed = 0;
  for (var b = 0; b < 320000; b += 10000) {
    db.transaction(() {
      for (var i = b; i < b + 10000; i++) {
        final k = rnd.nextInt(1000);
        final type = k < 500
            ? 'command'
            : k < 850
                ? 'observation'
                : 'message';
        final pts = now - rnd.nextInt(1 << 30) * 5;
        final isLate = type == 'message' && rnd.nextInt(10) == 0;
        final at = isLate ? min(now, pts + rnd.nextInt(5 * 86400000)) : pts;
        final id = i.toRadixString(16).padLeft(6, '0');
        db.execute(
            'INSERT INTO packets(id,ts,pts,type,fromc,toc,bearer,last,wire) '
            'VALUES(?,?,?,?,?,?,?,?,?)',
            [
              id, at, pts, type, 'X1AAAA', '', 'rns', at,
              't:$type f:X1AAAA ts:2026-12-20_10:00:00 m:words $i'
            ]);
        if (isLate && now - at < XprsArchive.lateKept.inMilliseconds) {
          listed++;
          db.execute('INSERT INTO late(id,type,at,pts) VALUES(?,?,?,?)',
              [id, type, at, pts]);
        }
      }
    });
  }
  db.dispose();
  a.init(path);
  stdout.writeln(
      '${File(path).lengthSync() >> 20} MB, $listed listed as come late');
  for (final (name, back) in [
    ('ten minutes', 600000),
    ('ten minutes, again', 600000),
    ('a day', 86400000),
    ('a week', 7 * 86400000),
    ('a month', 30 * 86400000),
  ]) {
    final sw = Stopwatch()..start();
    final n = a
        .cameLate(
            fromMs: now - back,
            beforeMs: now - back,
            types: const ['message'],
            limit: 32)
        .length;
    final ms = sw.elapsedMicroseconds / 1000;
    sw.reset();
    a.query(
        sinceMs: now - back,
        types: const ['message'],
        mailFor: 'X1SELF',
        limit: 13);
    stdout.writeln('since $name: $n came late in $ms ms; '
        'the page itself ${sw.elapsedMicroseconds / 1000} ms');
  }
  a.close();
  dir.deleteSync(recursive: true);
  exit(0);
}
