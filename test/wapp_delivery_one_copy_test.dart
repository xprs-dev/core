// A room never shows a damaged copy of a message as a second one (Global,
// 2026-12-20): with the verified copy held, a copy of the same post (one
// author, one second) that does not verify is not handed to the wapps.
import 'dart:io';

import 'package:reticulum/reticulum.dart' show XprsCrypto;
import 'package:test/test.dart';
import 'package:xprs_core/src/services/events/wapp_event_broker.dart';
import 'package:xprs_core/src/services/receive/wapp_delivery.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';

void main() {
  late Directory dir;
  final a = XprsArchive.instance;
  final d = BigInt.parse(
      '3f2a9c1d7e5b4a6c8d0e1f2a3b4c5d6e7f8091a2b3c4d5e6f708192a3b4c5d6e',
      radix: 16);
  final pub = XprsCrypto.publicKeyXOnly(d);
  const head = 't:message f:X1QZ3N ts:2026-12-20_04:28:03';

  setUp(() {
    dir = Directory.systemTemp.createTempSync('xprs-one-copy');
    a.init('${dir.path}/a.zx');
    a.keyResolver = (c) => c == 'X1QZ3N' ? pub : null;
    WappEventBroker.instance.registerEngine('chat-test');
    WappEventBroker.instance.subscribe('chat-test', rxTopicFor('message'));
  });
  tearDown(() {
    WappEventBroker.instance.unregisterEngine('chat-test');
    WappDelivery.onPublish = null;
    a.keyResolver = null;
    a.close();
    dir.deleteSync(recursive: true);
  });

  test('a copy of a post held verified, with other words, is left out', () {
    final good = xprsSign(XprsPacket.parse('$head m:the whole message')!, d);
    a.admit(good, bearer: 'rns');
    a.flush();
    expect(a.holdsVerifiedPost('X1QZ3N', '2026-12-20_04:28:03'), isTrue);
    final got = <Map<String, dynamic>>[];
    WappDelivery.onPublish = (t, r) => got.add(r);
    final bad = XprsPacket.parse('$head m:the whole message sig:broken words')!;
    expect(WappDelivery.instance.deliverPacket(bad, bearer: 'ble', forUs: false), 0);
    expect(got, isEmpty);
    // Another second is another message, delivered as usual.
    final other = XprsPacket.parse('t:message f:X1QZ3N ts:2026-12-20_04:28:09 m:next')!;
    WappDelivery.instance.deliverPacket(other, bearer: 'ble', forUs: false);
    expect(got, hasLength(1));
  });

  test('the signed copy that comes later replaces the damaged one, and keeps others out', () {
    final got = <Map<String, dynamic>>[];
    WappDelivery.onPublish = (t, r) => got.add(r);
    const h = 't:message f:X1QZ3N ts:2026-12-20_07:00:00';
    final bad = XprsPacket.parse('$h m:the whole')!;
    final good = xprsSign(XprsPacket.parse('$h m:the whole message')!, d);
    WappDelivery.instance.deliverPacket(bad, bearer: 'ble', forUs: false);
    WappDelivery.instance.deliverPacket(good, bearer: 'rns', forUs: false);
    expect(got, hasLength(2));
    expect(got[0].containsKey('replaces'), isFalse);
    expect(got[1]['replaces'], got[0]['id']);
    // Not in the archive (nothing was admitted), and still one post.
    final third = XprsPacket.parse('$h m:the wh')!;
    expect(WappDelivery.instance.deliverPacket(third, bearer: 'ble', forUs: false), 0);
    // Said again over another bearer: the same message, replacing nothing.
    WappDelivery.instance.deliverPacket(good, bearer: 'lan', forUs: false);
    expect(got, hasLength(3));
    expect(got[2].containsKey('replaces'), isFalse);
  });

  test('asked on the reading thread: a damaged copy stays out, a new message comes', () async {
    final good = xprsSign(XprsPacket.parse('$head m:the whole message')!, d);
    a.admit(good, bearer: 'rns');
    a.flush();
    a.offThreadWrites = true;
    addTearDown(() => a.offThreadWrites = false);
    final got = <Map<String, dynamic>>[];
    WappDelivery.onPublish = (t, r) => got.add(r);
    final left = WappDelivery.damagedCopies;
    Future<void> until(bool Function() done) async {
      for (var i = 0; i < 200 && !done(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
    }

    // In one piece, and joined from two parts.
    WappDelivery.instance.deliverPacket(XprsPacket.parse('$head m:the whole')!,
        bearer: 'ble', forUs: false);
    for (final part in ['n:1/2 m:the whole', 'n:2/2 m:mess']) {
      WappDelivery.instance.deliverPacket(XprsPacket.parse('$head $part')!,
          bearer: 'ble', forUs: false);
    }
    await until(() => WappDelivery.damagedCopies == left + 2);
    expect(WappDelivery.damagedCopies, left + 2);
    expect(got, isEmpty);
    const next = 't:message f:X1QZ3N ts:2026-12-20_04:28:09';
    for (final part in ['n:1/2 m:something', 'n:2/2 m:else']) {
      WappDelivery.instance.deliverPacket(XprsPacket.parse('$next $part')!,
          bearer: 'ble', forUs: false);
    }
    await until(() => got.isNotEmpty);
    expect(got, hasLength(1));
    expect((got.single['packet'] as Map)['m'], 'something else');
  });

  test('what the parts make is kept where the parts were, and shown either way', () {
    final got = <Map<String, dynamic>>[];
    WappDelivery.onPublish = (t, r) => got.add(r);
    List<String> held(String ts) => [
          for (final r in a.query(types: const ['message'], from: 'X1QZ3N', limit: 20))
            if ('${r['wire']}'.contains(ts)) '${r['wire']}'
        ];
    void hear(String ts, {required bool kept}) {
      final h = 't:message f:X1QZ3N ts:$ts';
      final whole = xprsSign(XprsPacket.parse('$h m:one and two')!, d);
      for (final p in [
        XprsPacket.parse('$h n:1/2 m:one')!,
        XprsPacket.parse('$h n:2/2 sig:${whole['sig']} m:and two')!,
      ]) {
        // The receive door (XprsIngest) files it, or lets it go by.
        if (kept) a.admit(p, bearer: 'rns');
        WappDelivery.instance.deliverPacket(p, bearer: 'rns', forUs: false);
      }
      a.flush();
    }

    hear('2026-12-20_05:00:00', kept: false);
    expect(got, hasLength(1));
    expect(held('05:00:00'), isEmpty, reason: 'a station that keeps no rooms');
    hear('2026-12-20_06:00:00', kept: true);
    expect(got, hasLength(2));
    expect(held('06:00:00'), hasLength(3), reason: 'the parts, and what they make');
  });
}
