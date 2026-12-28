// A file played while it is still coming (torrent_play_io.dart).
import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/collections/torrent_play_io.dart';

void main() {
  test('what a player asks for', () {
    expect(playRange('bytes=0-', 10), (from: 0, to: 10));
    expect(playRange('bytes=3-5', 10), (from: 3, to: 6));
    expect(playRange('bytes=8-99', 10), (from: 8, to: 10));
    expect(playRange('bytes=-4', 10), (from: 6, to: 10));
    expect(playRange('bytes=-40', 10), (from: 0, to: 10));
    for (final no in ['bytes=10-', 'bytes=5-3', 'bytes=-', 'bytes=-0', 'x', 'bytes=1-2,4-5']) {
      expect(playRange(no, 10), isNull, reason: no);
    }
    expect(playTypeOf('A trip.MP4'), 'video/mp4');
    expect(playTypeOf('song.flac'), 'audio/flac');
    expect(playTypeOf('notes.pdf'), '');
  });

  group('the door', () {
    late Directory dir;
    late TorrentPlay p;
    late Uint8List bytes;
    late File part;
    const ps = 64 << 10, count = 40;
    final wanted = <int>[];
    final http = HttpClient();

    setUp(() async {
      dir = Directory.systemTemp.createTempSync('torrent-play');
      final r = Random(2);
      bytes = Uint8List(count * ps - 777);
      for (var i = 0; i < bytes.length; i++) {
        bytes[i] = r.nextInt(256);
      }
      part = File('${dir.path}/film.mp4.part')
        ..writeAsBytesSync(Uint8List(bytes.length));
      wanted.clear();
      p = TorrentPlay.debugFresh()..wanted = (sha, at) => wanted.add(at);
    });
    tearDown(() {
      p.stop();
      dir.deleteSync(recursive: true);
    });
    tearDownAll(http.close);

    void put(int i) {
      final f = part.openSync(mode: FileMode.append);
      final o = i * ps;
      f
        ..setPositionSync(o)
        ..writeFromSync(bytes, o, min(o + ps, bytes.length))
        ..closeSync();
      p.piece('abc', i);
    }

    Future<Uri> open({Set<int>? pieces}) async {
      expect(await p.open('abc'), isTrue);
      return p.urlOf(PlayFile(
          sha: 'abc',
          name: 'My film.mp4',
          file: '${dir.path}/film.mp4',
          size: bytes.length,
          pieceSize: ps,
          pieces: pieces))!;
    }

    Future<(int, Uint8List, HttpHeaders)> get(Uri u, {String? range}) async {
      final q = await http.getUrl(u);
      if (range != null) q.headers.set('range', range);
      final a = await q.close();
      final b = BytesBuilder();
      await a.forEach(b.add);
      return (a.statusCode, b.takeBytes(), a.headers);
    }

    test('gives what is here, waits for what is not, and says from where',
        () async {
      final u = await open(pieces: {});
      expect(u.host, '127.0.0.1');
      put(0);
      // The player looks at the end first, as for an mp4 with its index there.
      final end = get(u, range: 'bytes=${bytes.length - 100}-');
      final all = get(u);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(wanted.toSet(), {bytes.length - 100, ps});
      put(count - 1);
      final (code, tail, h) = await end;
      expect(code, 206);
      expect(tail, bytes.sublist(bytes.length - 100));
      expect(h.value('content-range'),
          'bytes ${bytes.length - 100}-${bytes.length - 1}/${bytes.length}');
      expect(h.contentType.toString(), 'video/mp4');
      for (var i = 1; i < count - 1; i++) {
        put(i);
      }
      final (ok, whole, _) = await all.timeout(const Duration(seconds: 10));
      expect(ok, 200);
      expect(whole, bytes);
    });

    test('goes on when the file takes its name, and nobody else gets in',
        () async {
      final u = await open(pieces: {for (var i = 0; i < 5; i++) i});
      for (var i = 0; i < 5; i++) {
        put(i);
      }
      final rest = get(u, range: 'bytes=${3 * ps}-');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      File('${dir.path}/film.mp4').writeAsBytesSync(bytes);
      part.deleteSync();
      p.whole('abc');
      expect((await rest.timeout(const Duration(seconds: 10))).$2,
          bytes.sublist(3 * ps));
      expect((await get(u.replace(pathSegments: ['guess', ...u.pathSegments.skip(1)]))).$1, 404);
      expect((await get(u.replace(pathSegments: [u.pathSegments[0], 'other', 'x.mp4']))).$1, 404);
      expect((await get(u, range: 'bytes=${bytes.length}-')).$1, 416);
    });

    test('one that is not coming lets go, and the door closes when unused',
        () async {
      final u = await open(pieces: {});
      final stuck = expectLater(
          get(u).timeout(const Duration(seconds: 10)),
          throwsA(isNot(isA<TimeoutException>())));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      p.gone('abc');
      await stuck;
      expect(p.plays('abc'), isFalse);
      p.stop();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await expectLater(get(u), throwsA(isA<SocketException>()));
      expect((await open(pieces: {})).port, isNot(u.port));
    });
  });
}
