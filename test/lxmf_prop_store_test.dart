// The zx store an archiver keeps sealed LXMF mail in (app/docs/lxmf.md 3).
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/reticulum/lxmf_prop_store.dart';

Uint8List _b(int fill, int n) => Uint8List(n)..fillRange(0, n, fill);

void main() {
  late Directory dir;
  setUp(() async => dir = await Directory.systemTemp.createTemp('lxprop_'));
  tearDown(() async => dir.delete(recursive: true));

  test('put, list for the recipient (smallest first), get, remove', () async {
    final s = LxmfPropZxStore(dir.path);
    final bob = _b(0xb0, 16), eve = _b(0xe0, 16);
    expect(await s.put(_b(1, 32), bob, _b(0x11, 300), 16), isTrue);
    expect(await s.put(_b(2, 32), bob, _b(0x22, 100), 16), isTrue);
    expect(await s.put(_b(3, 32), eve, _b(0x33, 50), 16), isTrue);
    expect(await s.put(_b(1, 32), bob, _b(0x11, 300), 16), isFalse,
        reason: 'held already');
    final held = await s.heldFor(bob);
    expect(held.map((h) => h.size), [100, 300]);
    expect(await s.get(_b(2, 32)), _b(0x22, 100));
    expect(await s.remove(_b(2, 32), eve), isFalse,
        reason: 'only the recipient purges');
    expect(await s.remove(_b(2, 32), bob), isTrue);
    expect(await s.has(_b(2, 32)), isFalse);
    expect(s.count, 2);
    expect(s.bytes, 350);
    s.close();
  });

  test('the oldest goes first past the cap', () async {
    final s = LxmfPropZxStore(dir.path, maxBytes: 1000);
    final bob = _b(0xb0, 16);
    for (var i = 1; i <= 4; i++) {
      expect(await s.put(_b(i, 32), bob, _b(i, 400), 16), isTrue);
    }
    expect(s.bytes, lessThanOrEqualTo(1000));
    expect(await s.has(_b(1, 32)), isFalse);
    expect(await s.has(_b(4, 32)), isTrue);
    expect(s.evicted, 2);
    s.close();
  });

  test('kept across a restart, totals read back', () async {
    final a = LxmfPropZxStore(dir.path);
    await a.put(_b(9, 32), _b(0xb0, 16), _b(9, 200), 16);
    a.close();
    final b = LxmfPropZxStore(dir.path);
    expect(await b.get(_b(9, 32)), _b(9, 200));
    expect(b.count, 1);
    expect(b.bytes, 200);
    b.close();
  });
}
