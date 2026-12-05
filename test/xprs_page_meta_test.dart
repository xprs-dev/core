// The link-card reader (xprs_page_meta.dart): every page in
// fixtures/linkcard read as index.txt says gives its .expect, the answers
// the C reader it replaced gave (apps/sdk/wapp_page_meta.h), and the address
// rules hold.
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/linkcards/xprs_page_meta.dart';

void main() {
  const dir = 'test/fixtures/linkcard';

  group('the fixture pages', () {
    for (final line in File('$dir/index.txt').readAsLinesSync()) {
      if (line.isEmpty || line.startsWith('#')) continue;
      final parts = line.split(RegExp(r'\s+'));
      final name = parts[0], base = parts[1];
      test(name, () {
        final html = Uint8List.fromList(File('$dir/$name.html').readAsBytesSync());
        final m = xprsPageMetaRead(html, base);
        final got = 'ok=${m.usable ? 1 : 0}\n'
            'title=${m.title}\n'
            'summary=${m.summary}\n'
            'site=${m.site}\n'
            'image=${m.image}\n';
        expect(got, File('$dir/$name.expect').readAsStringSync());
      });
    }
  });

  test('only public http(s) addresses are fetched', () {
    const cases = {
      'https://example.com/a': true,
      'http://news.example.co.uk/x?y=1': true,
      'https://8.8.8.8/': true,
      'ftp://example.com/': false,
      'javascript:alert(1)': false,
      'https://localhost/': false,
      'http://printer.local/': false,
      'http://router.lan/': false,
      'http://intranet/': false,
      'http://127.0.0.1:8080/': false,
      'http://10.1.2.3/': false,
      'http://172.20.0.1/': false,
      'http://172.32.0.1/': true,
      'http://192.168.1.1/': false,
      'http://169.254.169.254/latest/': false,
      'http://100.100.1.1/': false,
      'http://0.0.0.0/': false,
      'http://[::1]/': false,
      'https://bank.example.com@evil.example.net/': false,
      'https://exa mple.com/': false,
    };
    cases.forEach((url, ok) => expect(xprsUrlIsPublicHttp(url), ok, reason: url));
  });

  test('a page\'s references are made absolute', () {
    const cases = [
      ('https://a.example/x/y.html?q=1', 'img.png', 'https://a.example/x/img.png'),
      ('https://a.example/x/y.html', '/img.png', 'https://a.example/img.png'),
      ('https://a.example', 'img.png', 'https://a.example/img.png'),
      ('https://a.example/x/', '//cdn.example/i.jpg', 'https://cdn.example/i.jpg'),
      ('http://a.example/', 'HTTPS://b.example/i.jpg', 'HTTPS://b.example/i.jpg'),
      ('https://a.example/', 'data:image/png;base64,AAAA', ''),
      ('https://a.example/', '  ', ''),
    ];
    for (final (base, ref, want) in cases) {
      expect(xprsUrlResolve(base, ref), want, reason: '$base + $ref');
    }
  });

  test('a picture is told by its first bytes', () {
    expect(xprsImageExt(const [0xFF, 0xD8, 0xFF, 0xE0]), 'jpg');
    expect(xprsImageExt('<html>'.codeUnits), isNull);
  });
}
