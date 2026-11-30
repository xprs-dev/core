// CollectionReaderPool: many collections, few readers open; the least
// recently used closes first, and an idle pool closes everything.
import 'dart:io';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/collections/collection_pool_io.dart';
import 'package:zx/zx.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('collection_pool_'));
  tearDown(() async {
    await CollectionReaderPool.instance.closeAll();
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
}
