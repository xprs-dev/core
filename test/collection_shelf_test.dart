// The collections on this device for a screen (collection_shelf_io.dart):
// made from a folder, listed, browsed a level at a time, a file described
// with its companions, searched, added to; every result announced as
// {"ready":req} on core.collections and read once.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/collections/collection_follow_io.dart';
import 'package:xprs_core/src/services/collections/collection_shelf_io.dart';
import 'package:xprs_core/src/services/xprs/xprs_group_keys.dart';

void main() {
  late Directory dir;
  final shelf = XprsCollectionShelf.instance;
  final events = <Map<String, dynamic>>[];
  final ready = StreamController<String>.broadcast();
  final listed = StreamController<void>.broadcast();

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('collection_shelf_');
    // A new collection mints its own X6 key into the group key store.
    XprsGroupKeys.instance.init('${dir.path}/groups.zx');
    shelf.publish = (topic, json) {
      final j = jsonDecode(json) as Map<String, dynamic>;
      events.add(j);
      if (j['ready'] is String) ready.add(j['ready'] as String);
      if (j.containsKey('list')) listed.add(null);
      return 1;
    };
    await XprsCollectionFollows.instance.start(path: '${dir.path}/follows.json');
    await shelf.start(dir: '${dir.path}/collections');
  });
  tearDown(() async {
    await shelf.stopForTest();
    await XprsCollectionFollows.instance.stopForTest();
    XprsGroupKeys.instance.close();
    dir.deleteSync(recursive: true);
  });

  Future<Map<String, dynamic>> result(String req) async {
    // A request that fails at once is answered before anyone listens.
    final now = shelf.takeResult(req);
    final String got;
    if (now != null) {
      got = now;
    } else {
      await ready.stream.firstWhere((r) => r == req).timeout(const Duration(minutes: 1));
      got = shelf.takeResult(req)!;
    }
    final j = jsonDecode(got) as Map<String, dynamic>;
    expect(shelf.takeResult(req), isNull, reason: 'a result is read once');
    return j;
  }

  test('a collection made from a folder, browsed, described, searched and grown', () async {
    final src = Directory('${dir.path}/talks')..createSync();
    File('${src.path}/Talk.webm').writeAsStringSync('video');
    File('${src.path}/Talk.en.srt')
        .writeAsStringSync('1\n00:00:01,000 --> 00:00:02,000\nthe hill digipeater\n');
    Directory('${src.path}/Old').createSync();
    File('${src.path}/Old/first.mp4').writeAsStringSync('old talk');
    File('${src.path}/.hidden').writeAsStringSync('not shared');

    shelf.create('c1', 'Field talks', src.path);
    final made = await result('c1');
    final id = made['id'] as String;
    // Its id is its own X6, whose key signs it (plan-collections §2b.1).
    expect(id, startsWith('X6'));
    expect(XprsGroupKeys.instance.nsecFor(id), isNotNull);
    expect(XprsGroupKeys.instance.mine(), isEmpty, reason: 'not a group');
    expect(File(made['path'] as String).existsSync(), isTrue);
    expect(events.any((e) => e.containsKey('list')), isTrue);

    final row = shelf.list().single;
    expect(row.role, 'own');
    expect(row.name, 'Field talks');
    expect(row.files, 3, reason: 'the hidden file is not shared');
    expect(row.version, greaterThanOrEqualTo(2));

    shelf.browse('b1', id, '');
    final top = await result('b1');
    expect(top['folders'], [
      {'name': 'Old', 'files': 1}
    ]);
    expect([for (final f in top['files'] as List) f['name']], ['Talk.en.srt', 'Talk.webm']);
    expect(top['more'], isFalse);

    shelf.browse('b2', id, 'Old/');
    expect([for (final f in (await result('b2'))['files'] as List) f['path']], ['Old/first.mp4']);

    shelf.describe('d1', id, 'Talk.webm');
    final d = await result('d1');
    expect(d['file']['name'], 'Talk.webm');
    expect([for (final c in d['companions'] as List) c['name']], ['Talk.en.srt']);

    shelf.search('s1', id, 'first');
    expect([for (final f in (await result('s1'))['files'] as List) f['path']], ['Old/first.mp4']);

    final more = File('${dir.path}/notes.txt')..writeAsStringSync('notes');
    // The new version reaches the list by the book's own event.
    final grown = listed.stream
        .firstWhere((_) => shelf.list().single.files == 4)
        .timeout(const Duration(minutes: 1));
    shelf.add('a1', id, more.path, at: 'Docs');
    expect((await result('a1'))['version'], greaterThan(row.version));
    await grown;

    shelf.describe('d2', 'nope.zx', 'x');
    expect((await result('d2'))['error'], contains('not on this device'));
  }, timeout: const Timeout(Duration(minutes: 4)));
}
