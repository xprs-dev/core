import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/station/email/email_writer.dart';
import 'package:xprs_core/src/services/station/email/email_outmail.dart';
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

  test('HTML as text: paragraphs, columns, links and source line breaks', () {
    expect(
        emailTextOfHtml('<h2>Order</h2>\n<p>Dear Max,<br>it left\n   today.</p>'
            '<table><tr><td>Antenna</td><td>24.90 EUR</td></tr>'
            '<tr><td>Shipping</td><td>4.50 EUR</td></tr></table>'
            '<p>Track it at <a class="x" href="https://e.org/t?a=1&amp;b=2">our page</a>, '
            'or <a href="https://e.org">https://e.org</a>.'
            '<a href="https://t.org/x"><img src="p.png"></a></p>'),
        'Order\n\nDear Max,\nit left today.\n\nAntenna  24.90 EUR\n'
        'Shipping  4.50 EUR\n\nTrack it at our page (https://e.org/t?a=1&b=2), '
        'or https://e.org.');
    // Where a link really leads is said beside what it claims.
    expect(emailTextOfHtml('<a href="https://evil.org">https://bank.org</a>'),
        'https://bank.org (https://evil.org)');
    final sw = Stopwatch()..start();
    emailTextOfHtml('<a href="https://e.org/x">word</a> ' * 25000);
    expect(sw.elapsedMilliseconds, lessThan(3000));
  });

  test('garbage does not throw', () {
    expect(emailRead(Uint8List.fromList([0xff, 0x00, 0x41])).subject, '');
  });

  test('the name a writer goes by, and where answers are wanted', () {
    expect(emailNameFromHeader('Maria Lopes <maria@example.org>'), 'Maria Lopes');
    expect(emailNameFromHeader('"Lopes, \\"M\\" Maria" <m@example.org>'),
        'Lopes, "M" Maria');
    expect(emailNameFromHeader('=?utf-8?B?Sm/Do28=?= <j@example.org>'), 'João');
    expect(emailNameFromHeader('j@example.org (Joe)'), 'Joe');
    expect(emailNameFromHeader('j@example.org'), '');
    // A name that reads as an address, or turns the text around, is no name.
    expect(emailNameFromHeader('"boss@bank.org" <x@evil.org>'), '');
    expect(emailNameFromHeader('Ann\u202egnp <x@example.org>'), 'Ann gnp');

    EmailRead read(String head) => emailRead(Uint8List.fromList(
        latin1.encode('$head\r\nSubject: Hi\r\n\r\nHello\r\n')));
    final m = read('From: Ann <a@example.org>\r\nReply-To: list@example.org');
    expect((m.from, m.fromName, m.replyTo),
        ('a@example.org', 'Ann', 'list@example.org'));
    expect(read('From: a@example.org\r\nReply-To: Ann <a@example.org>').replyTo,
        isEmpty);
  });

  test('an answer names the mail it answers, and nothing else gets in', () {
    String mail(String re) => emailComposeFrames(
        from: 'x1me@xprs.chat',
        to: 'a@example.org',
        subject: 'Re: Hi',
        text: 'Yes',
        inReplyTo: re).join();
    final head = mail('<CAF=abc+1@mail.Example.org>').split('\r\n\r\n').first;
    expect(head, contains('In-Reply-To: <CAF=abc+1@mail.Example.org>\r\n'));
    expect(head, contains('References: <CAF=abc+1@mail.Example.org>\r\n'));
    // The gateway writes the headers again and lets these two through.
    final sent = emailOutHead(head,
        from: 'x1me@x3n5k5.xprs.dev', to: 'a@example.org', id: 'q', domain: 'd');
    expect(sent, contains('In-Reply-To: <CAF=abc+1@mail.Example.org>\r\n'));
    for (final bad in ['', 'abc', '<a>\r\nBcc: x@y.org', '<a b>', '<a><b>']) {
      expect(mail(bad), isNot(contains('In-Reply-To')), reason: bad);
      expect(mail(bad), isNot(contains('Bcc')), reason: bad);
    }
  });
}
