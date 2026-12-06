import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xprs_core/src/platform/key_value_store.dart';
import 'package:xprs_core/src/services/web_chat_api.dart';
import 'package:xprs_core/src/services/xprs/xprs_archivers_known.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

/// A station that shares no world map lists, and reads through a visit, the
/// one an archiver it hears shares: its page draws the same base map.
void main() {
  const ref = 'p9wfbOzgDdgy8nSqg_5eKq5USEZmd8LV-yuDAsNjAJ8.pmtiles';
  late List<String> asked;
  late List<String> sources;
  late bool reachable;
  late Future<void> Function(String station) delay;

  WebChatApi make({KeyValueStore? store}) => WebChatApi(
        publicRows: ({sinceMs, untilMs, required types, from, visitor, room, required limit}) => [],
        held: (t) => 0,
        receive: (_) {},
        mayAir: (_) => true,
        selfCallsign: () => 'X3QKHH',
        keyOf: (_) => null,
        appPath: () => null,
        store: store,
      )
        ..mapSources = (() => sources)
        ..visitGet = (station, path, headers) async {
          asked.add('$station $path ${headers['Range'] ?? ''}');
          if (!reachable || station != 'X3PTZM') return null;
          if (path == '/api/services') {
            await delay(station);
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
    delay = (_) async {};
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

  // The user's phone on LAN (2026-12-06): twenty stations heard, its chosen
  // archiver the only one holding a map, in slot 8 of 8 by recency or not
  // there at all. Candidates come from the archivers (archiver.md), never
  // from the heard table.
  test('map sources: chosen archivers first, then known ones; stations only', () {
    expect(
      xprsMapSources(
        chosen: ['X3N5K5', 'X1WATT', 'x3ptzm-2'],
        known: ['X3PTZM', 'X3AAAA', 'X1BOB1', 'X5GRP1', 'X3N5K5', 'CT1ABC'],
      ),
      ['X3N5K5', 'X3PTZM', 'X3AAAA', 'CT1ABC'],
      reason: 'a person (X1) or a group (X5) is never asked as an archiver',
    );
  });

  test('the chosen archiver is asked even when twenty others are about', () async {
    final heard = [for (var i = 0; i < 20; i++) 'X3H${i.toString().padLeft(3, '0')}'];
    sources = xprsMapSources(chosen: ['X3PTZM'], known: heard);
    final a = make();
    final maps = (await a.handle('GET', '/api/services', {}, '')).json['maps'] as List;
    expect(maps.single['from'], 'X3PTZM');
    expect(asked.first, 'X3PTZM /api/services ', reason: 'asked first, not crowded out');
    expect(asked, hasLength(WebChatApi.borrowAsks));
  });

  test('a slow holder is told when it lands, and the search is seen running', () async {
    final slow = Completer<void>();
    delay = (_) => slow.future;
    final a = make();
    var rises = 0;
    a.borrowedRevision.addListener(() => rises++);
    final first = await a.handle('GET', '/api/services', {}, '');
    expect(first.json['maps'], isEmpty, reason: 'not found within the wait');
    expect(a.borrowing, isTrue, reason: 'still asking: no "no map in reach" yet');
    slow.complete();
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(rises, greaterThan(0), reason: 'the map is told, not left to a clock');
    expect(a.borrowing, isFalse);
    final again = await a.handle('GET', '/api/services', {}, '');
    expect((again.json['maps'] as List).single['from'], 'X3PTZM');
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('a borrowed map is kept across a restart, its holder asked first', () async {
    final store = MemoryKeyValueStore();
    await make(store: store).handle('GET', '/api/services', {}, '');
    asked.clear();
    reachable = false; // nobody answers after the restart
    sources = ['X3NONE'];
    final b = make(store: store);
    final maps = (await b.handle('GET', '/api/services', {}, '')).json['maps'] as List;
    expect(maps.single['from'], 'X3PTZM', reason: 'drawn at once from what was kept');
    expect(b.borrowedFromLast, 'X3PTZM');
  });

  // A new phone (C61, 2026-12-06): nobody to ask when the map opened, and a
  // minute and a half of "No map in reach yet" after its first archiver was
  // known. Knowing one is the news; the search does not wait for a clock.
  test('an archiver becoming known starts a search at once', () async {
    sources = [];
    final a = make();
    expect((await a.handle('GET', '/api/services', {}, '')).json['maps'], isEmpty);
    var rises = 0;
    a.borrowedRevision.addListener(() => rises++);
    sources = ['X3PTZM'];
    a.archiversChanged();
    for (var i = 0; i < 50 && a.borrowedFromLast == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(a.borrowedFromLast, 'X3PTZM');
    expect(rises, greaterThan(0), reason: 'the map is told');
    asked.clear();
    a.archiversChanged();
    expect(asked, isEmpty, reason: 'one map is enough: no new search');
  });

  test('a filed archive service is news; other services are not', () {
    final before = xprsArchiverNews.value;
    xprsNoteFiledService(XprsPacket.parse('t:service f:X3AAAA serve:relay ts:2026-12-06_12:00:00')!);
    expect(xprsArchiverNews.value, before);
    xprsNoteFiledService(XprsPacket.parse('t:service f:X3AAAA serve:relay,archive ts:2026-12-06_12:00:00')!);
    expect(xprsArchiverNews.value, before + 1);
  });
}
