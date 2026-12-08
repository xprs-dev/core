import 'dart:io';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_holder_index.dart';

String sha(int i) => i.toRadixString(16).padLeft(64, '0');

void main() {
  late Directory dir;
  late XprsHolderIndex x;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('holder-index');
    x = XprsHolderIndex('${dir.path}/file_holders.zx')..open();
  });

  tearDown(() {
    x.close();
    dir.deleteSync(recursive: true);
  });

  test('a loose file: holders with size, type and flags', () async {
    expect(await x.noteLoose(sha(1), 'X1AAAA', 4000, ext: 'jpg', nowMs: 10), isTrue);
    expect(await x.noteLoose(sha(1), 'x3bbbb-2', 4000, ext: 'jpg', partial: true, nowMs: 20),
        isTrue);
    final h = x.holdersOf(sha(1));
    expect(h.map((e) => e.holder), ['X3BBBB', 'X1AAAA']);
    expect(h.first.partial, isTrue);
    expect(h.first.size, 4000);
    expect(x.sizeOf(sha(1)), 4000);
    expect(x.holdersOf(sha(2)), isEmpty);
  });

  test('a collection: members shared by every holder, sizes summed', () async {
    expect(await x.noteCollection('abc.zx', 'X1AAAA', name: 'Films', nowMs: 10), 0);
    expect(await x.noteCollection('abc.zx', 'X1CCCC', nowMs: 30), 0);
    await x.addMembers('abc.zx', 1, [
      for (var i = 0; i < 300; i++)
        (shaHex: sha(100 + i), size: 1000 + i, ext: 'mkv', hasText: i == 5),
    ]);
    final c = x.collection('abc.zx')!;
    expect(c.files, 300);
    expect(c.bytes, 300 * 1000 + 299 * 300 ~/ 2);
    expect(c.holders, 2);
    expect(c.generation, 1);
    final h = x.holdersOf(sha(105));
    expect(h.map((e) => e.holder), ['X1CCCC', 'X1AAAA']);
    expect(h.first.hasText, isTrue);
    expect(h.first.size, 1005);
    // A file changed in the next version: counted once, its new size.
    await x.addMembers('abc.zx', 2, [(shaHex: sha(100), size: 5000, ext: 'mkv', hasText: false)]);
    expect(x.collection('abc.zx')!.files, 300);
    expect(x.collection('abc.zx')!.bytes, c.bytes + 4000);
    expect(x.collection('abc.zx')!.generation, 2);
    // The holder's offer, from the index.
    final o = x.offeredBy('X1AAAA')!;
    expect(o.collections, 1);
    expect(o.files, 300);
  });

  test('a holder not confirmed is dropped, with what only it held', () async {
    await x.noteLoose(sha(1), 'X1OLD1', 10, nowMs: 0);
    await x.noteCollection('old.zx', 'X1OLD1', nowMs: 0);
    await x.addMembers('old.zx', 1, [(shaHex: sha(7), size: 7, ext: 'txt', hasText: false)]);
    await x.noteLoose(sha(2), 'X1NEW1', 10, nowMs: XprsHolderIndex.maxAge.inMilliseconds + 5);
    await x.prune(nowMs: XprsHolderIndex.maxAge.inMilliseconds + 10);
    expect(x.holdersOf(sha(1)), isEmpty);
    expect(x.holdersOf(sha(7)), isEmpty);
    expect(x.collection('old.zx'), isNull);
    expect(x.holdersOf(sha(2)).single.holder, 'X1NEW1');
  });

  test('a holder is bounded', () async {
    final before = XprsHolderIndex.maxLoosePerHolder;
    XprsHolderIndex.maxLoosePerHolder = 3;
    addTearDown(() => XprsHolderIndex.maxLoosePerHolder = before);
    for (var i = 0; i < 3; i++) {
      expect(await x.noteLoose(sha(i + 1), 'X1SPAM', 1), isTrue);
    }
    expect(await x.noteLoose(sha(9), 'X1SPAM', 1), isFalse);
    // A file it already holds is still confirmed.
    expect(await x.noteLoose(sha(1), 'X1SPAM', 1), isTrue);
  });

  test('writes go through the worker the same way', () async {
    await x.startWorker();
    await x.noteCollection('w.zx', 'X1WWWW');
    await x.addMembers('w.zx', 1, [
      for (var i = 0; i < 1000; i++) (shaHex: sha(5000 + i), size: 1, ext: 'bin', hasText: false),
    ]);
    expect(x.collection('w.zx')!.files, 1000);
    expect(x.holdersOf(sha(5500)).single.holder, 'X1WWWW');
  });
}
