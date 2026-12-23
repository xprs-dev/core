// E-mail both ways (docs/plan-email.md): the person bridge reading what a
// domain says of itself, a message to an address sealed to the gateway and
// written out by it, and the gateway test API on a real HTTP socket.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/platform/key_value_store.dart';
import 'package:xprs_core/src/services/bridges/email/xprs_email_bridge.dart';
import 'package:xprs_core/src/services/bridges/email/xprs_email_out.dart';
import 'package:xprs_core/src/services/bridges/email/xprs_email_sender.dart';
import 'package:xprs_core/src/services/media/media_fetch.dart';
import 'package:xprs_core/src/services/station/email/email_listener_io.dart';
import 'package:xprs_core/src/services/station/email/email_outbound_io.dart';
import 'package:xprs_core/src/services/station/email/email_writer.dart';
import 'package:xprs_core/src/services/station/email/email_limits.dart';
import 'package:xprs_core/src/services/xprs/xprs_file_acl.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_ingest.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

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

class _Queue extends EmailOutbound {
  _Queue(this.got, String dir)
      : super(dir: dir, hostname: 'x', failed: (_, _) async {});
  final List<(String, String)> got;
  @override
  Future<bool> add(String path,
      {required String id,
      required String writer,
      required String from,
      required String to}) async {
    got.add((from, to));
    return true;
  }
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

    test('the gateway of a mail is the one whose key opens it', () {
      final b = bridge(null)
        ..gateway = gwCall
        ..status = EmailDomainStatus(gateway: gwCall, gatewayKey: gwPub);
      XprsPacket mail(String via, {String by = ''}) => XprsPacket.parse(
          't:message f:a@example.org d:X1ME ts:2026-12-22_17:53:00 '
          'x:${base64Url.encode(XprsCrypto.encryptFor(by.isEmpty ? gwD : _big(by), Uint8List.fromList(HEX.decode(mePub)), utf8.encode('Hi'))!).replaceAll('=', '')} '
          'via:$via')!;
      // Carried by an archive, which wrote its own name and not the gateway.
      expect(b.gatewayFor(mail('X3KEPT'), ownKey: meD), gwCall);
      expect(b.gatewayFor(mail('X3KEPT,$gwCall'), ownKey: meD), gwCall);
      expect(b.gatewayFor(mail(gwCall), ownKey: meD), gwCall);
      // Sealed by somebody else: not taken for ours.
      expect(b.gatewayFor(mail('X3OTHER', by: youPriv), ownKey: meD), 'X3OTHER');
    });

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

    test('mail out only where the gateway sends; inside its domain always',
        () async {
      String? answer(String send) => jsonEncode({
            'domains': ['xprs.chat'],
            'gateway': gwCall,
            'gateway_key': gwPub,
            'receive': true,
            'send': send,
          });
      var said = answer('off');
      final b = XprsEmailBridge(
          fetch: (_) async => said,
          selfCallsign: () => 'X1ME',
          store: MemoryKeyValueStore());
      await b.check();
      expect(b.maySendTo('x1you@xprs.chat'), isTrue, reason: 'inside XPRS');
      expect(b.maySendTo('alice@example.org'), isFalse,
          reason: 'the gateway would drop it');
      said = answer('mock');
      await b.check();
      expect(b.maySendTo('alice@example.org'), isTrue);
      said = null; // offline: what the domain said last still holds
      await b.check();
      expect(b.status.reachable, isFalse);
      expect(b.gatewayKey, gwPub);
      expect(b.maySendTo('alice@example.org'), isTrue);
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

  group('writing out: the mail stays on the device, the gateway fetches it',
      () {
    late Directory tmp;
    late XprsEmailGateway gw;
    final kept = <String, String>{}; // token -> path, what the device holds
    final handed = <String>[];
    final aired = <String>[];

    setUp(() async {
      aired.clear();
      tmp = await Directory.systemTemp.createTemp('email-out');
      kept.clear();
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
        ..kept = (() async => true)
        ..hand = ((from, w) => handed.add(w))
        ..air = aired.add
        // The writer's archive serving the files by hash.
        ..fetchFile = (ref, path, {required from, size, max}) async {
          expect(from, 'X1ME', reason: 'asked of the writer');
          final src = kept['file:${ref.sha256}.${ref.ext}'];
          if (src == null) return false;
          await File(src).copy(path);
          return true;
        };
    });

    tearDown(() async {
      await gw.stop();
      await tmp.delete(recursive: true);
    });

    /// What the phone does (XprsEmailSender): the mail written and sealed on
    /// a worker; the files it keeps; the one packet it sends.
    Future<XprsPacket> write(String to,
        {String from = 'x1me@xprs.chat',
        String subject = 'Lunch',
        String text = 'At noon?\nThe menu is attached.',
        List<int>? pdf}) async {
      final work = '${tmp.path}/out-${kept.length}';
      await Directory(work).create(recursive: true);
      final atts = <(String, String, String)>[];
      if (pdf != null) {
        await File('$work/menu').writeAsBytes(pdf);
        atts.add(('menu.pdf', 'application/pdf', '$work/menu'));
      }
      final made = await emailPrepareOut((
        workDir: work,
        self: 'X1ME',
        inReplyTo: '<M1@Example.org>',
        writer: meD,
        from: from,
        to: to,
        subject: subject,
        text: text,
        attachments: atts,
        domain: 'xprs.chat',
        gateway: gwCall,
        gatewayPubHex: gwPub,
        nowMs: DateTime.utc(2026, 12, 22, 9).millisecondsSinceEpoch,
      ));
      expect(made, isNotNull);
      for (final (path, ext, token) in made!.files) {
        final keep = '${tmp.path}/kept-${kept.length}.$ext';
        await File(path).copy(keep);
        kept[token] = keep;
      }
      return XprsPacket.parse(made.wire)!;
    }

    test('one signed packet names the sealed mail; no words in clear',
        () async {
      final big = 'A long mail. ' * 400; // far more than any packet holds
      final p = await write('Alice@Example.ORG'.toLowerCase(),
          text: big, pdf: List.generate(3000, (i) => i % 251));
      expect(p.type, 'message');
      expect(p['f'], 'X1ME');
      expect(p['d'], 'alice@example.org');
      expect(p['relay'], gwCall);
      expect(p['file'], endsWith('.eml'));
      expect(p['file'], isNot(startsWith('file:')), reason: 'XPRS.md 7.7');
      expect(int.parse(p['size']!), greaterThan(big.length));
      expect(p.has('x'), isTrue, reason: 'the subject, sealed');
      expect(p.has('zmid'), isFalse);
      expect(p.has('m'), isFalse);
      expect(p.has('via'), isFalse);
      expect(p.has('sig'), isTrue);
      expect(p.has('n'), isFalse, reason: 'never parts');
      expect(p.fits, isTrue);
      expect(kept.length, 2, reason: 'the mail and the attachment, apart');
      expect(kept.keys.where((k) => k.endsWith('.eml')).single,
          'file:${p['file']}');
    });

    test('the gateway fetches the mail and its attachment, and writes it out',
        () async {
      final pdf = List.generate(5000, (i) => (i * 7) % 256);
      final p = await write('alice@example.org', pdf: pdf);
      expect(gw.takeOut(p), isTrue);
      await gw.outDone();
      final out = gw.sent.single;
      expect(out.how, 'mock');
      expect(out.from, 'x1me@xprs.chat');
      expect(out.to, 'alice@example.org');
      expect(out.subject, 'Lunch');
      expect(out.text, 'At noon?\nThe menu is attached.');
      expect(out.mime, contains('Date: Tue, 22 Dec 2026 09:00:00 +0000'));
      expect(out.mime, contains('filename="menu.pdf"'));
      expect(out.mime, isNot(contains('x-xprs-file')),
          reason: 'the attachment is put back in the mail');
      expect(out.mime.replaceAll('\r\n', ''), contains(base64.encode(pdf)));
      expect(gw.takeOut(p), isTrue);
      await gw.outDone();
      expect(gw.sent.length, 1, reason: 'a repeat is written once');
    });

    test('sent under another name of the server: the writer kept, answers come',
        () async {
      await gw.stop();
      final queued = <(String, String)>[];
      final g = XprsEmailGateway(
          domains: {'xprs.chat'}, spoolDir: '${tmp.path}/spool2', port: 0,
          address: '127.0.0.1', send: 'on', sendAs: 'x3n5k5.xprs.dev')
        ..keyFor = gw.keyFor
        ..gatewayName = gw.gatewayName
        ..gatewayScalar = gw.gatewayScalar
        ..fetchFile = gw.fetchFile
        ..air = aired.add
        ..outbound = _Queue(queued, '${tmp.path}/q');
      await g.start();
      expect(g.domains, {'xprs.chat', 'x3n5k5.xprs.dev'});
      g.takeOut(await write('alice@example.org'));
      await g.outDone();
      expect(queued, [('x1me@x3n5k5.xprs.dev', 'alice@example.org')]);
      await g.stop();
    });

    test('files are asked of the writer, not of their archives', () async {
      final acl = XprsFileAcl.instance..init('${tmp.path}/acl.zx');
      MediaFetch.instance.archiversOf =
          (_) => (first: ['X3ARCH'], last: const <String>[]);
      addTearDown(() {
        MediaFetch.instance.archiversOf = null;
        acl.close();
      });
      final asked = <MediaRef>[];
      final real = gw.fetchFile;
      gw.fetchFile = (ref, path, {required from, size, max}) {
        asked.add(ref);
        expect(MediaFetch.instance.senderArchivers(ref, from).first, isEmpty);
        return real(ref, path, from: from, size: size, max: max);
      };
      gw.takeOut(await write('alice@example.org', pdf: List.filled(50000, 7)));
      await gw.outDone();
      expect(asked.length, 2);
      expect(gw.sent.length, 1);
      expect(acl.isOpen(asked.last.sha256Hex), isFalse);
      expect(acl.authorized(asked.last.sha256Hex, 'X1OTHER'), isFalse);
    });

    test('to a person of this domain: delivered inside XPRS', () async {
      final p = await write('x1you@xprs.chat');
      gw.takeOut(p);
      await gw.outDone();
      expect(gw.sent.single.how, 'inside');
      final w = XprsPacket.parse(handed.single)!;
      expect(w['f'], 'x1me@xprs.chat');
      expect(w['d'], 'X1YOU');
    });

    test('refused: a From that is not the writer, a writer it does not know',
        () async {
      final forged = await write('alice@example.org', from: 'x1boss@xprs.chat');
      gw.takeOut(forged);
      await gw.outDone();
      expect(gw.sent, isEmpty);

      final p = await write('alice@example.org', subject: 'Other');
      final w = EmailWriter(
          domains: {'xprs.chat'},
          gatewayName: () => gwCall,
          gatewayScalar: () => gwD,
          keyFor: (_) => null);
      expect(w.isOurs(p), isTrue);
      expect(w.notice(p), isNull);
      expect(_writer().isOurs(p.with_('relay', 'X3OTHER')), isFalse);
    });

    test('each mail written out is confirmed, once, also after a restart',
        () async {
      final p = await write('alice@example.org');
      gw.takeOut(p);
      await gw.outDone();
      final r = XprsPacket.parse(aired.single)!;
      expect(r.type, 'receipt');
      expect(r['s'], 'ack');
      expect(r['f'], gwCall);
      expect(r['d'], 'X1ME');
      expect(r['r'], xprsIdentifier(p));
      expect(r.has('sig'), isTrue);
      gw.takeOut(p); // at once: not confirmed over and over
      expect(aired.length, 1);

      final again = XprsEmailGateway(
          domains: {'xprs.chat'}, spoolDir: '${tmp.path}/spool', port: 0,
          address: '127.0.0.1', send: 'mock')
        ..keyFor = gw.keyFor
        ..gatewayName = (() => gwCall)
        ..gatewayScalar = (() => gwD)
        ..air = aired.add;
      await gw.stop();
      await again.start();
      expect(again.takeOut(p), isTrue);
      await again.outDone();
      expect(again.sent, isEmpty, reason: 'never written twice');
      expect(aired.length, 2, reason: 'the writer had not heard');
      await again.stop();
    });

    test('over the limit: not sent, confirmed, and the writer is told why',
        () async {
      for (var i = 0; i <= EmailLimits.newHour.max; i++) {
        gw.takeOut(await write('alice@example.org', subject: 'Mail $i'));
        await gw.outDone();
      }
      expect(gw.sent.length, EmailLimits.newHour.max);
      expect(aired.length, EmailLimits.newHour.max + 1);
      final told = XprsPacket.parse(handed.single)!;
      expect(told['f'], 'mailer-daemon@xprs.chat');
      expect(told['d'], 'X1ME');
    });

    test('a phone that does not answer holds up nobody else, and its mail goes '
        'when it does', () async {
      final slow = await write('alice@example.org', subject: 'Slow');
      final second = await write('alice@example.org', subject: 'Second');
      final gate = Completer<void>();
      final real = gw.fetchFile;
      gw
        ..fetchWait = const Duration(milliseconds: 200)
        ..fetchFile = (ref, path, {required from, size, max}) async {
          if (slow['file']!.startsWith(ref.sha256)) await gate.future;
          return real(ref, path, from: from, size: size, max: max);
        };
      gw.takeOut(slow);
      gw.takeOut(second);
      await gw.outDone();
      await gw.outDone();
      expect([for (final o in gw.sent) o.subject], ['Second']);
      gate.complete();
      // Real files: the late copy fails, then the whole is fetched again.
      for (var i = 0; i < 100 && gw.sent.length < 2; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect([for (final o in gw.sent) o.subject], ['Second', 'Slow'],
          reason: 'late, not lost');
    });

    test('an ask that is lost is made again; the mail goes once', () async {
      gw.fetchAgain = List.filled(4, const Duration(milliseconds: 20));
      var asks = 0;
      final real = gw.fetchFile;
      gw.fetchFile = (ref, path, {required from, size, max}) async =>
          ++asks > 3 && await real(ref, path, from: from, size: size, max: max);
      final p = await write('alice@example.org');
      gw.takeOut(p);
      for (var i = 0; i < 100 && gw.sent.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(gw.sent.length, 1);
      expect(asks, 4);
      gw.takeOut(p);
      await gw.outDone();
      expect(gw.sent.length, 1);
    });

    test('files nobody has: the writer is not listened to for a while',
        () async {
      gw.fetchAgain = const [];
      for (var i = 0; i < EmailLimits.outFailed.max + 5; i++) {
        final p = await write('alice@example.org', subject: 'None $i');
        kept.clear();
        gw.takeOut(p);
        await gw.outDone();
      }
      expect(gw.limits.mayFetch('X1ME'), isFalse);
      expect(gw.limits.mayFetch('X1YOU'), isTrue);
    });

    test('a mail that claims to be small and is not is not put together',
        () async {
      gw = XprsEmailGateway(
          domains: {'xprs.chat'}, spoolDir: '${tmp.path}/spool3', port: 0,
          address: '127.0.0.1', send: 'mock', maxBytes: 6000)
        ..keyFor = gw.keyFor
        ..gatewayName = gw.gatewayName
        ..gatewayScalar = gw.gatewayScalar
        ..air = aired.add
        ..fetchFile = gw.fetchFile;
      gw.takeOut(await write('alice@example.org',
          pdf: List.generate(9000, (i) => i % 256)));
      await gw.outDone();
      expect(gw.sent, isEmpty);
    });

    test('a mail the writer no longer holds is tried again when it comes again',
        () async {
      final p = await write('alice@example.org');
      final saved = Map.of(kept);
      kept.clear();
      gw.takeOut(p);
      await gw.outDone();
      expect(gw.sent, isEmpty);
      kept.addAll(saved);
      gw.takeOut(p);
      await gw.outDone();
      expect(gw.sent.length, 1);
    });
  });

  test('a mail heard repeated: its gateway may still fetch it, others not',
      () async {
    final dir = await Directory.systemTemp.createTemp('email-acl');
    final acl = XprsFileAcl.instance..init('${dir.path}/acl.zx');
    final sha = 'A' * 43;
    final hex = '00' * 32;
    XprsPacket p(String to) => XprsPacket.of({
          't': 'message', 'f': 'X1ME', 'd': to, 'ts': '2026-12-22_12:37:00',
          'file': '$sha.eml', 'size': '464', 'relay': gwCall});
    acl.bindFromMessage(p('max@example.org'), selfCallsign: 'X1ME');
    expect(acl.isOpen(hex), isFalse);
    expect(acl.authorized(hex, gwCall), isTrue);
    expect(acl.authorized(hex, 'X1ME'), isTrue);
    expect(acl.authorized(hex, 'X3OTHER'), isFalse);
    // A hyphen is part of an address, not of a callsign.
    for (final to in ['john-doe@example.org', 'maria.silva-costa@example.org']) {
      acl.bindFromMessage(p(to), selfCallsign: 'X1ME');
      expect(acl.isOpen(hex), isFalse, reason: to);
      expect(acl.authorized(hex, gwCall), isTrue, reason: to);
    }
    // Between two people `relay:` is a path, not somebody it is meant for.
    acl.bindFromMessage(p('X1YOU'), selfCallsign: 'X1ME');
    expect(acl.authorized(hex, gwCall), isFalse);
    acl.close();
    await dir.delete(recursive: true);
  });

  test('the device keeps a mail until its gateway confirms it', () async {
    final store = MemoryKeyValueStore();
    final again = <(String, String)>[];
    var now = 1000;
    final s = XprsEmailSender.instance
      ..kv = (() => store)
      ..nowMs = (() => now)
      ..handAgain = (gw, w) async {
        again.add((gw, w));
        return true;
      };
    String wire(String n) =>
        't:message f:X1ME d:$n@example.org ts:2026-12-22_10:00:00 relay:$gwCall m:hi';
    await s.keepWaiting(wire('a'), gwCall);
    await s.keepWaiting(wire('b'), gwCall, as: 'idb');
    expect(await s.resend(), 2);
    expect(again, [(gwCall, wire('a')), (gwCall, wire('b'))]);
    final a = xprsIdentifier(XprsPacket.parse(wire('a'))!);
    s.confirm(a, 'X3EVIL'); // signed, but not by who has the mail
    expect(await s.resend(), 2);
    s.confirm(a, gwCall);
    await pumpEventQueue();
    again.clear();
    expect(await s.resend(), 1);
    expect(again.single.$2, wire('b'));
    now += XprsEmailSender.waitingMaxAge.inMilliseconds + 1;
    expect(await s.resend(), 0);
    expect(store.getString('email.out.waiting'), isNull);
    expect(s.unsent.single['why'], contains('did not collect'));
    s.clearUnsent();
    await pumpEventQueue();
    expect(s.unsent, isEmpty);
  });

  test('the writer can ask where each mail stands, and is told when it is out',
      () async {
    final store = MemoryKeyValueStore();
    final s = XprsEmailSender.instance
      ..kv = (() => store)
      ..nowMs = (() => 5000)
      ..reaches = ((_) => false)
      ..handAgain = (gw, w) async => true;
    final wire =
        't:message f:X1ME d:c@example.org ts:2026-12-23_10:00:00 relay:$gwCall m:hi';
    await s.keepWaiting(wire, gwCall, as: 'mine');
    expect(s.standing()['waiting'], ['mine']);
    expect(s.standing()['near'], isFalse);
    expect(s.standing()['sent'], isEmpty);
    s.confirm(xprsIdentifier(XprsPacket.parse(wire)!), gwCall);
    await pumpEventQueue();
    expect(s.standing()['waiting'], isEmpty);
    expect(s.standing()['sent'], [
      {'id': 'mine', 'ms': 5000}
    ]);
    s.clearSent();
    await pumpEventQueue();
    expect(s.standing()['sent'], isEmpty);
    s.confirm('nothing', gwCall);
  });

  test('an unconfirmed mail is handed over again after a pause, then not',
      () async {
    final store = MemoryKeyValueStore();
    final again = <String>[];
    final s = XprsEmailSender.instance
      ..kv = (() => store)
      ..nowMs = (() => DateTime.now().millisecondsSinceEpoch)
      ..againAfter = const [Duration(milliseconds: 30)]
      ..handAgain = (gw, w) async {
        again.add(w);
        return true;
      };
    final wire = 't:message f:X1ME d:c@example.org ts:2026-12-23_03:00:00 '
        'relay:$gwCall m:hi';
    await s.keepWaiting(wire, gwCall);
    expect(again, isEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 130));
    expect(again.length, greaterThan(1), reason: 'while it waits');
    s.confirm(xprsIdentifier(XprsPacket.parse(wire)!), gwCall);
    await pumpEventQueue();
    final n = again.length;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(again.length, n, reason: 'nothing waits, nothing is armed');
  });

  test('a notice heard over the LAN reaches the gateway, as over a hub', () {
    final taken = <String>[];
    XprsIngest.onGatewayOut = (p) {
      taken.add(p['d'] ?? '');
      return true;
    };
    addTearDown(() => XprsIngest.onGatewayOut = null);
    XprsPacket to(String d) => XprsPacket.parse('t:message f:X1ME d:$d '
        'ts:2026-12-23_03:00:00 relay:$gwCall m:hi')!;
    XprsIngest.heard(to('c@example.org'), bearer: 'lan', selfCallsign: gwCall);
    XprsIngest.heard(to('X1YOU'), bearer: 'lan', selfCallsign: gwCall);
    expect(taken, ['c@example.org']);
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
        ..kept = (() async => true)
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

    test('unknown recipients, and the test paths from elsewhere, refused',
        () async {
      final (code, _) = await call('POST', '/api/email/inject',
          {'from': 'bob@example.net', 'to': 'x1nobody@xprs.chat', 'text': 'x'});
      expect(code, 404);
    });
  });
}
