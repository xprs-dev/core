import 'package:reticulum/reticulum.dart' show NostrCrypto;
import 'package:test/test.dart';
import 'package:xprs_core/src/services/collections/torrent_directory.dart';
import 'package:xprs_core/src/services/collections/torrent_search_io.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

void main() {
  group('the fewest archives that answer for every torrent', () {
    const where = {
      'X6AAAA': ['X3DEV1', 'X3ONE', 'X3TWO', 'X3SIX'],
      'X6BBBB': ['X3DEV1', 'X3ONE', 'X3TWO', 'X3SIX'],
      'X6CCCC': ['X3DEV2', 'X3TWO', 'X3TEN'],
      'X6DDDD': ['X3DEV3'],
    };

    test('each torrent once, the device of somebody only when no archive is named', () {
      expect(torrentCover(where), [(call: 'X3TWO', n: 3), (call: 'X3DEV3', n: 1)]);
    });

    test('one not reached: the others of the same torrents take its place', () {
      expect(torrentCover(where, not: {'X3TWO'}),
          [(call: 'X3ONE', n: 2), (call: 'X3DEV3', n: 1), (call: 'X3TEN', n: 1)]);
      expect(torrentCover(where, not: {'X3TWO', 'X3TEN'}).map((k) => k.call), contains('X3DEV2'),
          reason: 'no archive of it is left: its device');
    });

    test('among equals the one that answered before', () {
      expect(torrentCover({'X6AAAA': ['X3D', 'X3ONE', 'X3TWO']}, rank: (c) => c == 'X3TWO' ? 1 : 0),
          [(call: 'X3TWO', n: 1)]);
    });

    test('ten thousand torrents', () {
      final many = {
        for (var i = 0; i < 10000; i++)
          'X6${i.toRadixString(36).toUpperCase().padLeft(4, '0')}': [
            'X3D$i', 'X3A${i % 200}', 'X3A${(i * 7 + 1) % 200}', 'X3A${(i * 13 + 5) % 200}',
          ],
      };
      final t = Stopwatch()..start();
      final c = torrentCover(many, max: 500);
      expect(c.fold<int>(0, (n, k) => n + k.n), 10000);
      expect(c.length, lessThan(130), reason: '${c.length} of 200 archives');
      expect(t.elapsedMilliseconds, lessThan(1500));
    });
  });

  const npub = 'npub1n5k53fd3csvu9gsj75yk9p6ccxhk2kdhasqj5am4na30gfhwp8ysn5669j';
  final hex = NostrCrypto.decodeNpub(npub).toLowerCase();
  XprsPacket p(String w) => XprsPacket.parse(w)!;

  TorrentDirectory dir() => TorrentDirectory(
        rows: () => [
          p('t:mailbox f:X6AAAA ts:2026-12-29_10:00:00 hold:X3DEV1,X3ONE,X3TWO archive:X3DEV1,X3ONE,X3TWO'),
          p('t:mailbox f:X6BBBB ts:2026-12-29_10:00:00 hold:X3DEV2'),
        ],
        identities: () => [
          p('t:identity f:X6AAAA ts:2026-12-29_10:00:00 k:$npub nick:Harbour_maps'),
          p('t:identity f:X6BBBB ts:2026-12-29_10:00:00 k:$npub'),
          p('t:identity f:X6BBBB ts:2026-12-28_10:00:00 k:$npub nick:Harbour_letters'),
        ],
      );

  test('names are found with nobody in reach, a private one is not', () {
    expect(dir().named('harb'), [(key: hex, name: 'Harbour maps')]);
    expect(dir().named('harbour letters'), isEmpty);
    expect(dir().named(''), isEmpty);
  });

  test('what an archive answers when asked whom to ask', () {
    expect(dir().reply(), {
      'ok': true,
      'torrents': 2,
      'archives': [
        {'call': 'X3DEV2', 'n': 1},
        {'call': 'X3ONE', 'n': 1},
      ],
    });
    expect(dir().reply(not: {'X3ONE', 'X3DEV2'}), {
      'ok': true,
      'torrents': 2,
      'archives': [
        {'call': 'X3TWO', 'n': 1}
      ],
    });
  });

  group('a search', () {
    final f = TorrentFinder.instance;
    Map<String, Object?> row(String name, {String path = ''}) => {
          'address': 'X6${npub.substring(5)}', 'name': name, 'files': 3, 'bytes': 9,
          if (path.isNotEmpty) ...{'path': path, 'size': 4},
        };
    late List<String> asked;
    setUp(() {
      asked = [];
      TorrentDirectory.instance = TorrentDirectory(rows: () => const [], identities: () => const []);
    });

    test('goes on to the archives the near ones name', () async {
      f
        ..archives = (() => ['X3NEAR'])
        ..askWhere = ((c, not) async => c == 'X3NEAR' ? ['X3FAR'] : null)
        ..ask = (c, q) async {
          asked.add(c);
          return c == 'X3FAR' ? [row('Harbour maps', path: 'pier.png')] : <Object?>[];
        };
      var last = const <TorrentFound>[];
      final r = await f.find('pier', (l) => last = l);
      expect(asked, ['X3NEAR', 'X3FAR']);
      expect(last.single.path, 'pier.png');
      expect(r.answered, r.asked);
      expect(r.silent, isEmpty);
    });

    test('one that is not there is replaced by another of its torrents, and named', () async {
      final not = <Set<String>>[];
      f
        ..archives = (() => ['X3NEAR'])
        ..askWhere = (c, n) async {
          not.add(n);
          return n.contains('X3FAR') ? ['X3SPARE'] : ['X3FAR'];
        }
        ..ask = (c, q) async {
          asked.add(c);
          return switch (c) { 'X3FAR' => null, 'X3SPARE' => [row('Harbour maps')], _ => <Object?>[] };
        };
      var last = const <TorrentFound>[];
      final r = await f.find('harbour', (l) => last = l);
      expect(asked, ['X3NEAR', 'X3FAR', 'X3SPARE']);
      expect(not.last, {'X3FAR'});
      expect(last.single.name, 'Harbour maps');
      expect(r.silent, ['X3FAR']);
    });

    test('with nobody in reach the names known here are found', () async {
      TorrentDirectory.instance = dir();
      f
        ..archives = (() => const [])
        ..askWhere = ((_, _) async => null)
        ..ask = (c, q) async {
          asked.add(c);
          return null;
        };
      var last = const <TorrentFound>[];
      final r = await f.find('harbour', (l) => last = l);
      expect(last.single.name, 'Harbour maps');
      expect(r.answered, 0);
      expect(r.silent, containsAll(['X3ONE', 'X3TWO']));
    });
  });
}
