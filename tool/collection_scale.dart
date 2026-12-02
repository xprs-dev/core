// What a collection made from a big folder costs, as a phone would feel it:
//   dart tool/collection_scale.dart <files> [folder]
// Makes <files> small files (100 per folder) in a temporary folder, or uses
// [folder] as it is, and makes a collection of it. Prints when its progress
// was first told, how fast it looked and read, the versions written, the
// longest pause of this isolate's event loop (what a person feels: the
// isolate that draws), and the most memory the process held.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:xprs_core/src/services/collections/collection_book_io.dart';
import 'package:xprs_core/src/services/collections/collection_follow_io.dart';
import 'package:xprs_core/src/services/collections/collection_shelf_io.dart';
import 'package:xprs_core/src/services/xprs/xprs_group_keys.dart';

Future<void> main(List<String> a) async {
  final n = int.parse(a.isEmpty ? '20000' : a[0]);
  final tmp = Directory.systemTemp.createTempSync('collection_scale_');
  try {
    var folder = a.length > 1 ? a[1] : '';
    if (folder.isEmpty) {
      folder = '${tmp.path}/card';
      final t = Stopwatch()..start();
      for (var i = 0; i < n; i++) {
        final d = Directory('$folder/d${i ~/ 100}');
        if (i % 100 == 0) d.createSync(recursive: true);
        File('${d.path}/f$i.jpg').writeAsStringSync('picture $i');
      }
      print('made $n files in ${t.elapsedMilliseconds} ms');
    }
    XprsGroupKeys.instance.init('${tmp.path}/groups.zx');
    final shelf = XprsCollectionShelf.instance;
    final answered = <String, Completer<void>>{};
    shelf.publish = (topic, json) {
      final j = jsonDecode(json) as Map<String, dynamic>;
      if (j['ready'] is String) answered[j['ready']]?.complete();
      return 1;
    };
    await XprsCollectionFollows.instance.start(path: '${tmp.path}/follows.json');
    await shelf.start(dir: '${tmp.path}/collections');

    final t0 = Stopwatch()..start();
    // The event loop's longest pause: a 2 ms timer noting how late it fires.
    var last = DateTime.now().microsecondsSinceEpoch, worst = 0, over50 = 0;
    final meter = Timer.periodic(const Duration(milliseconds: 2), (_) {
      final now = DateTime.now().microsecondsSinceEpoch;
      final late = (now - last) ~/ 1000 - 2;
      if (late > worst) worst = late;
      if (late >= 50) {
        over50++;
        print('  pause of $late ms at ${t0.elapsedMilliseconds} ms');
      }
      last = now;
    });
    var versions = 0;
    final vs = XprsCollectionBook.versions.listen((_) => versions++);
    final t = Stopwatch()..start();
    int? first, readingAt;
    var lastPhase = '';
    var lastTenK = 0;
    final done = Completer<void>();
    final js = shelf.jobChanges.listen((j) {
      first ??= t.elapsedMilliseconds;
      if (j.phase != lastPhase) {
        print('${t.elapsedMilliseconds} ms: ${j.state} ${j.phase} files=${j.files} done=${j.done} '
            'rss=${ProcessInfo.currentRss >> 20} MiB');
        lastPhase = j.phase;
        if (j.phase == 'reading') readingAt = t.elapsedMilliseconds;
      }
      if (j.done ~/ 20000 != lastTenK) {
        lastTenK = j.done ~/ 20000;
        print('  ${t.elapsedMilliseconds} ms: ${j.phase} done=${j.done} rss=${ProcessInfo.currentRss >> 20} MiB');
      }
      if (j.name == 'Scale' && j.state != 'running' && j.state != 'queued' && !done.isCompleted) {
        done.complete();
      }
    });
    answered['c1'] = Completer();
    shelf.create('c1', 'Scale', folder);
    await answered['c1']!.future;
    final answeredMs = t.elapsedMilliseconds;
    await done.future;
    final total = t.elapsedMilliseconds;
    final row = shelf.list().firstWhere((r) => r.name == 'Scale');
    print('answered after $answeredMs ms; first progress after $first ms');
    print('looking: ${readingAt ?? total} ms; reading: ${total - (readingAt ?? total)} ms; '
        'total $total ms (${(row.files * 1000 / (total == 0 ? 1 : total)).round()} files/s)');
    print('listed ${row.files} files in $versions versions; '
        'archive ${File(row.path!).lengthSync() >> 10} KiB');
    print('longest pause of this isolate: $worst ms; pauses of 50 ms or more: $over50');
    print('most memory held: ${ProcessInfo.maxRss >> 20} MiB');
    print('worker: ${shelf.lastPerf}');
    // The same folder made into a second collection: every file was read
    // already, so nothing is read again.
    final t2 = Stopwatch()..start();
    final again = shelf.jobChanges.firstWhere((j) => j.state != 'running' && j.state != 'queued' && j.name == 'Again');
    answered['c2'] = Completer();
    shelf.create('c2', 'Again', folder);
    await answered['c2']!.future;
    await again;
    final twice = shelf.list().firstWhere((r) => r.name == 'Again');
    print('again: ${twice.files} files in ${t2.elapsedMilliseconds} ms; worker: ${shelf.lastPerf}');
    meter.cancel();
    await js.cancel();
    await vs.cancel();
    await shelf.stopForTest();
    await XprsCollectionFollows.instance.stopForTest();
    XprsGroupKeys.instance.close();
  } finally {
    tmp.deleteSync(recursive: true);
  }
  exit(0);
}
