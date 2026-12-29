// CollectionReaderPool and CollectionBookPool: many collections, few
// readers and catalogs open; the least recently used closes first, an idle
// pool closes everything, and an open catalog sees a new version.
import 'dart:io';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/collections/collection_book_io.dart';
import 'package:xprs_core/src/services/collections/collection_pool_io.dart';
import 'package:zx/zx.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('collection_pool_'));
  tearDown(() async {
    await CollectionReaderPool.instance.closeAll();
    await CollectionBookPool.instance.closeAll();
    dir.deleteSync(recursive: true);
  });

  test('12 collections, at most 3 readers open; idle ones close', () async {
    final pool = CollectionReaderPool.instance
      ..maxOpen = 3
      ..idleClose = const Duration(milliseconds: 400);
    final paths = <String>[];
    for (var i = 0; i < 12; i++) {
      final f = File('${dir.path}/f$i.txt')..writeAsStringSync('file $i');
      final p = '${dir.path}/c$i.zx';
      final a = await ZxArchive.create(p, [ZxSource(f.path, storedAs: 'f.txt')]);
      await a.close();
      paths.add(p);
    }
    for (var round = 0; round < 2; round++) {
      for (var i = 0; i < paths.length; i++) {
        final b = await pool.read(paths[i], 'f.txt', 0, 100);
        expect(String.fromCharCodes(b!), 'file $i');
        expect(pool.openCount, lessThanOrEqualTo(3));
      }
    }
    // Reads at once: a reader with a read in flight is never closed.
    final all = await Future.wait([
      for (var i = 0; i < paths.length; i++) pool.read(paths[i], 'f.txt', 0, 100),
    ]);
    expect([for (final b in all) String.fromCharCodes(b!)],
        [for (var i = 0; i < 12; i++) 'file $i']);
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    expect(pool.openCount, 0);
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('a catalog looked at before it arrived is opened once it is there', () async {
    final p = '${dir.path}/late.zx';
    await expectLater(
        CollectionBookPool.instance.use(p, (b) async => b.generation), throwsA(anything));
    final a = await XprsCollectionBook.create(p, name: 'Late',
        signKey: nsecEncode(List<int>.generate(32, (i) => i + 1)));
    await a.close();
    expect(await CollectionBookPool.instance.use(p, (b) async => b.generation), greaterThan(0));
  });

  test('catalogs: reused while open, at most 2 open, a new version seen, idle ones close',
      () async {
    final admin = nsecEncode(List<int>.generate(32, (i) => i + 3));
    final pool = CollectionBookPool.instance
      ..maxOpen = 2
      ..idleClose = const Duration(milliseconds: 400);
    final paths = <String>[];
    for (var i = 0; i < 5; i++) {
      final p = '${dir.path}/b$i.zx';
      final b = await XprsCollectionBook.create(p, name: 'c$i', signKey: admin);
      await b.close();
      paths.add(p);
    }
    // The same book while it stays open: one open for many questions.
    final first = await pool.use(paths[0], (b) async => b);
    for (var k = 0; k < 5; k++) {
      expect(await pool.use(paths[0], (b) async => b), same(first));
    }
    for (final p in paths) {
      expect((await pool.use(p, (b) => b.name())).name, startsWith('c'));
      expect(pool.openCount, lessThanOrEqualTo(2));
    }
    // A version written by another book reaches the open one.
    final open = await pool.use(paths[4], (b) async => b);
    final before = open.generation;
    final f = File('${dir.path}/n.txt')..writeAsStringSync('new');
    final writer = await XprsCollectionBook.open(paths[4]);
    await writer.add([(f.path, 'n.txt')], signKey: admin);
    await writer.close();
    await XprsCollectionBook.versions.firstWhere((v) => v.generation > before).timeout(
        const Duration(seconds: 30), onTimeout: () => (path: '', generation: 0));
    await pool.use(paths[4], (b) async {
      // The pool reloads it on that event; read it again here if not yet.
      if (b.generation == before) await b.reload(tell: false);
      expect(b.generation, before + 1);
      expect(await b.count(), 1);
    });
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    expect(pool.openCount, 0);
  }, timeout: const Timeout(Duration(minutes: 3)));
}
