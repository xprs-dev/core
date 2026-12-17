// A KV store written behind: reads see what is not committed yet, a burst
// is one commit, and a reopened store has what was flushed.
import 'dart:io';

import 'package:test/test.dart';
import 'package:xprs_core/src/storage/kv_write_behind.dart';
import 'package:xprs_core/src/storage/store_db.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('kv_wb'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('a burst is one commit, read through before it', () async {
    {
      final db = openStoreDb('${dir.path}/a.zx', kind: StoreKind.plain);
      final kv = KvWriteBehind(db.kv('k'),
          window: const Duration(milliseconds: 50));
      for (var i = 0; i < 50; i++) {
        kv.putString('key$i', 'v$i');
      }
      kv.putString('key0', 'v0'); // the same value: nothing more to write
      kv.deleteString('key1');
      expect(kv.getString('key2'), 'v2');
      expect(kv.getString('key1'), isNull);
      expect(db.kv('k').getString('key2'), isNull, reason: 'not committed yet');
      expect(kv.entries().length, 49);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(kv.commits, 1);
      expect(db.kv('k').getString('key2'), 'v2');
      expect(db.kv('k').getString('key1'), isNull);
      db.dispose();
    }
  });

  test('flush writes at once, and the file keeps it', () {
    final path = '${dir.path}/b.zx';
    var db = openStoreDb(path, kind: StoreKind.plain);
    final kv = KvWriteBehind(db.kv('k'));
    kv.putString('a', '1');
    kv.flush();
    kv.flush(); // nothing pending: no second commit
    expect(kv.commits, 1);
    db.dispose();
    db = openStoreDb(path, kind: StoreKind.plain);
    expect(KvWriteBehind(db.kv('k')).getString('a'), '1');
    db.dispose();
  });
}
