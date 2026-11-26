// ActivityArchive.feedOf: the page and the headless engine open one feed
// store per wapp, chosen by what is on disk, never by which wapp it is.
import 'dart:io';

import 'package:test/test.dart';
import 'package:xprs_core/src/profile/profile_storage_fs.dart';
import 'package:xprs_core/src/services/storage/activity_archive.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('feedof'));
  tearDown(() => dir.deleteSync(recursive: true));

  Map<String, dynamic> post(String text) => {
    'dir': 'in',
    'from': 'X1ABC',
    'text': text,
    'mid': activityMid('X1ABC', text),
    't': DateTime.now().millisecondsSinceEpoch,
  };

  test('a wapp without the moved store reads activity.zx', () async {
    final data = makeFilesystemStorage('${dir.path}/a');
    await data.createDirectory('');
    final a = await ActivityArchive.feedOf(data);
    a.add(post('one'));
    expect(File('${dir.path}/a/activity.zx').existsSync(), isTrue);
    expect(File('${dir.path}/a/social_all.zx').existsSync(), isFalse);
    a.close();
  });

  test('a wapp whose feed moved keeps reading the moved store', () async {
    final data = makeFilesystemStorage('${dir.path}/b');
    await data.createDirectory('');
    final moved = ActivityArchive.forStorage(data, fileName: 'social_all.zx');
    moved.add(post('kept'));
    final a = await ActivityArchive.feedOf(data);
    expect(identical(a, moved), isTrue);
    expect(a.recent().map((p) => p['text']), ['kept']);
    a.close();
  });
}
