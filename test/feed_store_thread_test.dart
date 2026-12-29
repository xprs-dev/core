// The feed's store on its own thread (ActivityArchive.offThread): what is
// said in one turn is one commit, what is held already is not written, and a
// page is told once when a read answers differently (performance.md 8.60).
import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xprs_core/src/profile/profile_storage_fs.dart';
import 'package:xprs_core/src/services/storage/activity_archive.dart';

void main() {
  late Directory dir;
  var n = 0;
  final today = DateTime.now().millisecondsSinceEpoch ~/ 1000 * 1000 - 3600000;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('feedthread');
    ActivityArchive.offThread = true;
  });
  tearDown(() {
    ActivityArchive.offThread = false;
    dir.deleteSync(recursive: true);
  });

  Future<ActivityArchive> open() async {
    final data = makeFilesystemStorage('${dir.path}/${n++}');
    await data.createDirectory('');
    return ActivityArchive.feedOf(data);
  }

  Map<String, dynamic> post(int i, {String from = 'X1ABC', String? text}) => {
        'dir': 'in', 'from': from, 'text': text ?? 'post $i', //
        'mid': i.toRadixString(16).padLeft(6, '0'), 't': today + i * 1000,
      };

  test('a burst is one commit, told once, and read back', () async {
    final a = await open();
    var told = 0;
    a.written.listen((_) => told++);
    for (var i = 0; i < 120; i++) {
      a.add(post(i));
      a.setReaction(post(i)['mid'] as String, 'X1LIKE', true, false);
    }
    expect(a.recent(), isEmpty, reason: 'nothing is written where it is said');
    await a.written.first;
    expect(a.commits, 1);
    expect(a.recent(limit: 200), hasLength(120));
    expect(a.likeInfo('000007').count, 1);
    await Future<void>.delayed(Duration.zero);
    expect(told, 1);
    a.close();
  });

  test('what is held already is not written and not told', () async {
    final a = await open();
    a.add(post(1));
    a.setReaction('000001', 'X1LIKE', true, false);
    await a.written.first;
    final size = File('${a.debugPath}').lengthSync();
    var told = 0;
    a.written.listen((_) => told++);
    a.debugForget();
    for (var round = 0; round < 5; round++) {
      a.add(post(1));
      a.setReaction('000001', 'X1LIKE', true, false);
      a.revise('000001', 'post 1');
    }
    await a.settled();
    expect(told, 0);
    expect(a.commits, 1);
    expect(File('${a.debugPath}').lengthSync(), size);
    a.close();
  });

  test('a correction and a withdrawal change the post, by its author only',
      () async {
    final a = await open();
    a.add(post(1));
    a.add(post(2));
    await a.settled();
    a.add({...post(1, text: 'corrected'), 'edited': true});
    a.add({...post(2, from: 'X1EVIL', text: 'mine now'), 'edited': true});
    await a.settled();
    expect(a.byMid('000001')!['text'], 'corrected');
    expect(a.byMid('000001')!['kind'], 'msg:edited');
    expect(a.byMid('000002')!['text'], 'post 2');
    a.add({...post(2, text: ''), 'deleted': true});
    // One never held is not kept as a withdrawn one.
    a.add({...post(9, text: ''), 'deleted': true});
    await a.settled();
    expect(a.byMid('000002')!['kind'], 'msg:deleted');
    expect(a.byMid('000002')!['text'], '');
    expect(a.byMid('000009'), isNull);
    a.close();
  });

  test('what waits when it is closed is written', () async {
    final a = await open();
    final path = a.debugPath;
    a.add(post(1));
    a.close();
    expect(File(path).existsSync(), isTrue);
    expect(a.recent().map((p) => p['text']), ['post 1']);
    a.close();
  });

  test('clearing the feed clears it, and new posts come after', () async {
    final a = await open();
    a.add(post(1));
    a.clearAll();
    a.add(post(2));
    await a.settled();
    expect(a.recent().map((p) => p['text']), ['post 2']);
    a.close();
  });
}
