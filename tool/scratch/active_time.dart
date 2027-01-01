import 'dart:io';
import 'dart:math';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/storage/store_db.dart';

/// How long "who was active in 24 h" holds the isolate on a large archive:
/// 320,000 packets, 2,400 authors of the day, about 480 from other networks.
Future<void> main() async {
  final dir = Directory('${Platform.environment['HOME']}/build-scratch/activetime');
  if (dir.existsSync()) dir.deleteSync(recursive: true);
  dir.createSync(recursive: true);
  final path = '${dir.path}/a.zx';
  final a = XprsArchive.instance;
  a.init(path);
  a.close();
  final db = openStoreDb(path, autoCompact: false);
  final now = DateTime.now().millisecondsSinceEpoch, rnd = Random(1);
  String c(int k, int i) => 'X$k${(i + 1000).toRadixString(36).toUpperCase().padLeft(4, '0')}';
  const n = 320000;
  for (var b = 0; b < n; b += 10000) {
    db.transaction(() {
      for (var i = b; i < b + 10000; i++) {
        final f = c(i.isEven ? 3 : 1, rnd.nextInt(6000)), pts = now - rnd.nextInt(1 << 30) * 5;
        db.execute('INSERT INTO packets(id,ts,pts,type,fromc,toc,bearer,last,wire) VALUES(?,?,?,?,?,?,?,?,?)', [
          i.toRadixString(16).padLeft(6, '0'), pts, pts, 'message', f, '', 'rns', pts,
          't:message f:$f ts:2026-12-20_10:00:00 m:some words that are said here $i sig:${'a' * 60}'
        ]);
      }
    });
  }
  db.transaction(() {
    for (var i = 0; i < 12000; i++) {
      final day = i % 5 == 0;
      final pts = now - (day ? rnd.nextInt(80000000) : 90000000 + rnd.nextInt(1 << 30));
      String f = c(i.isEven ? 3 : 1, i);
      if (day && i % 25 == 0) {
        if (i % 50 == 0) {
          f = 'CT${i}XY';
          db.execute('INSERT OR REPLACE INTO carried(fromc,net,pts,sim) VALUES(?,?,?,?)', [f, 'aprs', pts, 0]);
        } else {
          f = 'MT${i.toRadixString(16).padLeft(8, '0').toUpperCase()}';
        }
      }
      db.execute('INSERT OR REPLACE INTO newest(fromc,pts) VALUES(?,?)', [f, pts]);
    }
  });
  db.execute('DELETE FROM fixes');
  db.execute('DELETE FROM said');
  db.dispose();
  a.init(path);
  final f = Stopwatch()..start();
  a.flush();
  print('first flush (prune and the one-time fill of said): ${f.elapsedMilliseconds} ms');
  await Future<void>.delayed(const Duration(seconds: 2));
  print('file ${File(path).lengthSync() >> 20} MB');
  for (var k = 0; k < 4; k++) {
    final sw = Stopwatch()..start();
    final r = a.activeSince(now - 86400000);
    print('activeSince: ${r.length} rows, ${r.where((e) => e.net.isNotEmpty).length} carried, ${sw.elapsedMilliseconds} ms');
  }
  exit(0);
}
