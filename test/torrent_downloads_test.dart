// A torrent file by its hash: archives name the holders, pieces come from all
// of them to disk, what is here is served on while the rest comes, and a
// restart goes on where it was.
import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/collections/torrent_downloads_io.dart';
import 'package:xprs_core/src/services/collections/torrent_lists_io.dart';
import 'package:xprs_core/src/services/collections/torrent_part_io.dart';
import 'package:xprs_core/src/services/collections/torrent_play_io.dart';
import 'package:xprs_core/src/services/collections/torrent_tracker.dart';
import 'package:xprs_core/src/services/folders/folder_event.dart'
    show pieceSizeForFile;
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_ingest.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_vocab.dart';

String hex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

class _Seed {
  _Seed(this.id, this.bytes, this.list);
  final RnsIdentity id;
  final Uint8List bytes, list;
  int given = 0;
  bool up = true;
  int msEach = 1;
}

class _Peer implements SwarmPeer {
  _Peer(this.s, this.mask);
  final _Seed s;
  @override
  PieceMask? mask;
  @override
  bool dead = false;
  @override
  bool get direct => false;
  @override
  Future<Uint8List?> range(int o, int n) async {
    await Future<void>.delayed(Duration(milliseconds: s.msEach));
    if (!s.up) {
      dead = true;
      return null;
    }
    s.given += n;
    return Uint8List.fromList(s.bytes.sublist(o, o + n));
  }

  @override
  Future<void> refresh() async {}
  @override
  void close() => dead = true;
}

void main() {
  late Directory dir;
  late Uint8List bytes, list;
  late String sha, ph;
  late List<_Seed> seeds;
  late TorrentTracker tracker;
  final asked = <String>[];
  var known = <String>['X3SEEDA', 'X3SEEDB'];

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('torrent-dl');
    final r = Random(5);
    bytes = Uint8List((5 << 20) + 12345);
    for (var i = 0; i < bytes.length; i++) {
      bytes[i] = r.nextInt(256);
    }
    final cut = TorrentLists.cutterFor(bytes.length)!..add(bytes, bytes.length);
    list = cut.close();
    sha = hex(crypto.sha256.convert(bytes).bytes);
    ph = hex(crypto.sha256.convert(list).bytes);
    seeds = [
      for (var i = 0; i < 2; i++)
        _Seed(await RnsIdentity.generate(), bytes, list)
    ];
    asked.clear();
    known = ['X3SEEDA', 'X3SEEDB'];
    TorrentTracker.within = const Duration(milliseconds: 300);
    TorrentDownloads.lookAgain = const [Duration(milliseconds: 100)];
    PieceSwarm.reopenFirst = const Duration(milliseconds: 2);
    // An archive as the server answers: 404, and who to try.
    tracker = TorrentTracker.debugFresh()
      ..self = (() => 'X3MEEEE')
      ..archives = (() => ['X3ARCH'])
      ..tierOf = ((_) => 0)
      ..reach = ((c, by) async =>
          c == 'X3SEEDA' ? seeds[0].id : c == 'X3SEEDB' ? seeds[1].id : null)
      ..send = (w) async {
        asked.add(w);
        final q = XprsPacket.parse(w)!;
        XprsIngest.dispatchResult(XprsPacket.of({
          't': 'result',
          'f': 'X3ARCH',
          'd': 'X3MEEEE',
          'ts': xprsNowTs(),
          'r': xprsIdentifier(q),
          'code': '404',
          // With holders the size, as an archive says them (12.9.2).
          if (known.isNotEmpty) 'size': '${bytes.length}',
          'm': known.isEmpty ? null : 'try ${known.join(',')}',
        }));
      };
  });
  tearDown(() => dir.deleteSync(recursive: true));

  Future<TorrentDownloads> open() async {
    final t = TorrentDownloads.debugFresh()
      ..tracker = tracker
      ..self = (() => 'X3MEEEE')
      ..rangeOf = ((id, h, o, n) async {
        final s = seeds.firstWhere((s) => s.id.hexHash == id.hexHash);
        if (!s.up) return null;
        final b = hex(h) == ph ? s.list : hex(h) == sha ? s.bytes : null;
        if (b == null) return null;
        return (bytes: Uint8List.fromList(b.sublist(o, o + n)), size: b.length);
      })
      ..swarmFor = ({
        required fileHash,
        required size,
        required pieceSize,
        required hashes,
        required verify,
        required already,
        required order,
        required onProgress,
      }) =>
          PieceSwarm(
              size: size,
              pieceSize: pieceSize,
              hashes: hashes,
              already: already,
              order: order,
              verify: verify,
              onProgress: onProgress,
              accept: (_, _) async {},
              open: (src) async {
                final s = seeds
                    .firstWhere((s) => s.id.hexHash == src.identity.hexHash);
                return s.up ? _Peer(s, PieceMask.full(size, pieceSize)) : null;
              });
    await t.start('${dir.path}/collections');
    return t;
  }

  Future<void> until(bool Function() ok, String what) async {
    for (var i = 0; i < 400 && !ok(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    expect(ok(), isTrue, reason: what);
  }

  TorrentDownload film(TorrentDownloads t, {String? list, bool now = false}) =>
      t.add(
          x6: 'X6FILM',
          name: 'Films',
          path: 'Old/A trip.mp4',
          shaHex: sha,
          size: bytes.length,
          ext: 'mp4',
          pieceList: list ?? ph,
          now: now);

  test('played while it comes: in order, from where the player is', () async {
    final t = await open()
      ..player = TorrentPlay.debugFresh();
    addTearDown(t.player.stop);
    for (final s in seeds) {
      s.msEach = 60;
    }
    final d = film(t);
    await until(() => d.have > 0, 'something is here');
    final u = (await t.play(sha))!;
    final http = HttpClient();
    addTearDown(http.close);
    Future<Uint8List> get(String range) async {
      final q = await http.getUrl(u);
      q.headers.set('range', range);
      final b = BytesBuilder();
      await (await q.close()).forEach(b.add);
      return b.takeBytes();
    }

    final end = await get('bytes=-5000');
    expect(end, bytes.sublist(bytes.length - 5000));
    expect(d.state, TorrentState.loading, reason: 'the end before the rest');
    expect(d.order, PieceOrder.sequential);
    expect(await get('bytes=0-'), bytes);
    await until(() => d.state == TorrentState.done, 'done');
    expect(await get('bytes=100-199'), bytes.sublist(100, 200));
    await t.stop();
  });

  test('by its hash: the archive names the holders, both give, it is whole',
      () async {
    final t = await open();
    final holding = <String>[];
    t.onHolding = holding.add;
    final d = film(t);
    await until(() => d.state == TorrentState.done, 'done');
    expect(File(d.file).readAsBytesSync(), bytes);
    expect(d.file, endsWith('/files/Films/Old/A trip.mp4'));
    expect(asked.single, contains('q:have file:'));
    expect(asked.single, isNot(contains('X6FILM')),
        reason: 'a file is asked for by its hash and nothing else');
    expect(seeds[0].given, greaterThan(1 << 20));
    expect(seeds[1].given, greaterThan(1 << 20));
    expect(holding, contains('X6FILM'));
    expect(File('${d.file}.part').existsSync(), isFalse);
    expect(File('${d.file}.part.have').existsSync(), isFalse);

    // And it is a source now, for the file and for its piece list.
    final h = Uint8List.fromList(crypto.sha256.convert(bytes).bytes);
    final m = await t.pieceMaskAsync(h, pieceSizeForFile(bytes.length));
    expect(m!.isComplete, isTrue);
    expect(await t.readRangeAsync(h, 1000, 50), bytes.sublist(1000, 1050));
    final lh = Uint8List.fromList(crypto.sha256.convert(list).bytes);
    expect(await t.readRangeAsync(lh, 0, list.length), list);
    await t.stop();
  });

  test('stopped half way it gives what it has, and a restart goes on',
      () async {
    seeds[0].msEach = seeds[1].msEach = 25;
    var t = await open();
    var d = film(t);
    await until(() => d.have > 3 << 20, 'some of it');
    final h = Uint8List.fromList(crypto.sha256.convert(bytes).bytes);
    final ps = pieceSizeForFile(bytes.length);
    final m = (await t.pieceMaskAsync(h, ps))!;
    expect(m.held, greaterThan(3));
    expect(m.isComplete, isFalse);
    final one = [for (var i = 0; i < m.count; i++) if (m.has(i)) i].first;
    final none = [for (var i = 0; i < m.count; i++) if (!m.has(i)) i].last;
    expect(await t.readRangeAsync(h, one * ps, 10),
        bytes.sublist(one * ps, one * ps + 10));
    // It goes on loading meanwhile: bytes only when that piece has come since.
    final late = await t.readRangeAsync(h, none * ps, 10);
    if (late != null) {
      expect((await t.pieceMaskAsync(h, ps))!.has(none), isTrue,
          reason: 'never bytes that are not here');
      expect(late, bytes.sublist(none * ps, none * ps + 10));
    }
    await t.stop();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    final had = (await TorrentPart.have('${d.file}.part', bytes.length)).length;
    expect(had, greaterThan(6));

    seeds[0].given = seeds[1].given = 0;
    t = await open();
    d = t.byHash(sha)!;
    await until(() => d.state == TorrentState.done, 'done after a restart');
    expect(File(d.file).readAsBytesSync(), bytes);
    expect(seeds[0].given + seeds[1].given, lessThan(bytes.length - (had - 6) * ps),
        reason: 'what was here is not fetched again');
    await t.stop();
  });

  test('nobody has it yet: it waits, and goes on when somebody does', () async {
    known = [];
    final t = await open();
    final d = film(t);
    await until(() => asked.length > 2, 'asked again');
    expect(d.state, TorrentState.finding);
    known = ['X3SEEDB'];
    await until(() => d.state == TorrentState.done, 'done');
    expect(seeds[0].given, 0);
    await t.stop();
  });

  test('paused it stops, resumed it finishes; removed nothing is left',
      () async {
    seeds[0].msEach = seeds[1].msEach = 25;
    final t = await open();
    final d = film(t);
    await until(() => d.have > 1 << 20, 'some of it');
    t.pause(sha);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    final at = d.have;
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(d.have, at);
    expect(d.state, TorrentState.paused);
    t.resume(sha);
    await until(() => d.have > at, 'it moves again');
    await t.remove(sha);
    expect(t.byHash(sha), isNull);
    expect(File('${d.file}.part').existsSync(), isFalse);
    await t.stop();
  });

  test('a small file: whole from one holder, a wrong one is not believed',
      () async {
    final small = Uint8List.fromList(bytes.sublist(0, 700000));
    final wrong = Uint8List.fromList(small)..[5] ^= 1;
    bytes = small;
    sha = hex(crypto.sha256.convert(small).bytes);
    seeds = [
      _Seed(seeds[0].id, wrong, list),
      _Seed(seeds[1].id, small, list),
    ];
    final t = await open();
    final d = t.add(
        x6: 'X6FILM', name: 'Films', path: 'note.pdf', shaHex: sha,
        size: small.length, ext: 'pdf');
    await until(() => d.have == small.length, 'read');
    // The first holder is asked again only after the other was tried.
    known = ['X3SEEDB'];
    await until(() => d.state == TorrentState.done, 'done');
    expect(File(d.file).readAsBytesSync(), small);
    await t.stop();
  });

  test('a small file does not wait for holders that have gone', () async {
    final small = Uint8List.fromList(bytes.sublist(0, 700000));
    bytes = small;
    sha = hex(crypto.sha256.convert(small).bytes);
    seeds = [seeds[0], _Seed(seeds[1].id, small, list)];
    // Seven that say nothing for a second each, then the one that has it.
    final gone = {
      for (var i = 0; i < 7; i++) 'X3GONE$i': await RnsIdentity.generate()
    };
    known = [...gone.keys, 'X3SEEDB'];
    tracker.reach = (c, by) async => gone[c] ?? seeds[1].id;
    final t = await open();
    final real = t.rangeOf;
    t.rangeOf = (id, h, o, n) async {
      if (id.hexHash == seeds[1].id.hexHash) return real(id, h, o, n);
      await Future<void>.delayed(const Duration(seconds: 1));
      return null;
    };
    final clock = Stopwatch()..start();
    final d = t.add(
        x6: 'X6FILM', name: 'Films', path: 'note.pdf', shaHex: sha,
        size: small.length, ext: 'pdf');
    await until(() => d.state == TorrentState.done, 'done');
    expect(clock.elapsedMilliseconds, lessThan(3000), reason: 'one after another: seven');
    expect(File(d.file).readAsBytesSync(), small);
    await t.stop();
  });

  test('two files of one name do not overwrite each other', () async {
    final t = await open();
    final a = film(t);
    await until(() => a.state == TorrentState.done, 'done');
    final other = Uint8List.fromList(bytes.sublist(0, 1000));
    final b = t.add(
        x6: 'X6OTHR', name: 'Films', path: 'Old/A trip.mp4',
        shaHex: hex(crypto.sha256.convert(other).bytes), size: 1000);
    expect(b.file, endsWith('/Films/Old/A trip (2).mp4'));
    await t.stop();
  });
}
