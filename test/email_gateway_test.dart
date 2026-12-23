// The e-mail gateway (docs/plan-email.md): addresses, the SMTP
// conversation, what a mail becomes, and the listener on a real socket.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/station/email/email_address.dart';
import 'package:xprs_core/src/services/station/email/email_gateway.dart';
import 'package:xprs_core/src/services/station/email/email_listener_io.dart';
import 'package:xprs_core/src/services/station/email/email_mime.dart';
import 'package:xprs_core/src/services/station/email/email_split_io.dart';
import 'package:xprs_core/src/services/station/email/smtp_session.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

BigInt _big(String hex) {
  var r = BigInt.zero;
  for (final b in HEX.decode(hex)) {
    r = (r << 8) | BigInt.from(b);
  }
  return r;
}

final String gwPriv = '1' * 64;
final String toPriv = '2' * 64;
final BigInt gwD = _big(gwPriv);
final BigInt toD = _big(toPriv);
final String gwPub = NostrCrypto.derivePublicKey(gwPriv);
final String toPub = NostrCrypto.derivePublicKey(toPriv);

/// What the recipient reads out of `x:`: opened with its key and the key of
/// the gateway in `via:`.
String _open(String x) {
  final blob = base64Url.decode(base64Url.normalize(x));
  final clear = XprsCrypto.decryptFrom(
      toD, Uint8List.fromList(HEX.decode(gwPub)), Uint8List.fromList(blob));
  return utf8.decode(clear!);
}

late Directory tmp;
var _n = 0;

Future<EmailPrepared> _prepare(String mail) async {
  final dir = '${tmp.path}/m${_n++}';
  await Directory(dir).create();
  final f = File('$dir/mail.eml');
  await f.writeAsBytes(utf8.encode(mail.replaceAll('\n', '\r\n')));
  return emailPrepareFile(
    path: f.path,
    workDir: '$dir/work',
    envelopeFrom: 'bounce@example.org',
    to: [EmailRecipient('X1ABCD', toPub)],
    gatewayScalar: gwD,
    gatewayName: 'X3N5K5',
    nowMs: DateTime.utc(2026, 12, 21, 16, 5).millisecondsSinceEpoch,
  );
}

Uint8List _bytes(EmailFile f) => File(f.path).readAsBytesSync();

void main() {
  setUpAll(() async => tmp = await Directory.systemTemp.createTemp('email'));
  tearDownAll(() => tmp.delete(recursive: true));

  group('addresses', () {
    test('as a packet carries them', () {
      expect(xprsEmailAddress(' <Alice@Example.ORG> '), 'alice@example.org');
      expect(xprsEmailAddress('john-doe+x@mail.example.org'),
          'john-doe+x@mail.example.org');
      expect(xprsEmailAddress('no-at-sign'), isNull);
      expect(xprsEmailAddress('a b@example.org'), isNull);
      expect(xprsEmailAddress('a@localhost'), isNull);
      expect(xprsEmailAddress('${'a' * 80}@example.org'), isNull);
    });

    test('from a From: header', () {
      expect(xprsEmailFromHeader('"Alice A." <alice@example.org>'),
          'alice@example.org');
      expect(xprsEmailFromHeader('alice@example.org (Alice)'),
          'alice@example.org');
      expect(xprsEmailFromHeader('Alice'), isNull);
    });
  });

  group('a short plain mail is words', () {
    test('one packet: from the writer, to the callsign, sealed, via the gateway',
        () async {
      final r = await _prepare('From: Alice <alice@example.org>\n'
          'To: x1abcd@xprs.chat\n'
          'Subject: =?utf-8?B?T2zDoQ==?=\n'
          'Date: Mon, 21 Dec 2026 17:04:31 +0100\n'
          'Message-ID: <abc@example.org>\n'
          '\n'
          'See you at the quay.\n');
      expect(r.refusal, isNull);
      expect(r.asWords, isTrue);
      final w = r.out.single.wires.single;
      final p = XprsPacket.parse(w)!;
      expect(p['t'], 'message');
      expect(p['f'], 'alice@example.org');
      expect(p['d'], 'X1ABCD');
      expect(p['ts'], '2026-12-21_16:05:00'); // when it came in, to the minute
      expect(p['via'], 'X3N5K5');
      expect(p['sig'], isNull); // never signed as the gateway own words
      expect(p['m'], isNull);
      expect(p['zmid'], startsWith('em'));
      expect(_open(p['x']!), 'Olá\n\nSee you at the quay.');
      expect(r.out.single.files, isEmpty);
      expect(w.endsWith(' via:X3N5K5'), isTrue);
    });

    test('words that do not fit one packet: never split, the mail file',
        () async {
      final words = List.generate(20, (i) => 'word$i').join(' ');
      final r = await _prepare('From: alice@example.org\nSubject: Long\n\n$words\n');
      final p = XprsPacket.parse(r.out.single.wires.single)!;
      expect(p.has('n'), isFalse);
      expect(p['file'], endsWith('.eml'));
      expect(_open(p['x']!), 'Long');
    });

    test('much too long: the mail goes as its file', () async {
      final words = List.generate(2000, (i) => 'w$i').join(' ');
      final r = await _prepare('From: alice@example.org\nSubject: Huge\n\n$words\n');
      expect(r.asWords, isFalse);
      expect(r.out.single.files.single.ext, 'eml');
    });
  });

  group('anything else travels as files', () {
    const pdf = 'JVBERi0xLjQKJcfsj6IKMSAwIG9iago8PC9UeXBlL0NhdGFsb2c+PgplbmRvYmoK';
    String mailWith(String subject) => 'From: Alice <alice@example.org>\n'
        'Subject: $subject\n'
        'MIME-Version: 1.0\n'
        'Content-Type: multipart/mixed; boundary="b1"\n'
        '\n'
        'preamble\n'
        '--b1\n'
        'Content-Type: text/plain; charset=utf-8\n'
        '\n'
        'The report is attached.\n'
        '--b1\n'
        'Content-Type: application/pdf; name="report.pdf"\n'
        'Content-Disposition: attachment; filename="report.pdf"\n'
        'Content-Transfer-Encoding: base64\n'
        '\n'
        '$pdf\n'
        '--b1--\n';

    test('the mail, its attachment apart, and a message that says so',
        () async {
      final r = await _prepare(mailWith('Report'));
      expect(r.refusal, isNull);
      expect(r.attachments, 1);
      final out = r.out.single;
      expect(out.files.length, 2);
      final body = out.files[0];
      final att = out.files[1];
      expect(body.ext, 'eml');
      expect(att.ext, 'pdf');
      expect(att.name, 'report.pdf');

      final p = XprsPacket.parse(out.wires.single)!;
      expect('file:${p['file']}', body.token, reason: 'XPRS.md 7.7: <sha>.<ext>');
      expect(p['size'], '${_bytes(body).length}');
      expect(p['f'], 'alice@example.org');
      expect(p['via'], 'X3N5K5');
      expect(_open(p['x']!), startsWith('Report\nreport.pdf ('));

      // The recipient opens the mail with the gateway key...
      final mail = latin1.decode(XprsCrypto.decryptFrom(
          toD, Uint8List.fromList(HEX.decode(gwPub)), _bytes(body))!);
      expect(mail, contains('The report is attached.'));
      expect(mail, isNot(contains(pdf)));
      expect(mail, contains('message/external-body'));
      expect(mail, contains('file="${att.token}"'));
      // ...and the attachment with the key both ends share and the content
      // hash the stub names.
      final sha = RegExp(r'sha256=([0-9a-f]{64})').firstMatch(mail)!.group(1)!;
      final shared = XprsCrypto.ecdhShared(
          toD, Uint8List.fromList(HEX.decode(gwPub)))!;
      final opened =
          emailOpenAttachment(shared, HEX.decode(sha), _bytes(att))!;
      expect(opened, base64.decode(pdf));
      expect(crypto.sha256.convert(opened).toString(), sha);
    });

    test('the same file to the same person again is the same file', () async {
      final a = (await _prepare(mailWith('Report'))).out.single.files[1];
      final b = (await _prepare(mailWith('Re: Report'))).out.single.files[1];
      expect(b.token, a.token);
    });

    test('nested parts, a quoted-printable file and a large one, byte for byte',
        () async {
      final big = Uint8List.fromList(
          List.generate(2 * 1024 * 1024, (i) => (i * 7 + (i >> 9)) & 0xff));
      final b64 = base64.encode(big);
      final wrapped = StringBuffer();
      for (var i = 0; i < b64.length; i += 76) {
        wrapped.write(b64.substring(i, i + 76 > b64.length ? b64.length : i + 76));
        wrapped.write('\n');
      }
      final mail = 'From: alice@example.org\n'
          'Subject: Two files\n'
          'Content-Type: multipart/mixed; boundary=outer\n'
          '\n'
          '--outer\n'
          'Content-Type: multipart/alternative; boundary="inner"\n'
          '\n'
          '--inner\n'
          'Content-Type: text/plain\n'
          '\n'
          'plain words\n'
          '--inner\n'
          'Content-Type: text/html\n'
          '\n'
          '<p>html words</p>\n'
          '--inner--\n'
          '--outer\n'
          'Content-Type: text/plain; name=notes.txt\n'
          'Content-Disposition: attachment; filename=notes.txt\n'
          'Content-Transfer-Encoding: quoted-printable\n'
          '\n'
          'caf=C3=A9 and a long line that is soft=\n'
          ' broken\n'
          'second line\n'
          '--outer\n'
          'Content-Type: application/octet-stream; name=big.bin\n'
          'Content-Transfer-Encoding: base64\n'
          '\n'
          '$wrapped'
          '--outer--\n';
      final r = await _prepare(mail);
      expect(r.attachments, 2);
      final files = r.out.single.files;
      expect(files.map((f) => f.ext), ['eml', 'txt', 'bin']);
      final shared = XprsCrypto.ecdhShared(
          toD, Uint8List.fromList(HEX.decode(gwPub)))!;
      final body = latin1.decode(XprsCrypto.decryptFrom(
          toD, Uint8List.fromList(HEX.decode(gwPub)), _bytes(files[0]))!);
      expect(body, contains('plain words'));
      expect(body, contains('<p>html words</p>'));
      expect(body, contains('--inner--'));
      final shas = RegExp(r'sha256=([0-9a-f]{64})')
          .allMatches(body)
          .map((m) => m.group(1)!)
          .toList();
      expect(shas.length, 2);
      final notes = emailOpenAttachment(
          shared, HEX.decode(shas[0]), _bytes(files[1]))!;
      expect(utf8.decode(notes),
          'café and a long line that is soft broken\r\nsecond line');
      final opened =
          emailOpenAttachment(shared, HEX.decode(shas[1]), _bytes(files[2]))!;
      expect(opened, big);
      // One packet: the subject, and as much of the list as fits.
      final said = _open(XprsPacket.parse(r.out.single.wires.single)!['x']!);
      expect(said, startsWith('Two files'));
      expect('Two files\nnotes.txt (54 B)\nbig.bin (2.0 MB)', startsWith(said));
    });

    test('HTML is not turned into text: it is the file', () async {
      final r = await _prepare('From: alice@example.org\n'
          'Subject: News\n'
          'Content-Type: text/html; charset=utf-8\n'
          '\n'
          '<p>Hello</p>\n');
      expect(r.asWords, isFalse);
      expect(r.out.single.files.single.ext, 'eml');
      final p = XprsPacket.parse(r.out.single.wires.single)!;
      expect(_open(p['x']!), 'News');
    });

    test('no sender address in the header: the envelope one', () async {
      final r = await _prepare('From: nobody\n\nhi\n');
      // The envelope sender is used when the header has none.
      expect(r.refusal, isNull);
      expect(XprsPacket.parse(r.out.single.wires.single)!['f'],
          'bounce@example.org');
    });
  });

  test('MIME words and dates', () {
    expect(mimeDecodeWords('=?iso-8859-1?Q?Ol=E1?= =?utf-8?B?IQ==?='), 'Olá!');
    expect(emailParseDate('Mon, 21 Dec 2026 17:04:31 +0100'),
        DateTime.utc(2026, 12, 21, 16, 4, 31));
    expect(emailParseDate('21 Dec 26 08:00 GMT'), DateTime.utc(2026, 12, 21, 8));
  });

  group('the SMTP conversation', () {
    test('order, refusals, dot-stuffing, the mail handed over', () async {
      final host = _FakeHost();
      final said = <String>[];
      final s = SmtpSession(host, said.add, maxBytes: 1000);
      Future<void> c(String l) => s.feed(Uint8List.fromList(latin1.encode(l)));
      s.greet();
      await c('MAIL FROM:<a@example.org>');
      expect(said.last, startsWith('503'));
      await c('EHLO client.example.org');
      expect(said.last, '250 ENHANCEDSTATUSCODES');
      await c('MAIL FROM:<a@example.org> SIZE=10');
      expect(said.last, startsWith('250'));
      await c('RCPT TO:<x1zzzz@xprs.chat>');
      expect(said.last, startsWith('550 5.1.1'));
      await c('RCPT TO:<someone@other.org>');
      expect(said.last, startsWith('550 5.7.1'));
      await c('RCPT TO:<X1ABCD@XPRS.CHAT>');
      expect(said.last, startsWith('250'));
      // Case does not matter, in the callsign or the domain: one recipient.
      await c('RCPT TO:<x1AbCd@Xprs.Chat>');
      expect(said.last, startsWith('250'));
      await c('DATA');
      expect(said.last, startsWith('354'));
      await c('Subject: hi');
      await c('');
      await c('..leading dot');
      await c('.');
      expect(said.last, '250 2.0.0 OK');
      expect(host.data, 'Subject: hi\r\n\r\n.leading dot\r\n');
      expect(host.rcpts, {'x1abcd@xprs.chat': 'X1ABCD'});
      await c('QUIT');
      expect(s.wantsClose, isTrue);
    });

    test('a mail over the size is refused after its end', () async {
      final host = _FakeHost();
      final said = <String>[];
      final s = SmtpSession(host, said.add, maxBytes: 20);
      Future<void> c(String l) => s.feed(Uint8List.fromList(latin1.encode(l)));
      await c('HELO x');
      await c('MAIL FROM:<>');
      await c('RCPT TO:<x1abcd@xprs.chat>');
      await c('DATA');
      await c('a' * 40);
      await c('.');
      expect(said.last, startsWith('552'));
      expect(host.aborted, isTrue);
    });
  });

  test('the listener: a mail over a socket becomes files and packets',
      () async {
    final dir = await Directory.systemTemp.createTemp('email_gw');
    final stored = <String, Uint8List>{};
    final handed = <String>[];
    final gw = XprsEmailGateway(
      domains: {'xprs.chat'},
      spoolDir: '${dir.path}/spool',
      port: 0,
      address: '127.0.0.1',
    )
      ..keyFor = ((c) => c == 'X1ABCD' ? toPub : null)
      ..gatewayName = (() => 'X3N5K5')
      ..gatewayScalar = (() => gwD)
      ..store = ((f, forPub) async {
        final b = await File(f.path).readAsBytes();
        final t =
            'file:${base64Url.encode(crypto.sha256.convert(b).bytes).replaceAll('=', '')}.${f.ext}';
        stored[t] = b;
        return t;
      })
      ..vouched = ((_, _, _, _) async => null)
      ..hand = ((from, w) => handed.add(w))
      // The first mail could not be written to disk, the second is.
      ..kept = (() async => handed.length > 1)
      ..owners = (() => ['X3N5K5', 'X1ABCD']);
    await gw.start();
    final sock = await Socket.connect('127.0.0.1', gw.boundPort!);
    final lines = StreamController<String>();
    sock
        .cast<List<int>>()
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(lines.add);
    final q = StreamIterator(lines.stream);
    Future<String> reply() async {
      String l;
      do {
        await q.moveNext();
        l = q.current;
      } while (l.length > 3 && l[3] == '-');
      return l;
    }

    expect(await reply(), startsWith('220'));
    sock.write('EHLO test\r\n');
    expect(await reply(), startsWith('250 '));
    sock.write('MAIL FROM:<alice@example.org>\r\n');
    expect(await reply(), startsWith('250'));
    sock.write('RCPT TO:<x1abcd@xprs.chat>\r\n');
    expect(await reply(), startsWith('250'));
    // The owner of the server is its postmaster, whatever the case.
    sock.write('RCPT TO:<Postmaster@xprs.chat>\r\n');
    expect(await reply(), startsWith('250'));
    sock.write('RCPT TO:<webmaster@xprs.chat>\r\n');
    expect(await reply(), startsWith('550'));
    const mail = 'From: alice@example.org\r\nSubject: Hello\r\n'
        'Content-Type: text/html\r\n\r\n<b>hi</b>\r\n.\r\n';
    sock.write('DATA\r\n');
    expect(await reply(), startsWith('354'));
    sock.write(mail);
    expect(await reply(), startsWith('451'),
        reason: 'not on disk: its sender keeps it and tries again');
    sock.write('MAIL FROM:<alice@example.org>\r\n');
    expect(await reply(), startsWith('250'));
    sock.write('RCPT TO:<x1abcd@xprs.chat>\r\n');
    expect(await reply(), startsWith('250'));
    sock.write('DATA\r\n');
    expect(await reply(), startsWith('354'));
    sock.write(mail);
    expect(await reply(), '250 2.0.0 OK');
    sock.write('QUIT\r\n');
    expect(await reply(), startsWith('221'));
    await sock.close();
    await gw.stop();

    expect(handed.length, 2);
    final p = XprsPacket.parse(handed.last)!;
    expect(p['f'], 'alice@example.org');
    expect(stored.keys, contains('file:${p['file']}'));
    expect(gw.received, 1);
    expect([
      for (final f in Directory('${dir.path}/spool').listSync())
        f.uri.pathSegments.last
    ], ['limits.json'], reason: 'no mail is left behind');
    await dir.delete(recursive: true);
  });
}

class _FakeHost implements SmtpHost {
  final StringBuffer _buf = StringBuffer();
  String get data => _buf.toString();
  Map<String, String> rcpts = {};
  bool aborted = false;

  @override
  String get hostname => 'mail.test';
  @override
  Set<String> get domains => {'xprs.chat'};
  @override
  String? recipient(String local) =>
      local.toUpperCase() == 'X1ABCD' ? 'X1ABCD' : null;
  @override
  bool get tlsOffered => false;
  @override
  bool mayAsk() => true;
  @override
  void beginData() => _buf.clear();
  @override
  void dataLine(Uint8List line) => _buf.write(latin1.decode(line));
  @override
  Future<String> endData(String from, Map<String, String> r) async {
    rcpts = r;
    return '250 2.0.0 OK';
  }

  @override
  void abortData() => aborted = true;
}
