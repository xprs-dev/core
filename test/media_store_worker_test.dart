// The media store's worker (services/media/media_store_worker.dart): what is
// stored through it is on the asking side at once, and "the file is here" is
// said there.
import 'dart:io';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/media/media_store_worker.dart';

void main() {
  late Directory tmp;
  late MediaArchive a;
  setUp(() {
    tmp = Directory.systemTemp.createTempSync('mediaworker');
    a = MediaArchive.forDirectory(tmp.path);
    MediaStoreWorker.install();
  });
  tearDown(() async {
    a.close();
    MediaStoreWorker.uninstall();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  });

  Uint8List bytes(int n, int seed) =>
      Uint8List.fromList(List<int>.generate(n, (i) => (i * 31 + seed) & 0xff));

  test('a file stored on the worker is read here, and its arrival said here',
      () async {
    final said = <String>[];
    a.onPut = (sha, size, ext) => said.add('$sha $size $ext');
    final data = bytes(700000, 1); // three pieces
    final token = await a.putBytesAsync(data, 'jpg', name: 'lake.jpg');
    expect(await MediaStoreWorker.upFor(a.dbPath), isTrue,
        reason: 'the work went to the worker');
    final ref = MediaRef.parse(token)!;
    expect(a.has(ref.sha256), isTrue);
    expect(a.sizeOf(ref.sha256), data.length);
    expect(a.getMeta(ref.sha256)!.name, 'lake.jpg');
    expect(said, ['${ref.sha256} ${data.length} jpg']);
    expect(await a.getAsync(token), data);
    expect(a.get(token), data, reason: 'and the plain read sees it too');
    // The same bytes through the plain door: one file.
    expect(a.putBytes(data, 'jpg'), token);
  });

  test('an upload in pieces: hashed and filed on the worker', () async {
    final said = <String>[];
    a.onPut = (sha, size, ext) => said.add('$size $ext');
    final data = bytes(600000, 7);
    final up = (await a.beginHostedAsync('eml', originPubHex: '', tier: 0))!;
    for (var at = 0; at < data.length; at += 65536) {
      await up.add(data.sublist(at, (at + 65536).clamp(0, data.length)));
    }
    expect(up.size, data.length);
    final key = await up.finish();
    expect(key, isNotNull);
    expect(a.sizeOf(key!), data.length);
    expect(a.readRange(key, 300000, 16), data.sublist(300000, 300016));
    expect(said, ['${data.length} eml']);
    // Bytes that do not hash to what was promised leave nothing.
    final bad = (await a.beginHostedAsync('bin', originPubHex: '', tier: 2))!;
    await bad.add(bytes(1000, 3));
    expect(await bad.finish(expectKey: key), isNull);
    expect(a.stats().count, 1);
  });

  test('a hosted file through the worker keeps whose it is', () async {
    final token = await a.putHostedAsync(bytes(5000, 9), 'png',
        originPubHex: 'ab' * 32, tier: 2);
    final sha = MediaRef.parse(token)!.sha256;
    expect(a.has(sha), isTrue);
    expect(a.hostedTotals().strangerBytes, 5000);
    expect(await a.getAsync('A' * 43), isNull, reason: 'not held: null');
  });

  test('with no worker the same calls do the work here', () async {
    MediaStoreWorker.uninstall();
    final data = bytes(3000, 2);
    final token = await a.putBytesAsync(data, 'txt');
    expect(await MediaStoreWorker.upFor(a.dbPath), isFalse);
    expect(await a.getAsync(token), data);
    final up = (await a.beginHostedAsync('bin', originPubHex: '', tier: 0))!;
    await up.add(data);
    expect(await up.finish(), MediaRef.parse(token)!.sha256);
  });
}
