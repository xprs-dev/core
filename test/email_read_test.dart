import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/station/email/email_read.dart';

Uint8List _b(String s) => Uint8List.fromList(utf8.encode(s.replaceAll('\n', '\r\n')));

void main() {
  test('headers, the plain text, and the attachments the gateway named', () {
    final m = emailRead(_b('''From: Alice <Alice@Example.org>
To: x1abcd@xprs.chat, Bob <bob@example.net>
Subject: =?UTF-8?B?T2zDoSBtdW5kbw==?=
Date: Sun, 21 Dec 2026 16:04:00 +0000
Message-ID: <m1@example.org>
MIME-Version: 1.0
Content-Type: multipart/mixed; boundary="b1"

--b1
Content-Type: multipart/alternative; boundary="b2"

--b2
Content-Type: text/plain; charset=utf-8
Content-Transfer-Encoding: quoted-printable

Hello,
line two =C3=A9
--b2
Content-Type: text/html; charset=utf-8

<p>Hello</p>
--b2--
--b1
Content-Type: message/external-body; access-type=x-xprs-file;
 file="file:abc.pdf"; sha256=ABCDEF; size=1234; name="report.pdf"

Content-Type: application/pdf

--b1--
'''));
    expect(m.from, 'alice@example.org');
    expect(m.to, ['x1abcd@xprs.chat', 'bob@example.net']);
    expect(m.subject, 'Olá mundo');
    expect(m.dateMs, DateTime.utc(2026, 12, 21, 16, 4).millisecondsSinceEpoch);
    expect(m.text, 'Hello,\nline two é');
    expect(m.html, contains('<p>Hello</p>'));
    expect(m.attachments.single.toJson(), {
      'name': 'report.pdf',
      'size': 1234,
      'file': 'file:abc.pdf',
      'sha256': 'abcdef',
      'type': 'application/pdf',
    });
  });

  test('a mail with HTML only still reads as text', () {
    final m = emailRead(_b('''From: news@example.org
Subject: News
Content-Type: text/html; charset=utf-8

<html><head><style>p{color:red}</style></head><body>
<h1>Title</h1><p>One &amp; two</p><ul><li>a</li><li>b</li></ul>
</body></html>
'''));
    expect(m.text, contains('Title'));
    expect(m.text, contains('One & two'));
    expect(m.text, contains('- a'));
    expect(m.text, isNot(contains('<')));
    expect(m.text, isNot(contains('color')));
  });

  test('garbage does not throw', () {
    expect(emailRead(Uint8List.fromList([0xff, 0x00, 0x41])).subject, '');
  });
}
