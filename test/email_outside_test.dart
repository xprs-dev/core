// Mail to and from other domains: the limits, the DNS client, the sender
// checks (SPF, DMARC, DKIM), the queue and the SMTP client against a server
// on this machine, and what a hostile client may not do.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:pointycastle/export.dart';
import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart' show NostrCrypto, XprsCrypto;
import 'package:test/test.dart';
import 'package:xprs_core/src/services/station/email/email_dkim_io.dart';
import 'package:xprs_core/src/services/station/email/email_dkim_key_io.dart';
import 'package:xprs_core/src/services/station/email/email_dns_io.dart';
import 'package:xprs_core/src/services/station/email/email_gateway.dart' show emailCbcOpen;
import 'package:xprs_core/src/services/station/email/email_limits.dart';
import 'package:xprs_core/src/services/station/email/email_listener_io.dart';
import 'package:xprs_core/src/services/station/email/email_outbound_io.dart';
import 'package:xprs_core/src/services/station/email/email_outmail.dart';
import 'package:xprs_core/src/services/station/email/email_policy.dart';
import 'package:xprs_core/src/services/station/email/email_read.dart';

/// Names answered from a table; a name listed as null has no answer at all.
class _Dns extends EmailDns implements EmailPolicyDns {
  _Dns({this.t = const {}, this.addr = const {}, this.m = const {}});
  final Map<String, List<String>?> t;
  final Map<String, List<String>> addr;
  final Map<String, List<(int, String)>> m;
  @override
  Future<List<String>> txt(String name) async {
    if (t.containsKey(name) && t[name] == null) throw EmailDnsUnavailable(name);
    return t[name] ?? const [];
  }

  @override
  Future<List<(int, String)>> mx(String name) async => m[name] ?? const [];
  @override
  Future<List<InternetAddress>> a(String name) async =>
      [for (final v in addr[name] ?? const []) InternetAddress(v)];
  @override
  Future<List<InternetAddress>> aaaa(String name) async => const [];
  @override
  Future<List<List<int>>> addresses(String name, {required bool v6}) async =>
      v6 ? const [] : [for (final a in await a(name)) a.rawAddress];
  @override
  Future<List<String>> mxHosts(String name) async =>
      [for (final (_, h) in await mx(name)) h];
}

/// A mail server that takes one conversation per connection and answers as
/// told; what it was given is in [mails].
class _Mta {
  _Mta(this.server, this.answer, this.extra);
  final ServerSocket server;
  String Function(String verb) answer;
  final List<String> extra;
  final List<String> mails = [];
  final List<String> said = [];

  static Future<_Mta> start(
      {String Function(String verb)? answer,
      List<String> extra = const []}) async {
    final s = await ServerSocket.bind('127.0.0.1', 0);
    final m = _Mta(s, answer ?? (_) => '', extra);
    s.listen(m._serve);
    return m;
  }

  void _serve(Socket s) {
    final buf = StringBuffer();
    var data = false;
    s.done.ignore();
    s.write('220 there\r\n');
    s.listen((b) {
      buf.write(latin1.decode(b));
      while (true) {
        final t = buf.toString();
        if (data) {
          final end = t.indexOf('\r\n.\r\n');
          if (end < 0) return;
          mails.add(t.substring(0, end));
          buf
            ..clear()
            ..write(t.substring(end + 5));
          data = false;
          final a = answer('.');
          s.write('${a.isEmpty ? '250 taken' : a}\r\n');
          continue;
        }
        final nl = t.indexOf('\r\n');
        if (nl < 0) return;
        final line = t.substring(0, nl);
        buf
          ..clear()
          ..write(t.substring(nl + 2));
        said.add(line);
        final verb = line.split(RegExp('[ :]')).first.toUpperCase();
        final a = answer(verb);
        if (a.isNotEmpty) {
          s.write('$a\r\n');
        } else if (verb == 'EHLO') {
          for (final e in extra) {
            s.write('250-$e\r\n');
          }
          s.write('250 SIZE 100\r\n');
        } else if (verb == 'DATA') {
          data = true;
          s.write('354 go\r\n');
        } else {
          s.write('250 ok\r\n');
        }
      }
    }, onError: (_) {});
  }
}

void main() {
  late Directory tmp;
  setUp(() async => tmp = await Directory.systemTemp.createTemp('email-outside'));
  tearDown(() => tmp.delete(recursive: true));

  group('limits', () {
    var now = 1000000000000;
    late EmailLimits l;
    setUp(() {
      now = 1000000000000;
      l = EmailLimits(nowMs: () => now);
    });
    void hours(num h) => now += (h * 3600000).round();

    test('a new callsign: few mails, few strangers, and it recovers', () {
      for (var i = 0; i < EmailLimits.newHour.max; i++) {
        expect(l.takeOut('X1NEW', 'a@example.org'), isNull);
      }
      expect(l.takeOut('X1NEW', 'a@example.org'), contains('last hour'));
      expect(l.takeOut('X1OTHER', 'a@example.org'), isNull,
          reason: 'one callsign does not use up another');
      hours(1.1);
      expect(l.takeOut('X1NEW', 'a@example.org'), isNull);
    });

    test('many different strangers in a day are refused, known people not', () {
      for (var i = 0; i < EmailLimits.newStrangers.max; i++) {
        expect(l.takeOut('X1NEW', 'p$i@example.org'), isNull);
        hours(0.5);
      }
      expect(l.takeOut('X1NEW', 'more@example.org'), contains('recipients'));
      expect(l.takeOut('X1NEW', 'p5@example.org'), isNull);
      // Somebody who wrote first is no stranger.
      expect(l.takeIn('192.0.2.1', 'friend@example.org', ['X1NEW']), isNull);
      expect(l.takeOut('X1NEW', 'friend@example.org'), isNull);
    });

    test('a thousand new callsigns share one pool; an old one still sends', () {
      expect(l.takeOut('X1OLD', 'a@example.org'), isNull);
      hours(24 * 4);
      expect(l.isNew('X1OLD'), isFalse);
      var taken = 0;
      for (var i = 0; i < 1000; i++) {
        if (l.takeOut('X1N$i', 'v$i@example.org') == null) taken++;
      }
      expect(taken, EmailLimits.newAll.max);
      expect(l.takeOut('X1OLD', 'a@example.org'), isNull);
    });

    test('asking first costs nothing', () {
      for (var i = 0; i < 100; i++) {
        expect(l.takeOut('X1NEW', 'a@example.org', count: false), isNull);
      }
    });

    test('one sender to many callsigns, many mails to one', () {
      for (var i = 0; i < EmailLimits.inSenderPeople.max; i++) {
        expect(l.takeIn('192.0.2.$i', 's@example.org', ['X1P$i']), isNull);
      }
      expect(l.takeIn('192.0.2.99', 's@example.org', ['X1MORE']),
          startsWith('451'), reason: 'whatever address it comes from');
      expect(l.takeIn('192.0.2.99', 's@example.org', ['X1P1']), isNull,
          reason: 'somebody it writes to already');
      for (var i = 0; i < EmailLimits.inPair.max; i++) {
        l.takeIn('198.51.100.$i', 't@example.org', ['X1V']);
      }
      expect(l.takeIn('198.51.100.99', 't@example.org', ['X1V']),
          startsWith('452'));
    });

    test('ten addresses of one domain are one sender to a person', () {
      var taken = 0;
      for (var i = 0; i < 100; i++) {
        if (l.takeIn('198.51.100.$i', 'n$i@bulk.example', ['X1V']) == null) {
          taken++;
        }
      }
      expect(taken, EmailLimits.inDomainPair.max);
      expect(l.takeIn('192.0.2.1', 'friend@example.org', ['X1V']), isNull);
    });

    test('strangers making up addresses push out no callsign', () {
      for (var i = 0; i < EmailLimits.newHour.max; i++) {
        l.takeOut('X1NEW', 'a@example.org');
      }
      for (var i = 0; i < EmailLimits.maxKeys + 100; i++) {
        l.ask('2001:db8:${(i >> 16).toRadixString(16)}:${(i & 0xffff).toRadixString(16)}::1');
      }
      expect(l.takeOut('X1NEW', 'a@example.org'), isNotNull);
    });

    test('guessing callsigns: counted by address, an IPv6 /64 is one', () {
      for (var i = 0; i < EmailLimits.inPeerAsks.max; i++) {
        expect(l.ask('2001:db8:1:2::$i'), isTrue);
      }
      expect(l.ask('2001:db8:1:2:ffff::1'), isFalse);
      expect(l.ask('2001:db8:1:3::1'), isTrue);
      expect(EmailLimits.netOf('::ffff:192.0.2.7'), '192.0.2.7');
    });

    test('kept across a restart', () {
      for (var i = 0; i < EmailLimits.newHour.max; i++) {
        l.takeOut('X1NEW', 'a@example.org');
      }
      final again = EmailLimits(nowMs: () => now)
        ..load(jsonDecode(jsonEncode(l.toJson())) as Map);
      expect(again.takeOut('X1NEW', 'a@example.org'), isNotNull);
    });
  });

  group('the headers and the body that leave', () {
    test('who writes is the gateway to say; nothing extra goes through', () {
      final h = emailOutHead(
          'From: x1me@xprs.chat\r\nFrom: boss@xprs.chat\r\nSender: a@b.org\r\n'
          'Reply-To: evil@example.net\r\nBcc: x@example.org\r\n'
          'To: a@example.org, b@example.org\r\nReceived: from phone\r\n'
          'Subject: Hi\r\n there\r\nSubject: twice\r\n'
          'Content-Type: text/plain',
          from: 'x1me@xprs.chat', to: 'a@example.org', id: 'k1',
          domain: 'xprs.chat');
      expect(
          h,
          'From: X1ME <x1me@xprs.chat>\r\nTo: <a@example.org>\r\n'
          'Message-ID: <k1@xprs.chat>\r\nMIME-Version: 1.0\r\n'
          'Subject: Hi\r\n there\r\nContent-Type: text/plain\r\n\r\n');
    });

    test('no hidden end of mail, however it is cut into pieces', () {
      const hostile = 'a\n.\nMAIL FROM:<x@y.z>\r.\r\n.\r\nend';
      for (var size = 1; size < 9; size++) {
        final d = EmailDotStuffer();
        final out = <int>[];
        for (var i = 0; i < hostile.length; i += size) {
          out.addAll(d.add(latin1.encode(
              hostile.substring(i, min(i + size, hostile.length)))));
        }
        out.addAll(d.close());
        expect(latin1.decode(out),
            'a\r\n..\r\nMAIL FROM:<x@y.z>\r\n..\r\n..\r\nend\r\n.\r\n');
      }
    });
  });

  group('the queue and the SMTP client', () {
    late EmailOutbound out;
    final failed = <String>[];
    var now = 0;

    Future<String> mail([String body = 'Hello\r\n.dot\r\n']) async {
      final p = '${tmp.path}/in.eml';
      await File(p).writeAsString(
          'From: x1me@xprs.chat\r\nReply-To: evil@example.net\r\n'
          'Subject: Hi\r\n\r\n$body');
      return p;
    }

    EmailOutbound box(int port, {EmailRelay? relay, bool publicOnly = false,
        Map<String, List<(int, String)>>? mx}) =>
        EmailOutbound(
            dir: '${tmp.path}/queue',
            hostname: 'mail.xprs.chat',
            relay: relay,
            mxPort: port,
            publicOnly: publicOnly,
            nowMs: () => now,
            dns: _Dns(
                m: mx ?? {'example.org': [(10, 'mx.example.org')]},
                addr: {'mx.example.org': ['127.0.0.1']}),
            failed: (m, why) async => failed.add('${m.writer} ${m.to} $why'));

    Future<void> send(EmailOutbound o, {String to = 'a@example.org'}) async {
      await o.start();
      expect(
          await o.add(await mail(), id: 'k1', writer: 'X1ME',
              from: 'x1me@xprs.chat', to: to),
          isTrue);
      await o.settled();
    }

    setUp(() {
      failed.clear();
      now = 1000;
    });
    tearDown(() => out.stop());

    test('delivered, its headers written again, the queue empty', () async {
      final mta = await _Mta.start();
      out = box(mta.server.port);
      await send(out);
      expect(out.sent, 1);
      expect(out.waiting, 0);
      expect(mta.said, contains('EHLO mail.xprs.chat'));
      expect(mta.said.any((l) => l.startsWith('MAIL FROM:<x1me@xprs.chat> SIZE=')),
          isTrue);
      expect(mta.said, contains('RCPT TO:<a@example.org>'));
      expect(mta.mails.single, contains('Subject: Hi'));
      expect(mta.mails.single, contains('\r\n..dot'));
      expect(mta.mails.single, isNot(contains('evil')));
      expect(Directory('${tmp.path}/queue').listSync(), isEmpty);
      expect(failed, isEmpty);
    });

    test('a server whose replies arrive in pieces', () async {
      final s = await ServerSocket.bind('127.0.0.1', 0);
      final got = StringBuffer();
      s.listen((c) {
        c.done.ignore();
        c.setOption(SocketOption.tcpNoDelay, true);
        // Two bytes at a time, each its own segment.
        Future<void> slow(String t) async {
          for (var i = 0; i < t.length; i += 2) {
            c.write(t.substring(i, min(i + 2, t.length)));
            await c.flush();
            await Future<void>.delayed(const Duration(milliseconds: 2));
          }
        }

        var chain = slow('220-there\r\n220 ready\r\n');
        var data = false;
        c.listen((b) {
          final t = latin1.decode(b);
          got.write(t);
          if (data && !got.toString().endsWith('\r\n.\r\n')) return;
          final reply = data
              ? '250 taken\r\n'
              : t.startsWith('EHLO')
                  ? '250-there\r\n250 8BITMIME\r\n'
                  : t.startsWith('DATA') ? '354 go\r\n' : '250 ok\r\n';
          data = t.startsWith('DATA');
          chain = chain.then((_) => slow(reply)).catchError((_) {});
        }, onError: (_) {});
      });
      out = box(s.port);
      await send(out);
      expect(out.sent, 1);
      expect(got.toString(), contains('Subject: Hi'));
      await s.close();
    });

    test('signed for the names whose DNS has the key, and it checks', () async {
      final key = await EmailDkimKey.open('${tmp.path}/dkim.json');
      final again = await EmailDkimKey.open('${tmp.path}/dkim.json');
      expect(again.record, key.record, reason: 'made once');
      expect((await File('${tmp.path}/dkim.json').stat()).modeString(),
          'rw-------');
      final dns = _Dns(t: {
        'xprs._domainkey.x3n5k5.xprs.dev': [key.record],
        'xprs._domainkey.xprs.chat': ['v=DKIM1; k=rsa; p=b3RoZXI='],
      }, m: {'example.org': [(10, 'mx.example.org')]},
          addr: {'mx.example.org': ['127.0.0.1']});
      final mta = await _Mta.start();
      out = EmailOutbound(
          dir: '${tmp.path}/queue', hostname: 'mail.xprs.chat',
          mxPort: mta.server.port, publicOnly: false, nowMs: () => now,
          dkim: key, signFor: () => ['x3n5k5.xprs.dev'], dns: dns,
          failed: (_, _) async {});
      await out.start();
      final p = await mail('One\n.two  \r\n\r\nthree\r\n\r\n\r\n');
      await out.add(p, id: 'k1', writer: 'X1ME', from: 'x1me@xprs.chat',
          to: 'a@example.org');
      await out.settled();
      final got = mta.mails.single;
      expect('DKIM-Signature'.allMatches(got).length, 1,
          reason: 'not for xprs.chat, whose record is another key');
      expect(got, contains('d=x3n5k5.xprs.dev; s=xprs'));
      // As a receiver has it: the doubled dots taken off again.
      final plain = '$got\r\n'.replaceAll('\r\n..', '\r\n.');
      final rec = '${tmp.path}/received.eml';
      await File(rec).writeAsString(plain);
      // Everybody gets a name under xprs.dev: each is its own organisation.
      expect(await emailDkimPasses((rec, 'xprs.dev', dns)), isFalse);
      expect(await emailDkimPasses((rec, 'x3n5k5.xprs.dev', dns)), isTrue);
      await File(rec).writeAsString(plain.replaceFirst('One', 'Two'));
      expect(await emailDkimPasses((rec, 'x3n5k5.xprs.dev', dns)), isFalse);
    });

    test('a text in base64 leaves as text; other letters quoted', () async {
      final mta = await _Mta.start();
      out = box(mta.server.port);
      await out.start();
      Future<String> leave(String id, String text) async {
        final p = '${tmp.path}/$id.eml';
        await File(p).writeAsString('From: x1me@xprs.chat\r\nSubject: Hi\r\n'
            'Content-Type: text/plain; charset=utf-8\r\n'
            'Content-Transfer-Encoding: base64\r\n\r\n'
            '${base64.encode(utf8.encode(text))}\r\n');
        await out.add(p, id: id, writer: 'X1ME', from: 'x1me@xprs.chat',
            to: 'a@example.org');
        await out.settled();
        return mta.mails.last;
      }

      final plain = await leave('k1', 'At noon?\r\nBring the menu.');
      expect(plain, contains('Content-Transfer-Encoding: 7bit'));
      expect(plain, isNot(contains('base64')));
      expect(plain, endsWith('\r\n\r\nAt noon?\r\nBring the menu.'));
      const long = 'Olá, amanhã às 9 = ótimo. ';
      final quoted = await leave('k2', long * 20);
      expect(quoted, contains('Content-Transfer-Encoding: quoted-printable'));
      expect(quoted.split('\r\n').every((l) => l.length <= 76), isTrue);
      expect(emailRead(Uint8List.fromList(latin1.encode('$quoted\r\n'))).text.trim(),
          (long * 20).trim());
    });

    test('refused for good: the writer hears why', () async {
      final mta = await _Mta.start(
          answer: (v) => v == 'RCPT' ? '550 5.1.1 no such user' : '');
      out = box(mta.server.port);
      await send(out);
      expect(failed.single, 'X1ME a@example.org 550 5.1.1 no such user');
      expect(out.waiting, 0);
    });

    test('a server that goes silent is left, and holds up no other domain',
        () async {
      final mute = await ServerSocket.bind('127.0.0.1', 0);
      mute.listen((c) => c.listen((_) {}, onError: (_) {}));
      out = box(mute.port)..attempt = const Duration(milliseconds: 300);
      await out.start();
      final sw = Stopwatch()..start();
      for (var i = 0; i < 3; i++) {
        await out.add(await mail(), id: 'k$i', writer: 'X1ME',
            from: 'x1me@xprs.chat', to: 'a@example.org');
      }
      await out.settled();
      expect(sw.elapsed, lessThan(const Duration(seconds: 5)));
      expect(out.waiting, 3, reason: 'tried again later');
      await mute.close();
    });

    test('the log says why, never who', () {
      expect(emailBareReason('550 5.1.1 <bob@example.org> unknown'),
          '550 5.1.1 <(address)> unknown');
    });

    test('later: kept across a restart, tried again, then delivered', () async {
      final mta = await _Mta.start(
          answer: (v) => v == 'MAIL' ? '451 greylisted' : '');
      out = box(mta.server.port);
      await send(out);
      expect(out.waiting, 1);
      expect(failed, isEmpty);
      await out.stop();
      mta.answer = (_) => '';
      now += const Duration(minutes: 6).inMilliseconds;
      out = box(mta.server.port);
      await out.start();
      await out.settled();
      expect(out.sent, 1);
      expect(mta.mails.length, 1);
    });

    test('a domain cannot aim this server at a private network', () async {
      final mta = await _Mta.start();
      out = box(mta.server.port, publicOnly: true);
      await send(out);
      expect(mta.said, isEmpty);
      expect(failed.single, contains('no mail server found'));
      for (final ip in ['127.0.0.1', '10.1.2.3', '192.168.178.1', '172.20.0.1',
        '169.254.1.1', '100.64.0.1', '0.0.0.0', '::1', 'fe80::1', 'fd00::1',
        '::ffff:192.168.1.1']) {
        expect(emailIsPublicAddress(InternetAddress(ip)), isFalse, reason: ip);
      }
      expect(emailIsPublicAddress(InternetAddress('142.250.1.27')), isTrue);
      expect(emailIsPublicAddress(InternetAddress('2a00:1450::1')), isTrue);
    });

    test('a domain that takes no mail (null MX)', () async {
      out = box(1, mx: {'example.org': [(0, '')]});
      await send(out);
      expect(failed.single, contains('does not take e-mail'));
    });

    test('a relay without TLS never sees the password', () async {
      final mta = await _Mta.start(extra: ['AUTH PLAIN']);
      out = box(1,
          relay: EmailRelay('127.0.0.1', mta.server.port,
              user: 'me', password: 'hunter2'));
      await send(out);
      expect(mta.said.where((l) => l.startsWith('AUTH')), isEmpty);
      expect(mta.mails, isEmpty);
      expect(out.waiting, 1);
    });

    test('a relay whose certificate does not check gets nothing', () async {
      final key = '${tmp.path}/key.pem', cert = '${tmp.path}/cert.pem';
      final made = await Process.run('openssl', ['req', '-x509', '-newkey',
        'rsa:2048', '-nodes', '-keyout', key, '-out', cert, '-days', '2',
        '-subj', '/CN=localhost']);
      expect(made.exitCode, 0);
      final ctx = SecurityContext()
        ..useCertificateChain(cert)
        ..usePrivateKey(key);
      // Direct delivery goes on (TLS or nothing at all); a relay must check.
      for (final viaRelay in [false, true]) {
        final got = <String>[];
        final s = await ServerSocket.bind('127.0.0.1', 0);
        s.listen((c) {
          late StreamSubscription<Uint8List> sub;
          c.done.ignore();
          c.write('220 there\r\n');
          sub = c.listen((b) async {
            final l = latin1.decode(b);
            if (l.startsWith('EHLO')) c.write('250-x\r\n250 STARTTLS\r\n');
            if (l.startsWith('STARTTLS')) {
              c.write('220 go\r\n');
              await c.flush();
              sub.pause();
              try {
                final t = await SecureSocket.secureServer(c, ctx);
                t.done.ignore();
                t.listen((b) {
                  got.add(latin1.decode(b));
                  t.write('550 no\r\n');
                }, onError: (_) {});
              } catch (_) {}
            }
          }, onError: (_) {});
        });
        out = box(s.port, relay: viaRelay
            ? EmailRelay('127.0.0.1', s.port, user: 'me', password: 'hunter2')
            : null);
        final r = await out.deliver('x1me@xprs.chat', 'a@example.org', await mail());
        expect(got.isEmpty, viaRelay, reason: '$viaRelay ${r.why}');
        await s.close();
      }
    });
  });

  test('text of HTML: one pass, whatever a stranger writes', () {
    expect(
        emailTextOfHtml('<head><title>x</title></head><p>Ol&#225; &amp;lt; you</p>'
            '<script>a<b</script>\n\n\n<ul><li>one<li>two</ul>&#99999999;&#0;'),
        'Olá &lt; you\n\n- one\n- two\n\n&#99999999;');
    final sw = Stopwatch()..start();
    for (final t in ['<head>', '<script ', '<', '&', ' \t', '<style></x>']) {
      emailTextOfHtml(t * 200000);
    }
    expect(sw.elapsed, lessThan(const Duration(seconds: 5)));
  });

  test('the DNS client: MX, TXT in pieces, no such name, a wrong id', () async {
    final s = await RawDatagramSocket.bind('127.0.0.1', 0);
    s.listen((e) {
      final d = e == RawSocketEvent.read ? s.receive() : null;
      if (d == null) return;
      final q = d.data;
      final name = latin1.decode(q.sublist(13, 13 + q[12]));
      List<int> rr(int type, List<int> data) =>
          [0xc0, 12, 0, type, 0, 1, 0, 0, 0, 60, 0, data.length, ...data];
      final rrs = switch (name) {
        'mx' => [
            rr(15, [0, 20, 1, 98, 0xc0, 15]),
            rr(15, [0, 5, 1, 65, 0xc0, 15]),
          ],
        'txt' => [rr(16, [3, ...latin1.encode('v=s'), 3, ...latin1.encode('pf1')])],
        _ => <List<int>>[],
      };
      List<int> reply(int id) => [
            id, q[1], 0x81, name == 'gone' ? 0x83 : 0x80, 0, 1, 0, rrs.length, //
            0, 0, 0, 0, ...q.sublist(12), for (final r in rrs) ...r
          ];
      s.send(reply(q[0] ^ 1), d.address, d.port); // somebody guessing
      s.send(reply(q[0]), d.address, d.port);
    });
    final dns = EmailDns(
        servers: ['127.0.0.1'], port: s.port, timeout: const Duration(seconds: 1));
    expect(await dns.mx('mx.org'), [(5, 'a.org'), (20, 'b.org')]);
    expect(await dns.txt('txt.org'), ['v=spf1']);
    expect(await dns.txt('gone.org'), isEmpty);
    s.close();
    await expectLater(dns.txt('txt.org'), throwsA(isA<EmailDnsUnavailable>()));
  });

  group('who a mail may say it is from', () {
    final ok = [192, 0, 2, 10], bad = [198, 51, 100, 7];
    final dns = _Dns(t: {
      'bank.example': ['v=spf1 include:_spf.host.example -all'],
      '_spf.host.example': ['v=spf1 ip4:192.0.2.0/24 ~all'],
      '_dmarc.bank.example': ['v=DMARC1; p=reject'],
      'mx.example': ['v=spf1 mx a:web.example/24 -all'],
      'loop.example': ['v=spf1 include:loop.example -all'],
      'soft.example': ['v=spf1 ~all'],
      'plain.example': ['hello'],
      'to.example': ['v=spf1 redirect=mx.example'],
    }, m: {'mx.example': [(1, 'h.example')]},
        addr: {'h.example': ['192.0.2.10'], 'web.example': ['198.51.100.99']});

    test('SPF', () async {
      expect(await emailSpf(dns, 'bank.example', ok), SpfResult.pass);
      expect(await emailSpf(dns, 'bank.example', bad), SpfResult.fail);
      expect(await emailSpf(dns, 'mx.example', ok), SpfResult.pass);
      expect(await emailSpf(dns, 'mx.example', bad), SpfResult.pass);
      expect(await emailSpf(dns, 'mx.example', [203, 0, 113, 1]), SpfResult.fail);
      expect(await emailSpf(dns, 'to.example', [203, 0, 113, 1]), SpfResult.fail);
      expect(await emailSpf(dns, 'soft.example', bad), SpfResult.softfail);
      expect(await emailSpf(dns, 'plain.example', bad), SpfResult.none);
      expect(await emailSpf(dns, 'loop.example', bad), SpfResult.error);
    });

    test('DMARC: strict domains need a proof, others are as before', () async {
      Future<String?> may(List<int> ip, String env, String from,
              {bool dkim = false}) =>
          emailMayClaim(dns,
              ip: ip, envelope: env, from: from, dkim: (_) async => dkim);
      expect(await may(ok, 'bank.example', 'bank.example'), isNull);
      expect(await may(ok, 'bank.example', 'mail.bank.example'), isNull,
          reason: 'the same organisation');
      expect(await may(bad, 'soft.example', 'bank.example'), startsWith('550'));
      expect(await may(bad, 'soft.example', 'bank.example', dkim: true), isNull,
          reason: 'forwarded, its signature intact');
      expect(await may(bad, 'soft.example', 'soft.example'), isNull);
      expect(await may([203, 0, 113, 1], 'mx.example', 'mx.example'),
          startsWith('550'));
      expect(emailOrgDomain('a.b.shop.co.uk'), 'shop.co.uk');
    });

    test('DKIM: a signature checks, and a changed mail does not', () async {
      final gen = RSAKeyGenerator()
        ..init(ParametersWithRandom(
            RSAKeyGeneratorParameters(BigInt.from(65537), 1024, 12),
            FortunaRandom()
              ..seed(KeyParameter(Uint8List.fromList(
                  List.generate(32, (_) => Random.secure().nextInt(256)))))));
      final pair = gen.generateKeyPair();
      final pub = pair.publicKey as RSAPublicKey;
      final priv = pair.privateKey as RSAPrivateKey;
      List<int> derInt(BigInt v) {
        var h = v.toRadixString(16);
        if (h.length.isOdd) h = '0$h';
        final b = [for (var i = 0; i < h.length; i += 2)
          int.parse(h.substring(i, i + 2), radix: 16)];
        if (b.first & 0x80 != 0) b.insert(0, 0);
        return [2, if (b.length > 127) 0x81, b.length, ...b];
      }
      final ints = [...derInt(pub.modulus!), ...derInt(pub.exponent!)];
      final der = [0x30, 0x81, ints.length, ...ints];

      const body = 'Dear  customer,\t \r\nhello\r\n\r\n\r\n';
      const canonBody = 'Dear customer,\r\nhello\r\n';
      final bh = base64.encode(crypto.sha256.convert(latin1.encode(canonBody)).bytes);
      final head = 'v=1; a=rsa-sha256; c=relaxed/relaxed; d=bank.example;'
          ' s=k; h=from:subject; bh=$bh; b=';
      final signed = 'from:Bank <a@bank.example>\r\nsubject:Hello there\r\n'
          'dkim-signature:$head';
      final signer = RSASigner(SHA256Digest(), '0609608648016503040201')
        ..init(true, PrivateKeyParameter<RSAPrivateKey>(priv));
      final b = base64.encode(
          signer.generateSignature(Uint8List.fromList(latin1.encode(signed))).bytes);
      final keys = _Dns(t: {
        'k._domainkey.bank.example': ['v=DKIM1; k=rsa; p=${base64.encode(der)}']
      });
      Future<bool> check(String mail, [String org = 'bank.example']) async {
        final p = '${tmp.path}/dkim.eml';
        await File(p).writeAsString(mail);
        return emailDkimPasses((p, org, keys));
      }
      final folded = '${b.substring(0, 60)}\r\n ${b.substring(60)}';
      final mail = 'DKIM-Signature: $head$folded\r\n'
          'From: Bank  <a@bank.example>\r\nSubject: Hello\r\n there\r\n\r\n$body';
      expect(await check(mail), isTrue);
      expect(await check(mail.replaceFirst('hello', 'hallo')), isFalse);
      expect(await check(mail.replaceFirst('a@bank', 'b@bank')), isFalse);
      expect(await check(mail, 'other.example'), isFalse);
    });
  });

  group('a client at the door', () {
    final pub = NostrCrypto.derivePublicKey('2' * 64);
    late XprsEmailGateway gw;
    final handed = <String>[];

    setUp(() async {
      handed.clear();
      gw = XprsEmailGateway(
          domains: {'xprs.chat'}, spoolDir: '${tmp.path}/spool', port: 0,
          address: '127.0.0.1')
        ..keyFor = ((c) => c.startsWith('X1') ? pub : null)
        ..gatewayName = (() => 'X3N5K5')
        ..gatewayScalar = (() => BigInt.from(7))
        ..store = ((f, _) async => f.token)
        ..vouched = ((_, _, _, _) async => null)
        ..kept = (() async => true)
        ..hand = ((_, w) => handed.add(w));
      await gw.start();
    });
    tearDown(() => gw.stop());

    /// The replies to [say], sent whole (a client that does not wait).
    Future<String> talk(String say) async {
      final s = await Socket.connect('127.0.0.1', gw.boundPort!);
      final out = StringBuffer();
      s.write('${say}QUIT\r\n');
      await for (final b in s.timeout(const Duration(seconds: 10))) {
        out.write(latin1.decode(b));
      }
      s.destroy();
      return out.toString();
    }

    String mail(String headers, {String to = 'x1abcd', String body = 'Hi\r\n'}) =>
        'EHLO c\r\nMAIL FROM:<a@example.org>\r\nRCPT TO:<$to@xprs.chat>\r\n'
        'DATA\r\n$headers\r\n\r\n$body.\r\n';

    test('taken as before', () async {
      expect(await talk(mail('From: a@example.org')), contains('250 2.0.0'));
      expect(handed.length, 1);
    });

    test('nobody outside writes as a person of this domain', () async {
      expect(await talk(mail('From: x1boss@xprs.chat')), contains('550 5.7.1'));
      expect(await talk(mail('From: a@example.org\r\nFrom: x1boss@xprs.chat')),
          contains('550 5.6.0'));
      expect(await talk(mail('Subject: who')), contains('550 5.6.0'));
      expect(handed, isEmpty);
    });

    test('headers two readers could read differently are read by nobody',
        () async {
      for (final h in [
        '\r\nFrom: a@example.org\r\nSubject: blank line first',
        'From: a@example.org\r\njunk\r\n <x1boss@xprs.chat>',
        'From: a@example.org\r\n: none\r\n\t<x1boss@xprs.chat>',
        ' <x1boss@xprs.chat>\r\nFrom: a@example.org',
      ]) {
        final r = await talk('EHLO c\r\nMAIL FROM:<x1boss@xprs.chat>\r\n'
            'RCPT TO:<x1abcd@xprs.chat>\r\nDATA\r\n$h\r\n\r\nHi\r\n.\r\n');
        expect(r, contains('550 5.6.0'), reason: h);
      }
      expect(handed, isEmpty);
    });

    test('the packet names the sender that was checked', () async {
      await talk(mail('From: "Boss <x1boss@xprs.chat>" <a@example.org>'));
      expect(handed.single, contains('f:a@example.org '));
    });

    test('a flood of lines waits its turn and is let go', () async {
      final s = await Socket.connect('127.0.0.1', gw.boundPort!);
      s.done.ignore();
      s.listen((_) {}, onError: (_) {});
      s.add(Uint8List(4 * 1024 * 1024)..fillRange(0, 4 * 1024 * 1024, 10));
      await s.flush().timeout(const Duration(seconds: 5), onTimeout: () {})
          .catchError((_) {});
      s.destroy();
      expect(await talk(mail('From: a@example.org')), contains('250 2.0.0'),
          reason: 'others are served');
    });

    test('an attachment named in another alphabet is taken, name and all',
        () async {
      final kept = <String, List<int>>{};
      gw.store = (f, _) async {
        kept[f.token] = await File(f.path).readAsBytes();
        return f.token;
      };
      final r = await talk('EHLO c\r\nMAIL FROM:<a@example.org>\r\n'
          'RCPT TO:<x1abcd@xprs.chat>\r\nDATA\r\nFrom: a@example.org\r\n'
          'Content-Type: multipart/mixed; boundary="b"\r\n\r\n--b\r\n\r\nHi\r\n'
          '--b\r\nContent-Type: application/pdf\r\nContent-Disposition: '
          'attachment; filename="=?utf-8?B?${base64.encode(utf8.encode('отчёт €.pdf'))}?="'
          '\r\n\r\nPDF\r\n--b--\r\n.\r\n');
      expect(r, contains('250 2.0.0'));
      final eml = kept.entries.firstWhere((e) => e.key.endsWith('.eml')).value;
      final shared = XprsCrypto.ecdhShared(
          BigInt.from(7), Uint8List.fromList(HEX.decode(pub)))!;
      final b = BytesBuilder();
      expect(await emailCbcOpen(Stream.value(eml), shared, null, b.add), isTrue);
      expect(emailRead(b.takeBytes()).attachments.single.name, 'отчёт €.pdf');
    });

    test('one mail cannot hide a second behind lone line feeds', () async {
      final r = await talk(mail('From: a@example.org',
          body: 'Hi\n.\r\nMAIL FROM:<b@example.org>\r\n'));
      expect(r, contains('550 5.5.2'));
      expect(handed, isEmpty);
    });

    test('guessing callsigns stops being answered', () async {
      final asks = StringBuffer('EHLO c\r\n');
      var refused = false;
      for (var round = 0; round < 15 && !refused; round++) {
        final b = StringBuffer(asks)..write('MAIL FROM:<a@example.org>\r\n');
        for (var i = 0; i < 10; i++) {
          b.write('RCPT TO:<x1g$round$i@xprs.chat>\r\n');
        }
        refused = (await talk('$b')).contains('452 4.7.1');
      }
      expect(refused, isTrue);
    });
  });
}
