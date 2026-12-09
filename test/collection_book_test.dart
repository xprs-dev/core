// A collection's zx archive written and read (collections/collection_book_io.dart):
// every edit one sealed version, metadata in the same file, what changed
// under a folder since a version, and a large file's edit costing only the
// changed chunks.
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:test/test.dart';
import 'package:xprs_core/src/services/collections/collection.dart';
import 'package:xprs_core/src/services/collections/collection_book_io.dart';
import 'package:xprs_core/src/services/collections/collection_ref.dart';
import 'package:zx/zx.dart';
import 'package:zx/zxdb.dart';

void main() {
  late Directory dir;
  final admin = nsecEncode(List<int>.generate(32, (i) => i + 1));
  final maint = nsecEncode(List<int>.generate(32, (i) => 100 + i));
  final other = nsecEncode(List<int>.generate(32, (i) => 50 + i));
  String npubOf(String nsec) => npubEncode(publicKeyOf(parseSecretKey(nsec)));

  File file(String name, List<int> bytes) =>
      File('${dir.path}/src/$name')..createSync(recursive: true)..writeAsBytesSync(bytes);

  setUp(() => dir = Directory.systemTemp.createTempSync('collection_book_'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('every edit is one sealed version; a maintainer edits, roles are the admin\'s',
      () async {
    final b = await XprsCollectionBook.create('${dir.path}/c.zx',
        name: 'Music', signKey: admin);
    expect(await b.admin(), npubOf(admin));
    final g0 = b.generation;

    await b.add([
      (file('a.flac', [1, 2, 3]).path, 'Jazz/a.flac'),
      (file('b.flac', [4, 5, 6]).path, 'Rock/b.flac'),
    ], signKey: admin);
    expect(b.generation, g0 + 1);
    await b.setMaintainers(adminKey: admin, add: [npubOf(maint)]);
    await b.add([(file('c.flac', [7, 8]).path, 'Jazz/c.flac')], signKey: maint);
    await b.rename('Rock/b.flac', 'Rock/b2.flac', signKey: maint);
    await b.remove(['Jazz/a.flac'], signKey: maint);

    final seals = await b.seals();
    expect(seals.every((s) => s.state == ZxSealState.sealed), isTrue,
        reason: seals.map((s) => '${s.generation}:${s.state.name}').join(' '));

    // A stranger's key is refused, and the collection stays as it was.
    final g = b.generation;
    await expectLater(
        b.add([(file('d.flac', [9]).path, 'Jazz/d.flac')], signKey: other),
        throwsA(isA<SevenZipException>()));
    expect(b.generation, g);
    // The queue goes on after a refused edit.
    await b.add([(file('e.flac', [10]).path, 'Jazz/e.flac')], signKey: maint);

    expect((await b.entries()).map((e) => e.path),
        ['Jazz/c.flac', 'Jazz/e.flac', 'Rock/b2.flac']);
    await b.close();
  });

  test('files listed by reference: folders counted as listed, a path listed again counted once',
      () async {
    final b = await XprsCollectionBook.create('${dir.path}/c.zx', name: 'Card', signKey: admin);
    String sha(int n) => List.filled(32, n.toRadixString(16).padLeft(2, '0')).join();
    await b.addRefs([
      for (var i = 0; i < 250; i++) (path: 'DCIM/Cam${i % 3}/p$i.jpg', size: i, shaHex: sha(i % 200)),
      (path: 'top.txt', size: 1, shaHex: sha(201)),
    ], signKey: admin);
    // The same paths again (one changed), and two new ones.
    await b.addRefs([
      (path: 'DCIM/Cam0/p0.jpg', size: 99, shaHex: sha(250)),
      (path: 'DCIM/Cam1/p1.jpg', size: 1, shaHex: sha(1)),
      (path: 'DCIM/Cam1/new.jpg', size: 5, shaHex: sha(251)),
      (path: 'Music/a.mp3', size: 7, shaHex: sha(252)),
    ], signKey: admin);
    expect(await b.count(), 253);
    // Weighed as listed: a replaced file by the difference (p0 0 -> 99), a
    // file listed again unchanged not at all, a new one by its size.
    int cam(int k) => [for (var i = 0; i < 250; i++) if (i % 3 == k) i].fold(0, (a, b) => a + b);
    final cam0 = cam(0) + 99, cam1w = cam(1) + 5, cam2 = cam(2);
    final top = await b.level('');
    expect(top['folders'], [
      {'name': 'DCIM', 'files': 251, 'bytes': cam0 + cam1w + cam2},
      {'name': 'Music', 'files': 1, 'bytes': 7},
    ]);
    expect([for (final f in top['files'] as List) f['name']], ['top.txt']);
    expect(await b.bytes(), cam0 + cam1w + cam2 + 7 + 1);
    final dcim = await b.level('DCIM/');
    expect(dcim['folders'], [
      {'name': 'Cam0', 'files': 84, 'bytes': cam0},
      {'name': 'Cam1', 'files': 84, 'bytes': cam1w},
      {'name': 'Cam2', 'files': 83, 'bytes': cam2},
    ]);
    final cam1 = await b.level('DCIM/Cam1', max: 10);
    expect((cam1['files'] as List).length, 10);
    expect(cam1['more'], isTrue);
    // The changed file is the new one.
    expect((await b.describe('DCIM/Cam0/p0.jpg'))?.file.size, 99);
    // Found by the start of its hash (a torrent reference's six bytes).
    expect(await b.pathOfSha(List.filled(6, 201)), 'top.txt');
    expect(await b.pathOfSha(List.filled(6, 252)), 'Music/a.mp3');
    expect(await b.pathOfSha(List.filled(6, 0)), 'DCIM/Cam2/p200.jpg'); // p0 was replaced
    expect(await b.pathOfSha([201, 201, 201, 201, 201, 202]), isNull);
    expect(await b.pathOfSha([201, 201, 201]), isNull); // too short to mean one file
    await b.close();
  });

  test('a catalog counted before its folders were weighed is weighed once, then kept weighed',
      () async {
    final b = await XprsCollectionBook.create('${dir.path}/w.zx', name: 'Old', signKey: admin);
    String sha(int n) => List.filled(32, n.toRadixString(16).padLeft(2, '0')).join();
    await b.addRefs([
      (path: 'A/x.bin', size: 10, shaHex: sha(1)),
      (path: 'A/B/y.bin', size: 20, shaHex: sha(2)),
      (path: 'z.bin', size: 3, shaHex: sha(3)),
    ], signKey: admin);
    await b.close();
    // As an archive from before 2026-12-09 has it: the folders counted, the
    // weights not there.
    final old = await ZxDatabaseAsync.open('${dir.path}/w.zx',
        options: ZxDbStoreOptions(signer: parseSecretKey(admin)));
    await old.execute('BEGIN');
    await old.execute('CREATE TABLE d2 (dir TEXT PRIMARY KEY, parent TEXT, name TEXT, files INTEGER)');
    await old.execute('INSERT INTO d2 SELECT dir, parent, name, files FROM xprs_dirs');
    await old.execute('DROP TABLE xprs_dirs');
    await old.execute('ALTER TABLE d2 RENAME TO xprs_dirs');
    await old.execute('COMMIT');
    await old.close();

    final o = await XprsCollectionBook.open('${dir.path}/w.zx');
    expect(await o.weighed(), isFalse);
    expect(await o.bytes(), isNull);
    expect((await o.level(''))['folders'], [{'name': 'A', 'files': 2}]);
    final g = o.generation;
    expect(await o.weigh(signKey: admin), isTrue);
    expect(o.generation, g + 1);
    expect(await o.weigh(signKey: admin), isFalse);
    expect((await o.level(''))['folders'], [{'name': 'A', 'files': 2, 'bytes': 30}]);
    expect((await o.level('A/'))['folders'], [{'name': 'B', 'files': 1, 'bytes': 20}]);
    // Listed after: grown from what was weighed.
    await o.addRefs([(path: 'A/B/q.bin', size: 5, shaHex: sha(4))], signKey: admin);
    expect((await o.level(''))['folders'], [{'name': 'A', 'files': 3, 'bytes': 35}]);
    expect(await o.bytes(), 38);
    await o.close();
  });

  test('metadata and changes under a folder since a version', () async {
    final b = await XprsCollectionBook.create('${dir.path}/c.zx',
        name: 'Talks', signKey: admin);
    final data = [for (var i = 0; i < 1000; i++) i & 0xff];
    await b.add([(file('t1.mp4', data).path, 'Talks/t1.mp4'),
      (file('n.txt', [1]).path, 'Notes/n.txt')], signKey: admin);
    final seen = b.generation;
    await b.setMeta('Talks/t1.mp4',
        const CollectionMeta(title: 'First talk', description: 'Antennas', tags: ['aprs', 'hf']),
        signKey: admin);
    await b.add([(file('t2.mp4', [5, 6, 7]).path, 'Talks/t2.mp4'),
      (file('n2.txt', [2]).path, 'Notes/n2.txt')], signKey: admin);
    await b.remove(['Talks/t1.mp4'], signKey: admin);

    final ch = await b.changesSince(seen, prefix: 'Talks/');
    expect([for (final c in ch) '${c.kind.name} ${c.path}'],
        ['added Talks/t2.mp4', 'deleted Talks/t1.mp4']);
    expect(ch.first.shaHex, crypto.sha256.convert([5, 6, 7]).toString());
    expect(await b.changesSince(b.generation, prefix: 'Talks/'), isEmpty);

    final talks = await b.entries(prefix: 'Talks/');
    expect(talks.single.path, 'Talks/t2.mp4');
    await b.close();

    // Metadata of a file that is still there, after reopening.
    final b2 = await XprsCollectionBook.open('${dir.path}/c.zx');
    await b2.add([(file('t1.mp4', data).path, 'Talks/t1.mp4')], signKey: admin);
    final t1 = (await b2.entries(prefix: 'Talks/')).firstWhere((e) => e.path == 'Talks/t1.mp4');
    expect(t1.title, 'First talk');
    expect(t1.tags, ['aprs', 'hf']);
    expect(t1.shaHex, crypto.sha256.convert(data).toString());
    await b2.close();
  });

  test('editing 64 KiB of a 16 MiB file adds about the changed chunks', () async {
    final rnd = Random(5);
    final big = Uint8List.fromList(List<int>.generate(16 << 20, (_) => rnd.nextInt(256)));
    final f = file('film.mp4', big);
    final b = await XprsCollectionBook.create('${dir.path}/c.zx',
        name: 'Films', signKey: admin);
    await b.add([(f.path, 'film.mp4')], signKey: admin);
    final before = File('${dir.path}/c.zx').lengthSync();
    for (var i = 0; i < 65536; i++) {
      big[8 << 20 | i] = rnd.nextInt(256);
    }
    f.writeAsBytesSync(big);
    await b.add([(f.path, 'film.mp4')], signKey: admin);
    final grew = File('${dir.path}/c.zx').lengthSync() - before;
    expect(grew, lessThan(1 << 20), reason: 'grew $grew bytes for a 64 KiB edit');
    final part = await b.readRange('film.mp4', (8 << 20) + 100, 1000);
    expect(part, big.sublist((8 << 20) + 100, (8 << 20) + 1100));
    await b.close();
  }, timeout: const Timeout(Duration(minutes: 20)));

  test('each file has its own version: one more when its content changes, none when it is only touched',
      () async {
    final b = await XprsCollectionBook.create('${dir.path}/v.zx', name: 'V', signKey: admin);
    String sha(int n) => List.filled(32, n.toRadixString(16).padLeft(2, '0')).join();
    await b.addRefs([(path: 'a/notes.txt', size: 1, shaHex: sha(1)), (path: 'b.txt', size: 1, shaHex: sha(2))],
        signKey: admin);
    expect(await b.fileVersion('a/notes.txt'), 1);
    await b.addRefs([(path: 'a/notes.txt', size: 2, shaHex: sha(3))], signKey: admin);
    expect(await b.fileVersion('a/notes.txt'), 2);
    expect(await b.fileVersion('b.txt'), 1, reason: 'the other file did not change');
    final g = b.generation;
    // Listed again with the same content (its time moved): no new version
    // of it and nothing for a follower to fetch.
    await b.addRefs([(path: 'a/notes.txt', size: 2, shaHex: sha(3))], signKey: admin);
    expect(await b.fileVersion('a/notes.txt'), 2);
    expect(await b.changesSince(g), isEmpty);
    expect(await b.count(), 2);
    expect(await b.bytes(), 3);
    expect(await b.fileVersion('nope.txt'), isNull);
    expect(await b.lastChanged(), isNotNull);
    await b.close();
  });

  test('a packed file keeps every version: counted, found by an old hash, read as it was', () async {
    final b = await XprsCollectionBook.create('${dir.path}/p.zx', name: 'P', signKey: admin);
    await b.add([(file('one.txt', [1, 2, 3]).path, 'notes.txt')], signKey: admin);
    expect(await b.fileVersion('notes.txt'), 1);
    final old = crypto.sha256.convert([1, 2, 3]).bytes;
    await b.add([(file('two.txt', [4, 5, 6, 7]).path, 'notes.txt')], signKey: admin);
    expect(await b.fileVersion('notes.txt'), 2, reason: 'zx kept the first content');
    expect(await b.pathOfSha(old.sublist(0, 6)), isNull, reason: 'not the present content');
    final past = await b.pastOfSha(old.sublist(0, 6));
    expect(past?.path, 'notes.txt');
    final to = '${dir.path}/old.txt';
    expect(await b.saveAt('notes.txt', past!.generation, to), isTrue);
    expect(File(to).readAsBytesSync(), [1, 2, 3]);
    final hex = old.sublist(0, 6).map((x) => x.toRadixString(16).padLeft(2, '0')).join().toUpperCase();
    final r = await b.resolveRef(TorrentRef('X6ABCD', version: hex));
    expect(r?.path, 'notes.txt');
    expect(r?.generation, past.generation);
    await b.close();
  });
}
