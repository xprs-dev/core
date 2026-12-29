// Torrents and files found by words (plan-collections §2d.8): the index an
// archive keeps of the names in the lists it was given, and the side that
// asks several archives and joins what they say.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:test/test.dart';
import 'package:xprs_core/src/services/collections/collection_ref.dart';
import 'package:xprs_core/src/services/collections/torrent_search_io.dart';

/// A key made from a word, and a found thing as `WORD` or `WORD/PLACE`.
final Map<String, String> _names = {};
String _hexOf(String who) {
  final hex = crypto.sha256.convert(utf8.encode(who)).toString();
  _names[hex] = who;
  return hex;
}

String _short(TorrentFound f) {
  final r = parseTorrentRef(f.address)!;
  expect(r.key, f.key, reason: 'the address carries the whole key');
  return [_names[f.key], ...r.names].join('/');
}

void main() {
  late Directory dir;
  late TorrentSearchIndex x;
  setUp(() async {
    dir = Directory.systemTemp.createTempSync('torrent_search_');
    x = TorrentSearchIndex('${dir.path}/words.zx');
    expect(await x.start(), isTrue);
  });
  tearDown(() async {
    x.close();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    dir.deleteSync(recursive: true);
  });

  // A torrent goes by its whole key; the tests name them by a letter.
  String key(String who) => _hexOf(who);
  Future<void> put(String ref, String who, String name, List<String> paths, {int v = 2}) =>
      x.put(ref: ref, key: key(who), name: name, version: v, files: [
        for (final (i, p) in paths.indexed) (path: p, size: 100 + i)
      ]);
  Future<List<String>> find(String q, {int n = 50}) async =>
      [for (final f in await x.find(q, n: n)) _short(f)];

  test('by name and by path, every word, any order, the start of a word', () async {
    await put('a.zx', 'AAAA', 'Field day 2026', [
      'Films/Antenna on the hill.mp4',
      'Photos/Station 01.jpg',
      'Übersicht/Café São Paulo.txt',
      'Документы/Журнал.txt',
    ]);
    await put('b.zx', 'BBBB', 'Other things', ['Field notes.txt', 'day.txt']);
    expect(await find('field day'), contains('AAAA'));
    expect((await find('field day')).first, 'AAAA');
    // The name of the torrent counts for a file in it.
    expect(await find('antenna 2026'), ['AAAA/FILMS/ANTENNA-ON-THE-HILL-MP4']);
    expect(await find('HILL ant'), ['AAAA/FILMS/ANTENNA-ON-THE-HILL-MP4']);
    expect(await find('cafe paulo'), hasLength(1));
    expect(await find('журн'), hasLength(1));
    expect(await find('field antenna nothing'), isEmpty);
    expect(await find('x'), isEmpty, reason: 'one letter is no question');
    expect(await find("day' OR 1=1 --"), isEmpty);
  });

  test('a new version replaces the old names, a forgotten torrent is gone', () async {
    await put('a.zx', 'AAAA', 'Radio', ['old name.txt', 'kept.txt']);
    expect(await x.versionOf('a.zx'), 2);
    await put('a.zx', 'AAAA', 'Radio', ['new name.txt', 'kept.txt'], v: 3);
    expect(await x.versionOf('a.zx'), 3);
    expect(await find('old'), isEmpty);
    expect(await find('kept'), hasLength(1));
    await put('b.zx', 'BBBB', 'Radio two', ['kept.txt']);
    await x.keepOnly({'b.zx'});
    expect(await find('radio'), ['BBBB'], reason: 'the folder, not each file in it');
    expect(await find('radio kept'), ['BBBB/KEPT-TXT']);
    // And again after a start: the numbers go on where they were.
    x.close();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    x = TorrentSearchIndex('${dir.path}/words.zx');
    await x.start();
    await put('c.zx', 'CCCC', 'Radio three', ['kept.txt']);
    expect(await find('kept'), hasLength(2));
  });

  test('a large torrent does not fill the answer, and is quick to search', () async {
    await put('big.zx', 'BIGG', 'Survey', [
      for (var i = 0; i < 20000; i++) 'Tiles/Region ${i % 50}/tile $i.png'
    ]);
    await put('s.zx', 'SMAL', 'Small', ['one tile.png']);
    final sw = Stopwatch()..start();
    final r = await find('tile');
    printOnFailure('${sw.elapsedMilliseconds} ms');
    expect(r.where((f) => f.startsWith('BIGG')).length, TorrentSearchIndex.perTorrent);
    expect(r, contains('SMAL/ONE-TILE-PNG'));
    expect(sw.elapsedMilliseconds, lessThan(2000));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('several archives are asked at once; what each knows is joined', () async {
    final f = TorrentFinder.instance;
    final was = (f.archives, f.ask);
    TorrentFinder.within = const Duration(milliseconds: 300);
    addTearDown(() {
      f
        ..archives = was.$1
        ..ask = was.$2;
      TorrentFinder.within = const Duration(seconds: 25);
      TorrentSearchIndex.instance = null;
    });
    TorrentSearchIndex.instance = null;
    Map<String, Object?> row(String x6, [String path = '']) =>
        {'address': torrentAddressOf(key(x6)), 'name': 'n', 'files': 1, 'bytes': 2, if (path.isNotEmpty) 'path': path};
    f
      ..archives = (() => ['X3ONE', 'X3TWO', 'X3GONE', 'X3SLOW'])
      ..ask = (call, q) async => switch (call) {
            'X3ONE' => [row('AAAA', 'a.txt'), row('AAAA')],
            'X3TWO' => [row('AAAA'), row('BBBB'), 'nonsense', {'address': '@X6ABCD'}],
            'X3SLOW' => await Completer<List<Object?>?>().future,
            _ => throw StateError('not reached'),
          };
    final steps = <List<String>>[];
    final r = await f.find('radio', (all) => steps.add([for (final t in all) _short(t)]));
    expect((r.asked, r.answered), (4, 2));
    expect(r.silent, unorderedEquals(['X3GONE', 'X3SLOW']), reason: 'said to whoever searched');
    expect(steps.last, ['AAAA', 'BBBB', 'AAAA/A-TXT']);
  });
}
