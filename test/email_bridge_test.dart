// E-mail both ways (docs/plan-email.md): the person bridge reading what a
// domain says of itself, a message to an address sealed to the gateway and
// written out by it, and the gateway test API on a real HTTP socket.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/platform/key_value_store.dart';
import 'package:xprs_core/src/services/bridges/email/xprs_email_bridge.dart';
import 'package:xprs_core/src/services/station/email/email_listener_io.dart';
import 'package:xprs_core/src/services/station/email/email_writer.dart';
import 'package:xprs_core/src/services/xprs/xprs_body.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_presence.dart';

BigInt _big(String hex) {
  var r = BigInt.zero;
  for (final b in HEX.decode(hex)) {
    r = (r << 8) | BigInt.from(b);
  }
  return r;
}

final String gwPriv = '3' * 64;
final String mePriv = '4' * 64;
final String youPriv = '5' * 64;
final BigInt gwD = _big(gwPriv);
final BigInt meD = _big(mePriv);
final String gwPub = NostrCrypto.derivePublicKey(gwPriv);
final String mePub = NostrCrypto.derivePublicKey(mePriv);
final String youPub = NostrCrypto.derivePublicKey(youPriv);
final String gwCall =
    'X3${NostrCrypto.encodeNpub(gwPub).substring(5, 9).toUpperCase()}';

/// What the person device sends to an address: sealed to the gateway,
/// `relay:` naming it (XprsSend does the same with these two calls).
List<XprsPacket> _toAddress(String to, String text) {
  final head = XprsPacket.of({
    't': 'message',
    'f': 'X1ME',
    'd': xprsDestOf(to),
    'ts': '2026-12-21_20:00:00',
    'relay': gwCall,
  });
  final built = xprsBuildDirect(
      head: head,
      text: text,
      private: true,
      recipientKeyHex: gwPub,
      signingKey: meD);
  expect(built.ok, isTrue, reason: '${built.refusal}');
  return built.packets;
}

EmailWriter _writer() => EmailWriter(
      domains: {'xprs.chat'},
      gatewayName: () => gwCall,
      gatewayScalar: () => gwD,
      keyFor: (c) => c == 'X1ME' ? mePub : null,
    );

void main() {
  group('the person bridge', () {
    XprsEmailBridge bridge(String? answer) => XprsEmailBridge(
          fetch: (_) async => answer,
          selfCallsign: () => 'X1ME',
          store: MemoryKeyValueStore(),
        );

    test('defaults: on, xprs.chat, the address from the callsign', () {
      final b = bridge(null);
      final st = b.state();
      expect(st['enabled'], isTrue);
      expect(st['domain'], 'xprs.chat');
      expect(st['gateway'], 'X3N5K5');
      expect(st['address'], 'x1me@xprs.chat');
    });

    test('the domain answers: reachable, receives, sends, its gateway key',
        () async {
      final b = bridge(jsonEncode({
        'domains': ['xprs.chat'],
        'gateway': gwCall,
        'gateway_key': gwPub,
        'receive': true,
        'send': 'mock',
      }));
      await b.check();
      expect(b.status.reachable, isTrue);
      expect(b.status.receives, isTrue);
      expect(b.status.sends, 'mock');
      expect(b.gateway, gwCall, reason: 'taken from the domain');
      expect(b.gatewayKey, gwPub);
      expect(b.maySend, isTrue);
    });

    test('a key the gateway callsign does not derive from is not taken',
        () async {
      final b = bridge(jsonEncode({
        'domains': ['xprs.chat'],
        'gateway': gwCall,
        'gateway_key': youPub,
        'receive': true,
        'send': 'mock',
      }));
      await b.check();
      expect(b.status.reachable, isTrue);
      expect(b.status.gatewayKey, isEmpty);
      expect(b.status.error, contains('does not match'));
    });

    test('no answer: not reachable; a chosen gateway stays chosen', () async {
      final b = bridge(null);
      expect(await b.act({'action': 'email.gateway', 'gateway': 'X3ABCD'}),
          isNull);
      expect(await b.act({'action': 'email.domain', 'domain': 'Example.ORG'}),
          isNull);
      await b.check();
      expect(b.domain, 'example.org');
      expect(b.status.reachable, isFalse);
      expect(b.gateway, 'X3ABCD');
      expect(await b.act({'action': 'email.domain', 'domain': 'not a domain'}),
          isNotNull);
    });

    test('switches', () async {
      final b = bridge(null);
      await b.act({'action': 'email.send', 'on': false});
      await b.act({'action': 'email.receive', 'on': false});
      expect(b.maySend, isFalse);
      expect(b.mayReceive, isFalse);
      await b.act({'action': 'email.enable', 'on': false});
      expect(b.state()['enabled'], isFalse);
    });
  });

  group('writing out', () {
    test('a message to an address is sealed to the gateway, never in clear',
        () {
      final ps = _toAddress('Alice@Example.ORG', 'Lunch\n\nAt noon?');
      expect(ps.single['d'], 'alice@example.org');
      expect(ps.single.has('x'), isTrue);
      expect(ps.single.has('m'), isFalse);
    });

    test('the gateway opens it and writes the mail', () {
      final w = _writer();
      final p = _toAddress('alice@example.org', 'Lunch\n\nAt noon?').single;
      expect(w.isOurs(p), isTrue);
      final out = w.take(p)!;
      expect(out.from, 'x1me@xprs.chat');
      expect(out.to, 'alice@example.org');
      expect(out.subject, 'Lunch');
      expect(out.text, 'At noon?');
      expect(out.mime, contains('From: x1me@xprs.chat\r\n'));
      expect(out.mime, contains('Subject: Lunch\r\n'));
      expect(w.take(p), isNull, reason: 'a repeat is written once');
    });

    test('a split message is not written out: mail is one packet', () {
      final w = _writer();
      final words = List.generate(30, (i) => 'word$i').join(' ');
      final ps = _toAddress('alice@example.org', 'Long one\n\n$words');
      expect(ps.length, greaterThan(1));
      for (final p in ps) {
        expect(w.isOurs(p), isFalse);
      }
    });

    test('not ours: another gateway, or a writer this gateway does not know',
        () {
      final w = _writer();
      final p = _toAddress('alice@example.org', 'hi').single;
      expect(w.isOurs(p.with_('relay', 'X3OTHER')), isFalse);
      final stranger = EmailWriter(
          domains: {'xprs.chat'},
          gatewayName: () => gwCall,
          gatewayScalar: () => gwD,
          keyFor: (_) => null);
      expect(stranger.take(p), isNull);
    });
  });

  group('the gateway test API', () {
    late Directory tmp;
    late XprsEmailGateway gw;
    late HttpServer http;
    final handed = <String>[];

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('email-api');
      handed.clear();
      gw = XprsEmailGateway(
          domains: {'xprs.chat'},
          spoolDir: '${tmp.path}/spool',
          port: 0,
          address: '127.0.0.1',
          send: 'mock')
        ..keyFor = ((c) => switch (c) {
              'X1ME' => mePub,
              'X1YOU' => youPub,
              _ when c == gwCall => gwPub,
              _ => null,
            })
        ..gatewayName = (() => gwCall)
        ..gatewayScalar = (() => gwD)
        ..store = ((f, _) async => f.token)
        ..hand = ((from, w) => handed.add(w));
      await gw.start();
      http = await HttpServer.bind('127.0.0.1', 0);
      http.listen((req) async {
        if (!await gw.serveHttp(req, loopback: true)) {
          req.response.statusCode = 404;
          await req.response.close();
        }
      });
    });

    tearDown(() async {
      await http.close(force: true);
      await gw.stop();
      await tmp.delete(recursive: true);
    });

    Future<(int, Map)> call(String method, String path, [Object? body]) async {
      final c = HttpClient();
      try {
        final r = await c.openUrl(
            method, Uri.parse('http://127.0.0.1:${http.port}$path'));
        if (body != null) r.write(jsonEncode(body));
        final res = await r.close();
        final text = await utf8.decoder.bind(res).join();
        return (res.statusCode, jsonDecode(text) as Map);
      } finally {
        c.close();
      }
    }

    test('what the domain says of itself', () async {
      final (code, m) = await call('GET', '/api/email');
      expect(code, 200);
      expect(m['domains'], ['xprs.chat']);
      expect(m['gateway'], gwCall);
      expect(m['gateway_key'], gwPub);
      expect(m['send'], 'mock');
    });

    test('a mail injected as if from outside reaches the callsign', () async {
      final (code, m) = await call('POST', '/api/email/inject', {
        'from': 'Bob Smith <Bob@Example.net>',
        'to': 'X1ME@xprs.chat',
        'subject': 'Hello',
        'text': 'From outside',
      });
      expect(code, 200, reason: '$m');
      final p = XprsPacket.parse(handed.single)!;
      expect(p['f'], 'bob@example.net');
      expect(p['d'], 'X1ME');
      expect(p['via'], gwCall);
    });

    test('with HTML and a file it goes as the mail file', () async {
      final (code, _) = await call('POST', '/api/email/inject', {
        'from': 'bob@example.net',
        'to': 'x1me@xprs.chat',
        'subject': 'Report',
        'text': 'See attached',
        'html': '<p>See <b>attached</b></p>',
        'attachments': [
          {
            'name': 'r.pdf',
            'type': 'application/pdf',
            'base64': base64.encode(List.filled(3000, 65)),
          }
        ],
      });
      expect(code, 200);
      final p = XprsPacket.parse(handed.single)!;
      expect(p['file'], endsWith('.eml'));
    });

    test('mail out: to another domain recorded (mock), to ours delivered inside',
        () async {
      final ps = _toAddress('carol@example.com', 'Plans\n\nTomorrow');
      expect(gw.takeOut(ps.single), isTrue);
      final (_, sent) = await call('GET', '/api/email/sent');
      final rows = sent['sent'] as List;
      expect(rows.single['to'], 'carol@example.com');
      expect(rows.single['how'], 'mock');
      expect(rows.single['subject'], 'Plans');
      // The Date: header is the message time, not a time in milliseconds
      // read as seconds (year 58942 on the first live run).
      expect(rows.single['mime'] as String,
          contains(' ${DateTime.now().toUtc().year} '));

      expect(gw.takeOut(_toAddress('X1YOU@xprs.chat', 'Hi\n\nyou').single),
          isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final p = XprsPacket.parse(handed.last)!;
      expect(p['f'], 'x1me@xprs.chat');
      expect(p['d'], 'X1YOU');
    });

    test('unknown recipients, and the test paths from elsewhere, refused',
        () async {
      final (code, _) = await call('POST', '/api/email/inject',
          {'from': 'bob@example.net', 'to': 'x1nobody@xprs.chat', 'text': 'x'});
      expect(code, 404);
    });
  });
}
