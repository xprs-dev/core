// What a busy worker is busy with is on record, minute by minute.
@TestOn('linux')
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xprs_core/src/platform/off_thread.dart';
import 'package:xprs_core/src/platform/usage_record.dart';
import 'package:xprs_core/src/platform/usage_record_io.dart' as io;
import 'package:xprs_core/src/platform/work_in_hand.dart';
import 'package:xprs_core/src/storage/store_worker.dart';

int _spin(int ms) {
  final sw = Stopwatch()..start();
  var n = 0;
  while (sw.elapsedMilliseconds < ms) {
    n++;
  }
  return n;
}

class _Slow implements StoreWorkerTarget {
  @override
  Object? handle(String op, Object? arg) => _spin(arg as int) > 0;
  @override
  void close() {}
}

StoreWorkerTarget? _slow(String path, String? secret) => _Slow();

void main() {
  test('a thread name may hold spaces and brackets', () {
    expect(io.UsageRecord.parseStat('12 (a (b) c) R 1 1 1 0 -1 4 1 0 0 0 250 50 0 0 20'),
        ('a (b) c', 300));
  });

  test('what a mapping is', () {
    expect(io.UsageRecord.kindOf('[anon:dart-heap]'), 'dart');
    expect(io.UsageRecord.kindOf('[anon:scudo:primary]'), 'native');
    expect(io.UsageRecord.kindOf('[anon:dalvik-main space]'), 'java');
    expect(io.UsageRecord.kindOf('/dev/kgsl-3d0'), 'graphics');
    expect(io.UsageRecord.kindOf(''), 'unnamed');
    expect(io.UsageRecord.kindOf('/data/app/lib/arm64/libapp.so'), 'files');
  });

  test('a busy worker is named, with the work it has in hand', () async {
    final dir = Directory.systemTemp.createTempSync('usage');
    addTearDown(() => dir.deleteSync(recursive: true));
    Directory('${dir.path}/data').createSync();
    File('${dir.path}/data/box.zx').writeAsBytesSync(List.filled(300 << 10, 1));
    final u = UsageRecord.instance;
    await u.init('${dir.path}/usage', '${dir.path}/data');
    final w = (await startStoreWorker('x', null, _slow, name: 'test-store'))!;
    await u.sample();
    w.post('compact', 2600); // nobody waits for this one
    final other = offThread(_spin, 2600);
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    await u.sample();
    final rows = (u.json()['rows'] as List).cast<Map>();
    final busy = rows.lastWhere((r) => r.containsKey('cpu'));
    expect((busy['inHand'] as Map).keys, containsAll(['test-store compact', '_spin']));
    expect(busy['cpu'], greaterThan(120), reason: 'two threads at work');
    expect((busy['threads'] as Map).values.first, greaterThan(60));
    expect(busy['anonMB'], greaterThan(10));
    final detail = rows.lastWhere((r) => r.containsKey('storesKB'));
    expect(detail['storesKB'], {'/box.zx': [300, 0]});
    expect((detail['memoryMB'] as Map).values.reduce((a, b) => a + b), greaterThan(10));

    // Finished: no longer in hand, told once as done.
    expect(await w.call('small', 1), isTrue);
    await other;
    expect(WorkInHand.open, isEmpty);
    await u.sample();
    final after = (u.json()['rows'] as List).cast<Map>().last;
    expect((after['done'] as Map)['test-store compact'][0], 1);
    // And all of it is in the file.
    final lines = File('${dir.path}/usage/usage.jsonl').readAsLinesSync();
    expect(lines.length, greaterThanOrEqualTo(4));
    expect(jsonDecode(lines.first)['start'], isTrue);
    w.close();
  });
}
