// The files of a torrent kept in ZX archives (torrent_vault_io.dart): packed in
// groups, read by range, taken out, several archives, given to others, and the
// whole torrent as one file that opens without a network.
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:reticulum/reticulum.dart' show NostrCrypto;
import 'package:test/test.dart';
import 'package:xprs_core/src/services/collections/collection_book_io.dart';
import 'package:xprs_core/src/services/collections/collection_pool_io.dart';
import 'package:xprs_core/src/services/collections/torrent_vault_io.dart';

void main() {
  late Directory dir;
  late TorrentVault v;
  final r = Random(7);
  final wasMax = TorrentVault.archiveMax, wasGroup = TorrentVault.groupBytes;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('torrent_vault_');
    v = TorrentVault.debugFresh()..start(dir.path);
  });
  tearDown(() async {
    TorrentVault.archiveMax = wasMax;
    TorrentVault.groupBytes = wasGroup;
    v.stop();
    await CollectionReaderPool.instance.closeAll();
    await CollectionBookPool.instance.closeAll();
    dir.deleteSync(recursive: true);
  });

  Uint8List noise(int n) => Uint8List.fromList([for (var i = 0; i < n; i++) r.nextInt(256)]);
  VaultFile file(String path, List<int> bytes) {
    final f = File('${dir.path}/src/$path')
      ..createSync(recursive: true)
      ..writeAsBytesSync(bytes);
    return (disk: f.path, sha: sha256.convert(bytes).toString(), size: bytes.length, path: path);
  }

  Uint8List hash(String h) => Uint8List.fromList([for (var i = 0; i < 64; i += 2) int.parse(h.substring(i, i + 2), radix: 16)]);

  test('packed by its hash, read by range, given to others, known after a start', () async {
    final film = noise(3 << 20);
    final a = file('Talks/one.mp4', film), b = file('notes.txt', List.filled(40000, 65)), same = file('Talks/again.mp4', film);
    final told = <int>[];
    expect(await v.pack('X6AAAA', '${dir.path}/out', 'Field days', [a, b, same], each: (n) {
      told.add(n);
      return true;
    }), 2, reason: 'the same content is there once');
    expect(told.last, a.size + b.size);
    expect(v.archives('X6AAAA').single, (zx: '${dir.path}/out/Field days files 1.zx', files: 2, bytes: a.size + b.size, mine: true));
    expect(File(v.archives('X6AAAA').single.zx).lengthSync(), lessThan(a.size + 30000), reason: 'words get smaller');
    expect(await v.bytes(a.sha, 2000000, 5000), film.sublist(2000000, 2005000));
    expect((await v.bytes(a.sha, film.length - 10, 100))!.length, 10);
    expect(await v.sound(a.sha), isTrue);
    expect(await v.readRangeAsync(hash(a.sha), 5, 10), film.sublist(5, 15));
    expect((await v.pieceMaskAsync(hash(a.sha), 1 << 20))!.has(0), isTrue);
    v.gives = (_) => false;
    expect(await v.readRangeAsync(hash(a.sha), 5, 10), isNull);

    v.stop();
    await CollectionReaderPool.instance.closeAll();
    v.start(dir.path);
    expect(await v.pack('X6AAAA', '${dir.path}/out', 'Field days', [a]), 0);
    expect(await v.saveTo(a.sha, '${dir.path}/back/one.mp4'), isTrue);
    expect(File('${dir.path}/back/one.mp4').readAsBytesSync(), film);
    expect(File(a.disk).existsSync(), isTrue, reason: 'the files themselves are never touched');
  });

  test('another archive when one is full; stopped between two groups it goes on later', () async {
    TorrentVault.archiveMax = 3 << 20;
    TorrentVault.groupBytes = 1 << 20;
    final files = [for (var i = 0; i < 5; i++) file('f$i.bin', noise(1 << 20))];
    expect(await v.pack('X6AAAA', '${dir.path}/out', 'T', files, each: (n) => n < 2 << 20), 2);
    expect(await v.pack('X6AAAA', '${dir.path}/out', 'T', files), 3);
    expect(v.archives('X6AAAA').map((a) => a.files), [2, 2, 1]);
    for (final f in files) {
      expect(await v.sound(f.sha), isTrue);
    }
    // Taken out: gone from here, and the room is free once it is written again.
    await v.drop([files[0].sha, files[1].sha]);
    expect(v.has(files[0].sha), isFalse);
    expect(await v.tidy('X6AAAA'), greaterThan(1 << 20));
    expect(v.archives('X6AAAA').map((a) => a.files), [2, 1]);
    expect(await v.sound(files[3].sha), isTrue);
    await v.forget('X6AAAA', files: true);
    expect(Directory('${dir.path}/out').listSync().whereType<File>(), isEmpty);
  });

  test('a torrent as one file: saved from a folder and from archives, opened elsewhere, a changed file is not taken', () async {
    final key = NostrCrypto.generateKeyPair().privateKeyHex;
    final a = file('Talks/one.mp4', noise(300000)), b = file('b.bin', noise(70000)), c = file('c.bin', noise(5000));
    final list = await XprsCollectionBook.create('${dir.path}/list0.zx', name: 'Field days', signKey: key);
    await list.addRefs([for (final f in [a, b, c]) (path: f.path, size: f.size, shaHex: f.sha)], signKey: key);
    await list.close();
    await v.pack('X6AAAA', '${dir.path}/out', 'T', [b]);
    final one = '${dir.path}/Field days.zx';
    expect(await v.save(one, '${dir.path}/list0.zx', [a, (disk: '', sha: b.sha, size: b.size, path: b.path), c]), 3);
    expect(dir.listSync().where((e) => e.path.contains('.saving') || e.path.endsWith('.part')), isEmpty);

    final there = Directory('${dir.path}/other')..createSync();
    final w = TorrentVault.debugFresh()..start(there.path);
    final entries = (await TorrentVault.listOf(one, '${there.path}/list.zx'))!;
    expect(File('${there.path}/list.zx').readAsBytesSync(), File('${dir.path}/list0.zx').readAsBytesSync());
    final got = await w.adopt('X6AAAA', one, entries, [
      for (final f in [a, b]) (sha: f.sha, size: f.size, path: f.path),
      (sha: sha256.convert([1]).toString(), size: 1, path: 'missing'),
    ]);
    expect(got.files, 2);
    expect(got.wrong, isEmpty);
    expect(await w.bytes(a.sha, 0, 300000), File(a.disk).readAsBytesSync());
    // It is a file of the person: nothing is written into it, and it stays.
    final was = File(one).lengthSync();
    await w.pack('X6AAAA', '${there.path}/out', 'T', [c]);
    await w.drop([b.sha]);
    await w.tidy('X6AAAA');
    await w.forget('X6AAAA', files: true);
    expect(File(one).lengthSync(), was);
    expect(Directory('${there.path}/out').listSync().whereType<File>(), isEmpty);
    w.stop();

    // Somebody gave it another content under that hash.
    final bad = sha256.convert(noise(10)).toString();
    final x = TorrentVault.debugFresh()..start((Directory('${dir.path}/third')..createSync()).path);
    final no = await x.adopt('X6AAAA', one, {...entries, bad: entries[c.sha]!}, [(sha: bad, size: c.size, path: 'c.bin')]);
    expect(no.files, 0);
    expect(no.wrong, ['c.bin']);
    expect(x.has(bad), isFalse);
    x.stop();
    expect(await TorrentVault.listOf('${dir.path}/list0.zx', '${dir.path}/no.zx'), isNull);
  });

  test('how much room there is', () async {
    expect(await TorrentVault.roomAt('${dir.path}/not/there/yet'), greaterThan(1 << 20));
  });
}
