// Files by reference over HTTP (API-HTTP.md): an upload is streamed into the
// store and checked against its reference, a download answers Range:, and a
// stranger keeps the visitor's limit.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:reticulum/reticulum.dart' show MediaArchive;
import 'package:test/test.dart';
import 'package:xprs_core/src/services/web_chat_api.dart';
import 'package:xprs_core/src/services/station/station_web_server_io.dart';

String _ref(List<int> b, String ext) =>
    '${base64Url.encode(crypto.sha256.convert(b).bytes).replaceAll('=', '')}.$ext';

void main() {
  late Directory dir;
  late StationWebServer srv;
  late HttpClient http;

  Future<void> start(int fileMax) async {
    final store = MediaArchive.forDirectory(dir.path);
    final api = WebChatApi(
      publicRows: ({sinceMs, untilMs, required types, from, visitor, room, required limit}) => [],
      held: (t) => 0,
      receive: (_) {},
      mayAir: (_) => true,
      selfCallsign: () => 'X3TEST',
      keyOf: (_) => null,
      appPath: () => null,
      fileStore: () => store,
      fileMax: fileMax,
    );
    srv = StationWebServer(api: api, page: Uint8List.fromList(utf8.encode('<html></html>')));
    await srv.start(port: 0, address: '127.0.0.1');
  }

  Future<(int, List<int>, HttpHeaders)> req(String method, String path,
      {List<int>? body, String? range}) async {
    final r = await http.openUrl(method, Uri.parse('http://127.0.0.1:${srv.port}$path'));
    if (range != null) r.headers.set(HttpHeaders.rangeHeader, range);
    if (body != null) {
      r.contentLength = body.length;
      for (var at = 0; at < body.length; at += 100000) {
        r.add(body.sublist(at, (at + 100000).clamp(0, body.length)));
      }
    }
    final res = await r.close();
    final out = <int>[];
    await for (final c in res) {
      out.addAll(c);
    }
    return (res.statusCode, out, res.headers);
  }

  setUp(() {
    dir = Directory.systemTemp.createTempSync('file_stream_');
    http = HttpClient();
  });
  tearDown(() async {
    http.close(force: true);
    await srv.stop();
    dir.deleteSync(recursive: true);
  });

  test('a large file goes in streamed, comes back whole and by range', () async {
    await start(64 << 20);
    final data = List<int>.generate(9 << 20, (i) => i * 31 & 0xff);
    final ref = _ref(data, 'mp4');
    final (st, body, _) = await req('POST', '/api/xprs/file/$ref', body: data);
    expect(st, 200, reason: utf8.decode(body));
    final (st2, all, h2) = await req('GET', '/api/xprs/file/$ref');
    expect(st2, 200);
    expect(all.length, data.length);
    expect(all, data);
    expect(h2.value(HttpHeaders.acceptRangesHeader), 'bytes');
    expect(h2.contentType!.mimeType, 'video/mp4');
    final (st3, part, h3) = await req('GET', '/api/xprs/file/$ref', range: 'bytes=5000000-5000099');
    expect(st3, 206);
    expect(part, data.sublist(5000000, 5000100));
    expect(h3.value(HttpHeaders.contentRangeHeader), 'bytes 5000000-5000099/${data.length}');
    final (st4, tail, _) = await req('GET', '/api/xprs/file/$ref', range: 'bytes=-10');
    expect(st4, 206);
    expect(tail, data.sublist(data.length - 10));
  });

  test('bytes that are not the reference are refused; a stranger keeps the limit', () async {
    await start(1 << 20);
    final data = List<int>.filled(2 << 20, 7);
    final (st, _, _) = await req('POST', '/api/xprs/file/${_ref(data, 'jpg')}', body: data);
    expect(st, 413);
    final small = List<int>.filled(1000, 1);
    final (st2, _, _) = await req('POST', '/api/xprs/file/${_ref(List<int>.filled(1000, 2), 'jpg')}', body: small);
    expect(st2, 400);
    final (st3, _, _) = await req('GET', '/api/xprs/file/${_ref(small, 'jpg')}');
    expect(st3, 404);
  });

  test('a host adds what only it serves; the libraries come from its loader', () async {
    final api = WebChatApi(
      publicRows: ({sinceMs, untilMs, required types, from, visitor, room, required limit}) => [],
      held: (t) => 0,
      receive: (_) {},
      mayAir: (_) => true,
      selfCallsign: () => 'X3TEST',
      keyOf: (_) => null,
      appPath: () => null,
    );
    final js = gzip.encode(utf8.encode('var L=1;'));
    srv = StationWebServer(
      api: api,
      page: Uint8List.fromList(utf8.encode('<html></html>')),
      lib: (n) async => n == 'leaflet.min.js' ? Uint8List.fromList(js) : null,
      extra: (r) async {
        if (r.uri.path != '/app') return false;
        r.response.write('installers');
        await r.response.close();
        return true;
      },
    );
    final address = await srv.startAnywhere(port: 0);
    expect(['::', '0.0.0.0'], contains(address));
    expect(srv.address, address);
    final (a, body, _) = await req('GET', '/app');
    expect(a, 200);
    expect(utf8.decode(body), 'installers');
    final (b, lib, _) = await req('GET', '/lib/leaflet.min.js');
    expect(b, 200);
    expect(utf8.decode(lib), 'var L=1;');
    expect((await req('GET', '/lib/other.js')).$1, 404);
    expect((await req('GET', '/nothing')).$1, 404);
    expect((await req('GET', '/index.html')).$1, 200);
  });

  test('the page is framed only by itself and by Telegram web (a Mini App)', () async {
    await start(1024);
    final (code, _, h) = await req('GET', '/');
    expect(code, 200);
    expect(h.value('x-frame-options'), isNull);
    expect(h.value('content-security-policy'),
        "frame-ancestors 'self' https://web.telegram.org");
  });

  test('a Mini App path answers with the page; an unknown deeper path does not', () async {
    await start(1024);
    final (code, body, _) = await req('GET', '/map/');
    expect(code, 200);
    expect(utf8.decode(body), contains('<html>'));
    expect((await req('GET', '/map/x/')).$1, 404);
  });

  test('who states an identity: the signed statements claiming it, nobody else', () async {
    final rows = {
      'X1ANNA': 't:identity f:X1ANNA ts:2026-12-16_17:27:18 idtype:telegram data:TG42 sig:x',
      'X1BOBB': 't:identity f:X1BOBB ts:2026-12-16_17:27:18 idtype:email data:b@x.org sig:x',
    };
    final api = WebChatApi(
      publicRows: ({sinceMs, untilMs, required types, from, visitor, room, required limit}) => [
        if (types.contains('identity') && rows[from] != null) {'wire': rows[from]},
      ],
      held: (t) => 0,
      receive: (_) {},
      mayAir: (_) => true,
      selfCallsign: () => 'X3TEST',
      keyOf: (_) => null,
      appPath: () => null,
    )..statedBy = (t, d) => t == 'telegram' && d == 'TG42' ? ['X1ANNA'] : const [];
    Future<List<Object?>> ask(Map<String, String> q) async =>
        (await api.handle('GET', '/api/xprs/history', q, '')).json['rows'] as List<Object?>;
    final found = await ask({'kind': 'identity', 'idtype': 'telegram', 'data': 'TG42'});
    expect(found, hasLength(1));
    expect((found.single as Map)['wire'], contains('f:X1ANNA'));
    expect(await ask({'kind': 'identity', 'idtype': 'telegram', 'data': 'TG43'}), isEmpty);
  });
}
