import 'dart:io';
import 'dart:math';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/storage/store_db.dart';

/// How long "which gateway brought whom in" holds the isolate on a large
/// archive: 320,000 packets, and 2,000 nodes of another network that said
/// something today, ten packets each, through three gateways.
Future<void> main() async {
  final dir = Directory('${Platform.environment['HOME']}/build-scratch/broughttime');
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
  const ins = 'INSERT INTO packets(id,ts,pts,type,fromc,toc,bearer,last,wire) VALUES(?,?,?,?,?,?,?,?,?)';
  for (var b = 0; b < n; b += 10000) {
    db.transaction(() {
      for (var i = b; i < b + 10000; i++) {
        final f = c(i.isEven ? 3 : 1, rnd.nextInt(6000)), pts = now - rnd.nextInt(1 << 30) * 5;
        db.execute(ins, [
          i.toRadixString(16).padLeft(6, '0'), pts, pts, 'message', f, '', 'rns', pts,
          't:message f:$f ts:2026-12-20_10:00:00 m:some words that are said here $i sig:${'a' * 60}'
        ]);
      }
    });
  }
  const gates = ['X3GATE', 'X3OTHER', 'X3THIRD'];
  db.transaction(() {
    for (var i = 0; i < 2000; i++) {
      final f = 'MT${i.toRadixString(16).padLeft(8, '0').toUpperCase()}';
      var newest = 0;
      for (var k = 0; k < 10; k++) {
        final pts = now - rnd.nextInt(80000000);
        if (pts > newest) newest = pts;
        final g = gates[(i + k % 2) % 3];
        db.execute(ins, [
          'm${i}_$k', pts, pts, 'message', f, '', 'lan', pts,
          't:message f:$f ts:2026-12-20_10:00:00 scope:regional zmid:$i$k m:words of a node $i via:$g,X3HOME'
        ]);
      }
      db.execute('INSERT OR REPLACE INTO newest(fromc,pts) VALUES(?,?)', [f, newest]);
      db.execute('INSERT OR REPLACE INTO said(fromc,pts) VALUES(?,?)', [f, newest]);
    }
  });
  db.execute('DELETE FROM fixes');
  db.execute('DELETE FROM brought');
  db.dispose();
  a.init(path);
  final f = Stopwatch()..start();
  a.flush();
  print('first flush (prune and the one-time fills): ${f.elapsedMilliseconds} ms');
  await Future<void>.delayed(const Duration(seconds: 2));
  print('file ${File(path).lengthSync() >> 20} MB');
  for (var k = 0; k < 4; k++) {
    final sw = Stopwatch()..start();
    final r = a.broughtBy(now - 86400000);
    final two = r.values.where((e) => e.length > 1).length;
    print('broughtBy: ${r.length} nodes, $two heard by two gateways, ${sw.elapsedMilliseconds} ms');
  }
  exit(0);
}
