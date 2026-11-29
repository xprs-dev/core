import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/web_chat_api.dart';

/// A station that shares no world map lists, and reads through a visit, the
/// one an archiver it hears shares: its page draws the same base map.
void main() {
  const ref = 'p9wfbOzgDdgy8nSqg_5eKq5USEZmd8LV-yuDAsNjAJ8.pmtiles';
  late List<String> asked;
  late List<String> sources;
  late bool reachable;

  WebChatApi make() => WebChatApi(
        publicRows: ({sinceMs, untilMs, required types, from, visitor, room, required limit}) => [],
        held: (t) => 0,
        receive: (_) {},
        mayAir: (_) => true,
        selfCallsign: () => 'X3QKHH',
        keyOf: (_) => null,
        appPath: () => null,
      )
        ..mapSources = (() => sources)
        ..visitGet = (station, path, headers) async {
          asked.add('$station $path ${headers['Range'] ?? ''}');
          if (!reachable || station != 'X3PTZM') return null;
          if (path == '/api/services') {
            return (
              status: 200,
              bytes: Uint8List.fromList(utf8.encode(jsonEncode({
                'maps': [
                  {'ref': ref, 'name': 'world-z10-20261125.pmtiles', 'size': 3818549299},
                  {'ref': 'sCJY0uTJ6Aa3DiOyxN1oaMaFg6Uqrt6O_4BVYP4FDp8.pmtiles',
                    'name': 'planet-20261125.pmtiles', 'size': 1},
                ]
              }))),
              headers: const <String, String>{},
            );
          }
          final m = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(headers['Range']!)!;
          final n = int.parse(m[2]!) - int.parse(m[1]!) + 1;
          return (
            status: 206,
            bytes: Uint8List(n),
            headers: {'Content-Range': 'bytes ${m[1]}-${m[2]}/3818549299'},
          );
        };

  setUp(() {
    asked = [];
    sources = ['X3QKHH', 'X3NONE', 'X3PTZM'];
    reachable = true;
  });

  test('services lists the world map an archiver shares, with who holds it', () async {
    final a = make();
    final maps = (await a.handle('GET', '/api/services', {}, '')).json['maps'] as List;
    expect(maps, [
      {'ref': ref, 'name': 'world-z10-20261125.pmtiles', 'size': 3818549299, 'from': 'X3PTZM'},
    ], reason: 'world maps only; never itself asked');
    expect(asked, ['X3NONE /api/services ', 'X3PTZM /api/services '],
        reason: 'all asked at once, never itself');
    await a.handle('GET', '/api/services', {}, '');
    expect(asked, hasLength(2), reason: 'kept, not asked on every visit');
  });

  test('a part of it is read from the holder, at most a link part at once', () async {
    final a = make();
    await a.handle('GET', '/api/services', {}, '');
    final r = await a.handle('GET', '/api/xprs/file/$ref', {}, '', range: 'bytes=100-199');
    expect(r.status, 206);
    expect(r.bytes, hasLength(100));
    expect(r.headers['Content-Range'], 'bytes 100-199/3818549299');
    final big = await a.handle('GET', '/api/xprs/file/$ref', {}, '', range: 'bytes=0-9999999');
    expect(big.bytes, hasLength(WebChatApi.borrowPart));
    expect(asked.last, 'X3PTZM /api/xprs/file/$ref bytes=0-${WebChatApi.borrowPart - 1}');
  });

  test('nothing else is passed through, and an unreachable holder is a 504', () async {
    final a = make();
    final other = await a.handle('GET', '/api/xprs/file/$ref', {}, '', range: 'bytes=0-9');
    expect(other.status, isNot(206), reason: 'not borrowed before services named it');
    await a.handle('GET', '/api/services', {}, '');
    expect(a.isBorrowed('sCJY0uTJ6Aa3DiOyxN1oaMaFg6Uqrt6O_4BVYP4FDp8.pmtiles'), isFalse);
    reachable = false;
    final r = await a.handle('GET', '/api/xprs/file/$ref', {}, '', range: 'bytes=0-9');
    expect(r.status, 504);
  });

  test('no archiver shares one: no map, asked again only after a while', () async {
    sources = ['X3NONE'];
    final a = make();
    expect((await a.handle('GET', '/api/services', {}, '')).json['maps'], isEmpty);
    await a.handle('GET', '/api/services', {}, '');
    expect(asked, ['X3NONE /api/services ']);
  });
}
