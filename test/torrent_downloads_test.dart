// A torrent file by its hash: archives name the holders, pieces come from all
// of them to disk, what is here is served on while the rest comes, and a
// restart goes on where it was.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/collections/torrent_desk_io.dart';
import 'package:xprs_core/src/services/collections/torrent_downloads_io.dart';
import 'package:xprs_core/src/services/collections/torrent_lists_io.dart';
import 'package:xprs_core/src/services/collections/torrent_part_io.dart';
import 'package:xprs_core/src/services/collections/torrent_play_io.dart';
import 'package:xprs_core/src/services/collections/torrent_tracker.dart';
import 'package:xprs_core/src/services/collections/torrent_twin_io.dart';
import 'package:xprs_core/src/services/collections/collection_shelf_io.dart';
import 'package:xprs_core/src/services/folders/folder_event.dart'
    show pieceSizeForFile;
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_ingest.dart';
import 'package:xprs_core/src/services/xprs/xprs_knock.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_vocab.dart';

String hex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

class _Seed {
  _Seed(this.id, this.bytes, this.list);
  final RnsIdentity id;
  final Uint8List bytes, list;
  int given = 0;
  bool up = true, gives = true;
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
    if (!s.up || !s.gives) {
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

  Future<TorrentDownloads> open({String at = 'collections', String? to, TorrentTwin Function(TorrentDownloads)? twin}) async {
    final t = TorrentDownloads.debugFresh();
    twin?.call(t);
    t
      ..root = to == null ? null : (() => to)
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
    await t.start('${dir.path}/$at');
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

  // ── The folder looks like the torrent (plan-torrents-terminal.md 4) ──

  test('a file that lies there with the right hash is taken, not fetched', () async {
    final at = File('${dir.path}/collections/files/Films/Old/A trip.mp4')
      ..createSync(recursive: true)
      ..writeAsBytesSync(bytes);
    final t = await open();
    final holding = <String>[];
    t.onHolding = holding.add;
    final d = film(t);
    await until(() => d.state == TorrentState.done, 'done');
    expect(d.file, at.path);
    expect(asked, isEmpty, reason: 'nobody is asked for it');
    expect(seeds[0].given + seeds[1].given, 0);
    expect(holding, contains('X6FILM'));
    await t.stop();
  });

  test('another file of that name keeps it', () async {
    final at = File('${dir.path}/collections/files/Films/Old/A trip.mp4')
      ..createSync(recursive: true)
      ..writeAsBytesSync(Uint8List(bytes.length));
    final t = await open();
    final d = film(t);
    await until(() => d.state == TorrentState.done, 'done');
    expect(d.file, endsWith('/Films/Old/A trip (2).mp4'));
    expect(File(d.file).readAsBytesSync(), bytes);
    expect(at.readAsBytesSync(), Uint8List(bytes.length));
    await t.stop();
  });

  test('a file that came to lie there while it loads is not written over', () async {
    seeds[0].msEach = seeds[1].msEach = 25;
    final t = await open();
    final d = film(t);
    await until(() => d.have > 1 << 20, 'some of it');
    final at = File(d.file)..writeAsStringSync('mine');
    await until(() => d.state == TorrentState.done, 'done');
    expect(at.readAsStringSync(), 'mine');
    expect(d.file, endsWith('/A trip (2).mp4'));
    expect(File(d.file).readAsBytesSync(), bytes);
    await t.stop();
  });

  test('called something else in the torrent: also here, whole or on its way', () async {
    final t = await open();
    final d = film(t);
    await until(() => d.state == TorrentState.done, 'done');
    final was = d.file;
    await t.calledNow(d, 'New/Deep/The trip.mp4');
    expect(d.file, endsWith('/files/Films/New/Deep/The trip.mp4'));
    expect(File(d.file).readAsBytesSync(), bytes);
    expect(File(was).existsSync(), isFalse);
    expect(File(was).parent.existsSync(), isFalse, reason: 'an empty folder goes');
    expect(d.under, endsWith('/files'));
    await t.remove(sha, deleteFile: true);

    seeds[0].msEach = seeds[1].msEach = 25;
    final e = film(t);
    await until(() => e.have > 1 << 20, 'some of it');
    await t.calledNow(e, 'The trip.mp4');
    expect(e.goesTo('X6FILM', 'The trip.mp4'), isTrue);
    await until(() => e.state == TorrentState.done, 'done');
    expect(e.path, 'The trip.mp4');
    expect(e.file, endsWith('/files/Films/The trip.mp4'));
    expect(Directory('${dir.path}/collections/files/Films/Old').existsSync(), isFalse);
    await t.stop();
  });

  test('in the torrent twice, and in another one: here as often', () async {
    var t = await open()
      ..wholeFolders = true;
    var d = film(t);
    await t.alsoAt(d, 'X6FILM', 'Films', 'Best/One.mp4');
    await until(() => d.state == TorrentState.done, 'done');
    final twin = File('${dir.path}/collections/files/Films/Best/One.mp4');
    await until(() => twin.existsSync(), 'the second place');
    await t.alsoAt(d, 'X6OTHR', 'Holiday', 'Trip.mp4');
    final other = File('${dir.path}/collections/files/Holiday/Trip.mp4');
    expect(twin.readAsBytesSync(), bytes);
    expect(other.readAsBytesSync(), bytes);
    await t.stop();

    // Kept over a restart; the first torrent goes, the other keeps its file.
    t = await open()
      ..wholeFolders = true;
    d = t.byHash(sha)!;
    expect(d.also.map((a) => a.path), ['Best/One.mp4', 'Trip.mp4']);
    final was = d.file;
    await t.remove(sha, deleteFile: true);
    expect(File(was).existsSync() || twin.existsSync(), isFalse);
    expect(t.byHash(sha)!.x6, 'X6OTHR');
    expect(t.byHash(sha)!.file, other.path);
    expect(other.readAsBytesSync(), bytes);
    await t.stop();
  });

  test('two torrents of one name have it at one place: one goes, the file stays', () async {
    final t = await open()
      ..wholeFolders = true;
    final d = film(t);
    await until(() => d.state == TorrentState.done, 'done');
    await t.alsoAt(d, 'X6TWIN', 'Films', 'Old/A trip.mp4');
    expect(d.also.single.file, d.file);
    expect(t.placesOf('X6TWIN').single.path, 'Old/A trip.mp4');
    expect(await t.removeFrom('X6TWIN', deleteFile: true), 1);
    expect(d.also, isEmpty);
    expect(File(d.file).readAsBytesSync(), bytes);

    await t.alsoAt(d, 'X6TWIN', 'Films', 'Old/A trip.mp4');
    expect(await t.removeFrom('X6FILM', deleteFile: true), 1);
    expect(t.byHash(sha)!.x6, 'X6TWIN');
    expect(File(t.byHash(sha)!.file).readAsBytesSync(), bytes);
    expect(await t.removeFrom('X6TWIN', deleteFile: true), 1);
    expect(t.all, isEmpty);
    expect(File(d.file).existsSync(), isFalse);
    await t.stop();
  });

  test('on its way for two torrents: one goes, it comes for the other', () async {
    final t = await open()
      ..wholeFolders = true;
    seeds[0].msEach = seeds[1].msEach = 40;
    final d = film(t);
    await until(() => d.have > 1 << 20, 'some of it');
    await t.alsoAt(d, 'X6OTHR', 'Holiday', 'Trip.mp4');
    await t.removeFrom('X6FILM');
    expect(t.placesOf('X6FILM'), isEmpty);
    await until(() => t.byHash(sha)?.state == TorrentState.done, 'done');
    expect(File('${dir.path}/collections/files/Holiday/Trip.mp4').readAsBytesSync(), bytes);
    expect(Directory('${dir.path}/collections/files/Films/Old').listSync(), isEmpty);
    await t.stop();
  });

  test('another folder: what is here goes there, also what is on its way', () async {
    final small = Uint8List.fromList(bytes.sublist(0, 700000));
    final smallSha = hex(crypto.sha256.convert(small).bytes);
    final t = await open();
    final real = t.rangeOf;
    t.rangeOf = (id, h, o, n) async => hex(h) == smallSha
        ? (bytes: Uint8List.fromList(small.sublist(o, min(o + n, small.length))), size: small.length)
        : real(id, h, o, n);
    final a = t.add(x6: 'X6FILM', name: 'Films', path: 'note.pdf', shaHex: smallSha,
        size: small.length, ext: 'pdf');
    await until(() => a.state == TorrentState.done, 'the small one');
    seeds[0].msEach = seeds[1].msEach = 40;
    final d = film(t);
    await until(() => d.have > 1 << 20, 'some of the large one');
    final from = '${dir.path}/collections/files', to = '${dir.path}/other disk';
    Directory(to).createSync();
    t.root = () => to;
    seeds[0].given = seeds[1].given = 0;
    final had = d.have;
    expect(t.elsewhere.map((d) => d.under), [from, from]);
    expect(await t.moveAll(t.elsewhere, to), isEmpty);
    expect(t.elsewhere, isEmpty);
    // To where it is already: nothing happens to it.
    expect(await t.moveAll([a], to), isEmpty);
    expect(File(a.file).readAsBytesSync(), small);
    expect(File('$to/Films/note.pdf').readAsBytesSync(), small);
    await until(() => d.state == TorrentState.done, 'the large one');
    expect(d.file, '$to/Films/Old/A trip.mp4');
    expect(File(d.file).readAsBytesSync(), bytes);
    expect(seeds[0].given + seeds[1].given, lessThan(bytes.length - had + (6 << 18)),
        reason: 'what was here is not fetched again');
    expect(Directory('$from/Films').existsSync(), isFalse, reason: 'nothing left behind');
    await t.stop();
  });

  test('a holder that says nothing holds up neither pause nor another folder', () async {
    // 2026-12-29: `folder DIR` moved nothing for a minute and a half, until the
    // question to a holder that had gone was given up.
    final t = await open();
    final silent = Completer<void>();
    var asks = 0;
    t.rangeOf = (id, h, o, n) async {
      asks++;
      await silent.future;
      return null;
    };
    addTearDown(() => silent.isCompleted ? null : silent.complete());
    final d = film(t);
    await until(() => asks > 0, 'somebody was asked');
    final to = '${dir.path}/other disk';
    Directory(to).createSync();
    t.root = () => to;
    expect(await t.moveAll(t.elsewhere, to).timeout(const Duration(seconds: 2)), isEmpty);
    expect(d.under, to);
    t.pause(d.shaHex);
    await until(() => d.state == TorrentState.paused, 'paused');
    await t.stop().timeout(const Duration(seconds: 2));
  });

  test('a disk that is away: nothing goes under its name', () async {
    final disk = Directory('${dir.path}/disk')..createSync();
    final t = await open()
      ..rootChosen = true
      ..root = (() => disk.path);
    disk.deleteSync();
    final d = film(t);
    await until(() => d.state == TorrentState.failed, 'told');
    expect(d.error, 'the folder ${disk.path} is not there');
    expect(disk.existsSync(), isFalse);
    // Nor by what else touches the folder.
    d.state = TorrentState.done;
    t.wholeFolders = true;
    await t.calledNow(d, 'New/The trip.mp4');
    await t.alsoAt(d, 'X6OTHR', 'Holiday', 'Trip.mp4');
    expect(disk.existsSync(), isFalse);
    d
      ..also = const []
      ..renamed = null
      ..state = TorrentState.failed;
    t.wholeFolders = false;
    disk.createSync();
    t.resume(sha);
    await until(() => d.state == TorrentState.done, 'there again');
    // What is on it is still known when it is away at a start.
    await t.stop();
    disk.renameSync('${disk.path} away');
    final u = TorrentDownloads.debugFresh()
      ..rootChosen = true
      ..root = (() => disk.path);
    await u.start('${dir.path}/collections');
    expect(u.byHash(sha)?.state, TorrentState.done);
    await u.stop();
  });

  test('a disk that refuses says why, and it is not looked for again', () async {
    // /dev/full takes nothing: every write to it finds the disk full.
    if (!File('/dev/full').existsSync()) return;
    expect(torrentDiskFault(const FileSystemException('x', 'y', OSError('No space', 28))),
        'the disk is full');
    final t = await open();
    final d = t.add(x6: 'X6FILM', name: 'Films', path: 'note.pdf', shaHex: 'ab' * 32,
        size: 700000, ext: 'pdf');
    t.rangeOf = (id, h, o, n) async => (bytes: Uint8List(min(n, 700000 - o)), size: 700000);
    // Its place on the way is that device.
    Directory(File(d.file).parent.path).createSync(recursive: true);
    Link('${d.file}.part').createSync('/dev/full');
    await until(() => d.state == TorrentState.failed, 'told');
    expect(d.error, 'the disk is full');
    await t.stop();
  });

  group('small files of one torrent:', () {
    final files = <String, Uint8List>{};
    TorrentDownload one(TorrentDownloads t, int n) {
      final b = Uint8List.fromList(List.filled(3000, n));
      final h = hex(crypto.sha256.convert(b).bytes);
      files[h] = b;
      return t.add(x6: 'X6PICS', name: 'Pictures', path: '$n.png', shaHex: h, size: 3000, ext: 'png');
    }

    late List<String> from;
    late Future<bool> Function(int seed) gives;
    Future<TorrentDownloads> shop() async {
      from = [];
      gives = (_) async => true;
      return await open()
        ..rangeOf = (id, h, o, n) async {
          final s = seeds.indexWhere((s) => s.id.hexHash == id.hexHash);
          from.add('$s');
          if (!await gives(s)) return null;
          return (bytes: Uint8List.sublistView(files[hex(h)]!, o, o + n), size: 3000);
        };
    }

    test('who gave one is asked for the next, and no archive', () async {
      known = ['X3SEEDB'];
      final t = await shop();
      final a = one(t, 1);
      await until(() => a.state == TorrentState.done, 'the first');
      expect(asked, hasLength(1));
      known = ['X3SEEDA', 'X3SEEDB'];
      final b = one(t, 2), c = one(t, 3);
      await until(() => b.over && c.over, 'the others');
      expect([b.state, c.state], everyElement(TorrentState.done));
      expect(asked, hasLength(1));
      expect(from, everyElement('1'));
      expect(b.callOf.values, ['X3SEEDB']);
      await t.stop();
    });

    test('it has gone: the archives are asked at once', () async {
      known = ['X3SEEDB'];
      TorrentDownloads.gaveWithin = const Duration(minutes: 1);
      addTearDown(() => TorrentDownloads.gaveWithin = const Duration(seconds: 2));
      final t = await shop();
      final a = one(t, 1);
      await until(() => a.over, 'the first');
      known = ['X3SEEDA', 'X3SEEDB'];
      gives = (s) async => s == 0;
      final b = one(t, 2);
      await until(() => b.over, 'the second');
      expect(asked, hasLength(2));
      from.clear();
      final c = one(t, 3);
      await until(() => c.over, 'the third');
      expect(from, ['0'], reason: 'the one that gave last, and not the one that has gone');
      await t.stop();
    });

    test('it says nothing: the archives are asked soon', () async {
      known = ['X3SEEDB'];
      TorrentDownloads.gaveWithin = const Duration(milliseconds: 150);
      addTearDown(() => TorrentDownloads.gaveWithin = const Duration(seconds: 2));
      final t = await shop();
      final a = one(t, 1);
      await until(() => a.over, 'the first');
      known = ['X3SEEDA', 'X3SEEDB'];
      gives = (s) => s == 0 ? Future.value(true) : Completer<bool>().future;
      final b = one(t, 2);
      await until(() => b.over, 'the second');
      expect(b.state, TorrentState.done);
      expect(asked, hasLength(2));
      await t.stop();
    });
  });

  test('of a private torrent: through one door, in order, and given to nobody', () async {
    var t = await open();
    final from = <int>[];
    var up = true, letIn = true;
    Future<({int status, Uint8List? bytes})?> door(TorrentDownload d, int off, int n) async {
      from.add(off);
      if (!letIn) return (status: 404, bytes: null);
      if (!up || off >= 2 << 20 && from.length < 12) return null;
      return (status: 206, bytes: Uint8List.fromList(bytes.sublist(off, off + n)));
    }

    var held = 0;
    t
      ..onHolding = ((_) => held++)
      ..atDoor = door;
    TorrentDownload ask() => t.add(
        x6: 'X6DEAR', name: 'Diary', path: 'Old/A trip.mp4', shaHex: sha, size: bytes.length,
        ext: 'mp4', door: true);
    var d = ask();
    await until(() => d.have == 2 << 20 && d.state == TorrentState.finding, 'the door is silent');
    expect(d.door, isTrue);
    final h = Uint8List.fromList(crypto.sha256.convert(bytes).bytes);
    expect(await t.pieceMaskAsync(h, pieceSizeForFile(bytes.length)), isNull);

    // Begun again: it goes on where it was, and is still a private one.
    await t.stop();
    up = false;
    t = await open();
    t
      ..onHolding = ((_) => held++)
      ..atDoor = door;
    d = t.byHash(sha)!;
    expect(d.door, isTrue);
    up = true;
    from.clear();
    from.addAll(List.filled(12, -1));
    await until(() => d.state == TorrentState.done, 'done');
    expect(from[12], 2 << 20, reason: 'nothing is read twice');
    expect(File(d.file).readAsBytesSync(), bytes);
    expect(asked, isEmpty, reason: 'no archive hears of it');
    expect(held, 0, reason: 'nor that it is here');
    expect(await t.pieceMaskAsync(h, pieceSizeForFile(bytes.length)), isNull);
    expect(await t.readRangeAsync(h, 0, 10), isNull);

    // The same file in an open torrent too: given as every other.
    t.add(x6: 'X6FILM', name: 'Films', path: 'A trip.mp4', shaHex: sha, size: bytes.length, ext: 'mp4');
    expect(await t.readRangeAsync(h, 0, 10), bytes.sublist(0, 10));

    // Taken off its list by the owner: said, and not asked for ever.
    await t.remove(sha, deleteFile: true);
    letIn = false;
    d = ask();
    await until(() => d.state == TorrentState.failed, 'told no');
    expect(d.error, contains('not shared with you'));
    await t.stop();
  });

  test('nothing is asked before a question can leave', () async {
    final up = Completer<void>();
    tracker.whenUp = () => up.future;
    final t = await open();
    final d = film(t);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(asked, isEmpty);
    up.complete();
    await until(() => d.state == TorrentState.done, 'done');
    expect(asked, hasLength(1));
    await t.stop();
  });

  test('what a list says of a torrent: checking once all of it came', () {
    TorrentDownload file(TorrentState s, int have) => TorrentDownload(
        x6: 'X6FILM', name: 'Films', path: '$s', shaHex: 'ab' * 32, size: 100,
        ext: 'mp4', file: '/x/Films/$s', state: s, have: have);
    String of(List<TorrentDownload> all) {
      final sum = TorrentSum();
      all.forEach(sum.add);
      return '${sum.view(2)['state']}';
    }

    final done = file(TorrentState.done, 100);
    expect(of([done, file(TorrentState.checking, 100)]), 'checking');
    expect(of([done, file(TorrentState.loading, 40)]), 'loading');
    // One is checked while another one is still coming, or waits.
    expect(of([file(TorrentState.checking, 100), file(TorrentState.loading, 40)]), 'loading');
    expect(of([file(TorrentState.checking, 100), file(TorrentState.waiting, 0)]), 'loading');
    expect(of([done, done]), 'whole');
  });

  test('a torrent with a place of its own', () async {
    var t = await open();
    final there = Directory('${dir.path}/usb')..createSync();
    t.place('X6FILM', there.path);
    final d = film(t);
    await until(() => d.state == TorrentState.done, 'done');
    expect(d.file, '${there.path}/Films/Old/A trip.mp4');
    expect(d.under, there.path);
    await t.stop();
    t = await open();
    expect(t.rootOf('X6FILM'), there.path);
    expect(t.rootOf('X6OTHR'), endsWith('/files'));
    await t.stop();
  });

  test('taken for others, then asked for: it stays when the follow goes', () async {
    final t = await open();
    final d = t.add(x6: 'X6FILM', name: 'Films', path: 'Old/A trip.mp4', shaHex: sha,
        size: bytes.length, ext: 'mp4', pieceList: ph, hosted: true);
    await until(() => d.state == TorrentState.done, 'done');
    expect(d.hosted, isTrue);
    t.askedFor(d);
    await t.stop();
    final u = await open();
    expect(u.byHash(sha)!.hosted, isFalse);
    // Removed with its file: no empty folder is left behind.
    await u.removeFrom('X6FILM', deleteFile: true);
    expect(Directory('${dir.path}/collections/files/Films').existsSync(), isFalse);
    expect(Directory('${dir.path}/collections/files').existsSync(), isTrue);
    await u.stop();
  });

  group('two programs of one person:', () {
    late TorrentTwin window, keeper;
    late TorrentDownloads w, k;
    final said = <String>[];

    /// Joined as over a socket: text, and later.
    void join() {
      said.clear();
      void Function(Map<String, Object?>) to(TorrentTwin Function() t) => (m) {
            final line = jsonEncode(m);
            said.add(line);
            scheduleMicrotask(() => t().said(jsonDecode(line) as Map<String, dynamic>));
          };
      window.link(to(() => keeper));
      keeper.link(to(() => window));
    }

    void part() {
      window.gone();
      keeper.gone();
    }

    /// [apart]: each has a folder of its own.
    Future<void> both({bool apart = false}) async {
      k = await open(at: 'command', to: '${dir.path}/${apart ? 'K' : 'T'}', twin: (t) {
        return keeper = TorrentTwin(shelf: XprsCollectionShelf.debugFresh()..downloads = t, downloads: t)
          ..attach();
      });
      keeper.opened();
      w = await open(at: 'window', to: '${dir.path}/${apart ? 'W' : 'T'}', twin: (t) {
        return window = TorrentTwin(shelf: XprsCollectionShelf.debugFresh()..downloads = t, downloads: t)
          ..window = true
          ..attach();
      });
      window.opened();
      addTearDown(() async {
        part();
        await w.stop();
        await k.stop();
      });
    }

    int given() => seeds.fold(0, (n, s) => n + s.given);

    test('a file both want is loaded once, by the window, from where it was', () async {
      await both();
      seeds[0].msEach = seeds[1].msEach = 25;
      final d = film(k);
      await until(() => d.have > (1 << 20), 'the command has begun');
      join();
      final e = film(w);
      await until(() => e.state == TorrentState.done, 'the window has it');
      expect(File(e.file).readAsBytesSync(), bytes);
      await until(() => d.state == TorrentState.done, 'and so has the command');
      expect(d.file, e.file);
      // What was on its way when it changed hands may come twice, no more.
      expect(given(), lessThan(bytes.length + (3 << 20)));
      expect(Directory('${dir.path}/T').listSync(recursive: true).whereType<File>(), hasLength(1));
    });

    test('the window is killed half way: the command goes on from there', () async {
      await both();
      seeds[0].msEach = seeds[1].msEach = 25;
      join();
      final e = film(w);
      final d = film(k);
      await until(() => e.have > (1 << 20), 'the window has begun');
      expect(d.have, 0);
      expect(d.state, TorrentState.waiting);
      w.pause(sha); // its process is gone: nothing is written any more
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(d.state, TorrentState.waiting, reason: 'paused there is paused');
      part();
      await until(() => d.state == TorrentState.done, 'whole');
      expect(File(d.file).readAsBytesSync(), bytes);
      expect(given(), lessThan(bytes.length + (3 << 20)));
    });

    test('whole in one folder, wanted in another: taken from the disk', () async {
      await both(apart: true);
      final d = film(k);
      await until(() => d.state == TorrentState.done, 'the command has it');
      final had = given();
      join();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final e = film(w);
      await until(() => e.state == TorrentState.done, 'the window too');
      expect(e.file, startsWith('${dir.path}/W/'));
      expect(File(e.file).readAsBytesSync(), bytes);
      expect(given(), had);
    });

    test('one list; what is asked reaches the one that has it', () async {
      await both();
      seeds[0].msEach = seeds[1].msEach = 40;
      film(k);
      join();
      await until(() => window.load(sha)?.state == TorrentState.loading, 'seen in the window');
      final all = window.route({'op': 'downloads'}, null)!.value as List;
      expect((all.single as Map)['sha'], sha);
      expect(window.load(sha)!.givers.keys, isNotEmpty);
      expect(window.route({'op': 'download_pause', 'sha': sha}, null), isNotNull);
      // It is asked of the shelf that every program has one of.
      expect(said.last, contains('download_pause'));
      expect(window.route({'op': 'download_pause', 'sha': 'ab' * 32}, null), isNull,
          reason: 'nobody else has it: asked here');
      final n = await k.removeFrom('X6FILM');
      expect(n, 1);
      await until(() => window.loads.isEmpty, 'gone there too');
      final ask = window.ask({'op': 'level', 'id': 'X6FILM'});
      part();
      await expectLater(ask, throwsStateError);
      expect(window.rows, isEmpty);
      expect(window.route({'op': 'downloads'}, null), isNull);
    });
  });

  group('the holder is a phone asleep', () {
    late List<String> knocks;
    late KnockAnswer says;
    void Function(KnockAnswer)? heard;
    setUp(() {
      known = ['X3SEEDA'];
      seeds[0].up = false;
      knocks = [];
      says = KnockAnswer.gives;
      TorrentDownloads.knockAfter = const Duration(milliseconds: 30);
    });
    Future<TorrentDownloads> asleep() async => (await open())
      ..whenThere = ((_, _) async => seeds[0].up)
      ..knock = (holder, {required self, required ref, namedBy = '', void Function(KnockAnswer)? later}) async {
        knocks.add('$holder $namedBy');
        heard = later;
        if (says == KnockAnswer.gives) seeds[0].up = true;
        return says;
      };

    for (final small in [false, true]) {
      test('it is asked, comes up, and gives (${small ? 'a small file' : 'in pieces'})', () async {
        TorrentDownloads.lookAgain = const [Duration(seconds: 30)];
        final t = await asleep();
        final d = small
            ? t.add(x6: 'X6FILM', name: 'Films', path: 'a.bin', shaHex: sha, size: bytes.length)
            : film(t);
        await until(() => d.state == TorrentState.done, 'whole');
        expect(knocks, ['X3SEEDA X3ARCH']);
        await t.stop();
      });
    }

    test('its owner is asked: said so, once for the torrent, and a late yes is enough', () async {
      TorrentDownloads.lookAgain = const [Duration(seconds: 30)];
      says = KnockAnswer.asking;
      final t = await asleep();
      final d = film(t);
      final e = t.add(x6: 'X6FILM', name: 'Films', path: 'list.bin', shaHex: ph, size: list.length);
      await until(() => d.waits?.why == TorrentWait.asking && e.waits?.why == TorrentWait.asking, 'both wait');
      expect(knocks, hasLength(1));
      expect(torrentWaitWords(d.waits!.why, d.waits!.who), 'waiting for the owner to allow it');
      expect(d.view()['wait'], 'asking');
      seeds[0].up = true;
      heard!(KnockAnswer.gives);
      await until(() => d.state == TorrentState.done && e.state == TorrentState.done, 'both whole');
      expect(d.view()['wait'], isNull);
      await t.stop();
    });

    test('a yes that comes while others are still tried is acted on at once', () async {
      TorrentDownloads.lookAgain = const [Duration(seconds: 60)];
      TorrentDownloads.lookWhileLoading = const Duration(minutes: 5);
      says = KnockAnswer.asking;
      // It says what it has and gives nothing before its owner said yes; the
      // other one named does not answer for a long time.
      seeds[0].up = true;
      seeds[0].gives = false;
      known = ['X3SEEDA', 'X3GONE'];
      final gone = Completer<KnockAnswer>();
      final t = (await open())
        ..whenThere = ((_, _) async => true)
        ..knock = (holder, {required self, required ref, namedBy = '', later}) {
          if (holder == 'X3GONE') return gone.future;
          knocks.add(holder);
          heard = later;
          return Future.value(says);
        };
      final d = film(t);
      await until(() => d.waits?.why == TorrentWait.asking || knocks.isNotEmpty, 'asked');
      await Future<void>.delayed(const Duration(milliseconds: 300)); // given up by now
      seeds[0].gives = true;
      heard!(KnockAnswer.gives);
      await until(() => d.state == TorrentState.done, 'whole, with the other one still silent');
      gone.complete(KnockAnswer.silent);
      await t.stop();
    });

    test('refused: said so', () async {
      says = KnockAnswer.refuses;
      final t = await asleep();
      final d = film(t);
      await until(() => d.waits?.why == TorrentWait.refused, 'refused');
      expect(knocks, hasLength(1), reason: 'looked for again and again, asked once');
      await t.stop();
    });

    test('one that gives by itself is not asked, nor for others who follow', () async {
      seeds[0].up = true;
      final t = await asleep();
      final d = film(t);
      await until(() => d.state == TorrentState.done, 'whole');
      expect(knocks, isEmpty);
      await t.stop();
    });
  });
}
