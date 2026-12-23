// Making a link card (xprs_link_cards_io.dart) against a local server that
// plays the web: the page is read, a redirect is followed, and nothing on a
// private address is ever fetched, as written or after a redirect.
import 'package:xprs_core/src/services/linkcards/xprs_page_meta.dart';
import 'dart:typed_data';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/linkcards/xprs_link_cards_io.dart';

void main() {
  late HttpServer server;
  late String base;
  setUpAll(() async {
    XprsLinkCards.allowLoopbackForTests = true;
    server = await HttpServer.bind('127.0.0.1', 0);
    base = 'http://127.0.0.1:${server.port}';
    final og = File('test/fixtures/linkcard/og.html').readAsBytesSync();
    server.listen((req) async {
      final res = req.response;
      switch (req.uri.path) {
        case '/page':
          res.headers.contentType = ContentType.html;
          res.add(og);
        case '/moved':
          res.statusCode = HttpStatus.found;
          res.headers.set(HttpHeaders.locationHeader, '/page');
        case '/inside':
          res.statusCode = HttpStatus.found;
          res.headers.set(HttpHeaders.locationHeader, 'http://10.0.0.1/secret');
        case '/empty':
          res.headers.contentType = ContentType.html;
          res.write('<html><head></head><body>nothing</body></html>');
        default:
          res.statusCode = HttpStatus.notFound;
      }
      await res.close();
    });
  });
  tearDownAll(() async {
    XprsLinkCards.allowLoopbackForTests = false;
    await server.close(force: true);
  });

  Future<String> why(String url) async {
    try {
      await XprsLinkCards.instance.make(url);
      return 'made';
    } on XprsLinkCardRefusal catch (r) {
      return r.why.split(':').first;
    }
  }

  test('a page gives its card', () async {
    final c = await XprsLinkCards.instance.make('$base/page');
    expect(c.title, 'Antenna survives the storm');
    expect(c.summary, startsWith('A dipole on the ridge'));
    expect(c.site, 'Example News');
    expect(c.toJson()['url'], '$base/page');
  });

  test('a redirect is followed', () async {
    final c = await XprsLinkCards.instance.make('$base/moved');
    expect(c.title, 'Antenna survives the storm');
  });

  test('a redirect into the network is not', () async {
    expect(await why('$base/inside'), 'unreachable');
  });

  test('a page that says nothing, or is not there, gives no card', () async {
    expect(await why('$base/empty'), 'nothing');
    expect(await why('$base/gone'), 'unreachable');
  });

  test('private addresses are refused before anything is fetched', () async {
    for (final u in ['http://10.1.2.3/', 'http://192.168.1.1/', 'http://localhost/',
        'ftp://example.com/', 'https://bank.example.com@evil.example.net/']) {
      expect(await why(u), 'refused', reason: u);
    }
  });

  test('a post on X is told by its embed answer', () {
    expect(xprsEmbedAddress('https://x.com/ZachBitango/status/2135521268984336845?s=20'),
        'https://publish.x.com/oembed?omit_script=1&dnt=true&url=https%3A%2F%2Fx.com%2FZachBitango%2Fstatus%2F2135521268984336845');
    expect(xprsEmbedAddress('https://x.com/ZachBitango'), isNull);
    expect(xprsEmbedAddress('https://example.com/a/status/1'), isNull);
    final m = xprsEmbedRead(Uint8List.fromList(utf8.encode(jsonEncode({
      'author_name': 'zach bitango',
      'provider_name': 'X',
      'html': '<blockquote class="twitter-tweet"><p lang="en" dir="ltr">JUST-IN: 3.8 &amp; rising<br><br>'
          'Did you feel it? <a href="https://t.co/FjhYaKNRJ3">pic.twitter.com/FjhYaKNRJ3</a></p>'
          '&mdash; zach bitango (@ZachBitango)</blockquote>',
    }))))!;
    expect(m.title, 'zach bitango on X');
    expect(m.summary, 'JUST-IN: 3.8 & rising Did you feel it?');
    expect(xprsEmbedRead(Uint8List.fromList(utf8.encode('<html>'))), isNull);
  });
}
