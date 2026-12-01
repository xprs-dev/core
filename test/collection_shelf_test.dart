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
import 'package:xprs_core/src/services/xprs/xprs_ingest.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';
import 'package:reticulum/reticulum.dart' show NostrCrypto;
import 'dart:typed_data';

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

  test('somebody submits a file; a moderator accepts one and refuses another', () async {
    final src = Directory('${dir.path}/days')..createSync();
    File('${src.path}/a.txt').writeAsStringSync('a');
    shelf.create('c1', 'Field days', src.path);
    final x6 = (await result('c1'))['id'] as String;
    final sent = <String>[];
    shelf.send = (w) async => sent.add(w);
    shelf.fetchFile = (ref, from, size) async => from == 'X1OTHR' ? 'the closing talk'.codeUnits : null;

    // Two files sent to the collection by somebody else (§2b.3).
    for (final w in [
      't:file f:X1OTHR d:$x6 ts:2026-12-01_10:00:00 file:AAAA.mp4 size:16 name:closing.mp4 m:Videos/ the closing talk',
      't:file f:X1OTHR d:$x6 ts:2026-12-01_10:00:01 file:BBBB.mp4 size:9 name:spam.mp4 m:buy now',
    ]) {
      XprsIngest.dispatchHeard(XprsPacket.parse(w)!);
    }
    final waiting = shelf.submissions(x6);
    expect([for (final s in waiting) s['name']], ['closing.mp4', 'spam.mp4']);
    expect(shelf.list().single.news, 2);

    shelf.accept('a1', x6, waiting.first['sub'] as String);
    expect((await result('a1'))['path'], 'Videos/closing.mp4');
    shelf.browse('b1', x6, 'Videos/');
    expect([for (final f in (await result('b1'))['files'] as List) f['name']], ['closing.mp4']);

    expect(await shelf.refuse(x6, waiting.last['sub'] as String), isTrue);
    expect(sent.single, contains('t:moderate f:$x6 d:$x6'));
    expect(sent.single, contains('hide:message'));
    expect(sent.single, contains('sig:'));
    expect(shelf.submissions(x6), isEmpty);

    // A follower submits: a t:file to the X6, signed by the publisher.
    shelf.self = () => 'X1ME';
    sent.clear();
    expect(await shelf.submit(x6, 'file:CCCC.jpg', 5, 'mast photo.jpg', 'Photos', 'from the hill'), isTrue);
    expect(sent.single, startsWith('t:file f:X1ME d:$x6 '));
    expect(sent.single, contains('name:mast_photo.jpg m:Photos/ from the hill'));
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('a moderator decides a submission; the device with the key adds it', () async {
    final src = Directory('${dir.path}/days')..createSync();
    File('${src.path}/a.txt').writeAsStringSync('a');
    shelf.create('c1', 'Field days', src.path);
    final x6 = (await result('c1'))['id'] as String;
    final sent = <String>[];
    shelf.send = (w) async => sent.add(w);
    shelf.fetchFile = (ref, from, size) async => 'the closing talk'.codeUnits;

    // Appointed by its X6 (§2b.2): the grant is signed as the collection.
    final mod = NostrCrypto.generateKeyPair();
    Uint8List hex(String h) => Uint8List.fromList(
        [for (var i = 0; i < h.length; i += 2) int.parse(h.substring(i, i + 2), radix: 16)]);
    shelf.keyFor = (c) => c == 'X1MODR' ? hex(mod.publicKeyHex) : null;
    expect(await shelf.appoint(x6, 'X1NOKY'), contains('no signed packet'));
    expect(await shelf.appoint(x6, 'X1MODR'), isNull);
    expect(shelf.moderators(x6), ['X1MODR']);
    expect(sent.single, contains('t:moderate f:$x6 d:$x6'));
    expect(sent.single, contains('grant:X1MODR role:mod'));

    XprsIngest.dispatchHeard(XprsPacket.parse(
        't:file f:X1OTHR d:$x6 ts:2026-12-01_10:00:00 file:AAAA.mp4 size:16 name:closing.mp4 m:Videos/ talk')!);
    final sub = shelf.submissions(x6).single['sub'] as String;

    // Somebody else's "add" is nobody's decision.
    XprsIngest.dispatchHeard(
        XprsPacket.parse('t:moderate f:X1OTHR d:$x6 ts:2026-12-01_10:01:00 r:$sub add:file')!);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(shelf.submissions(x6), hasLength(1));

    // The moderator's, signed with their key, adds it.
    final d = BigInt.parse(mod.privateKeyHex, radix: 16);
    XprsIngest.dispatchHeard(xprsSign(
        XprsPacket.parse('t:moderate f:X1MODR d:$x6 ts:2026-12-01_10:02:00 r:$sub add:file')!, d));
    expect((await result('mod:$sub'))['path'], 'Videos/closing.mp4');
    expect(shelf.submissions(x6), isEmpty);

    expect(await shelf.dismiss(x6, 'X1MODR'), isTrue);
    expect(sent.last, contains('revoke:X1MODR'));
    expect(shelf.moderators(x6), isEmpty);
  }, timeout: const Timeout(Duration(minutes: 3)));
}
