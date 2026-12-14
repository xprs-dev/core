import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/mqtt/meshtastic_inbox.dart';
import 'package:xprs_core/src/services/mqtt/xprs_mqtt_listener_io.dart';

Uint8List _b(String s) => Uint8List.fromList(utf8.encode(s));

void main() {
  test('the inbox node is derived like a callsign node', () {
    // Same rule as mt_node_of_call; the firmware's host test pins the value.
    expect(kXprsInboxNode, 0x36e28c32);
    expect(kXprsInboxNode, isNot(kMtBroadcast));
  });

  test('the cipher matches Meshtastic: decrypt(encrypt(x)) and a known vector',
      () {
    final plain = _b('t:message f:X1ABCD d:X1EFGH m:hello over the broker');
    final enc = MeshtasticInbox.ctr(kMtDefaultKey, 0x8b56a6d0, 0x1234abcd, plain);
    // Python's `cryptography` AES-CTR with the same nonce (id u64 LE,
    // from u32 LE, four zeros), 2026-12-14.
    expect(
        enc,
        Uint8List.fromList(List.generate(
            51,
            (i) => int.parse(
                '23f2c2337be5c76f5e14adb39ef2f8703bfeb1c7d539fc073aadf9cd0424907e5e6c1d80879995c19b8cd181e793df8b25e9c3'
                    .substring(i * 2, i * 2 + 2),
                radix: 16))));
    expect(
        MeshtasticInbox.ctr(kMtDefaultKey, 0x8b56a6d0, 0x1234abcd, enc), plain);
  });

  group('MeshtasticInbox.read', () {
    final inbox = MeshtasticInbox();
    final wire = _b('t:message f:X1ABCD d:X1EFGH m:hi');

    test('a decoded envelope to the inbox is a hit', () {
      final hit = inbox.read(MeshtasticInbox.envelope(
          wire: wire, from: 0x8b56a6d0, id: 7, gateway: '!aabbccdd'))!;
      expect(hit.wire, wire);
      expect(hit.gateway, '!aabbccdd');
      expect(hit.channel, 'LongFast');
      expect(hit.okToMqtt, isTrue);
    });

    test('an encrypted envelope (gateway encryption on) is decrypted', () {
      final hit = inbox.read(MeshtasticInbox.envelope(
          wire: wire, from: 0x8b56a6d0, id: 8, encrypted: true))!;
      expect(hit.wire, wire);
    });

    test('anything not addressed to the inbox is not read', () {
      expect(
          inbox.read(MeshtasticInbox.envelope(
              wire: wire, from: 1234, id: 9, to: kMtBroadcast)),
          isNull);
      expect(inbox.last, InboxVerdict.notForUs);
    });

    test('a non-text port to the inbox is refused', () {
      expect(
          inbox.read(
              MeshtasticInbox.envelope(wire: wire, from: 1234, id: 10, port: 3)),
          isNull);
      expect(inbox.last, InboxVerdict.notText);
    });

    test('garbage does not throw', () {
      expect(inbox.read(Uint8List.fromList([0xff, 0xff, 0x01, 0x02])), isNull);
      expect(inbox.read(Uint8List(0)), isNull);
    });
  });

  group('XprsMqttListener.take', () {
    final l = XprsMqttListener.instance;
    final got = <String>[];
    setUp(() {
      l.debugReset();
      got.clear();
      l.deliver = (from, w) => got.add('$from ${utf8.decode(w)}');
    });

    test('one packet from three gateways is delivered once', () {
      final wire = _b('t:message f:X1ABCD d:X1EFGH m:hi');
      for (final gw in ['!00000001', '!00000002', '!00000003']) {
        l.take(MeshtasticInbox.envelope(
            wire: wire, from: 0x8b56a6d0, id: 42, gateway: gw));
      }
      expect(got, ['mqtt:!00000001 t:message f:X1ABCD d:X1EFGH m:hi']);
      expect(l.injected, 1);
      expect(l.duplicates, 2);
      expect(l.gateways.length, 3);
    });

    test('the Regional and Local rooms never cross', () {
      for (final s in ['regional', 'local']) {
        l.take(MeshtasticInbox.envelope(
            wire: _b('t:message f:X1ABCD scope:$s m:hi'),
            from: 5,
            id: s.length));
      }
      expect(got, isEmpty);
      expect(l.scopeRefused, 2);
    });

    test('text that is not an XPRS wire is counted, not delivered', () {
      l.take(MeshtasticInbox.envelope(wire: _b('hello'), from: 5, id: 99));
      expect(got, isEmpty);
      expect(l.notXprs, 1);
    });

    test('other traffic is only counted as seen', () {
      l.take(MeshtasticInbox.envelope(
          wire: _b('t:message f:X1ABCD m:hi'), from: 5, id: 1, to: 0x1234));
      expect(l.envelopes, 1);
      expect(l.forInbox, 0);
      expect(got, isEmpty);
    });
  });

  test('topics cover the region root with and without a country level', () {
    expect(XprsMqttListener.topicsFor(['EU_868']), [
      'msh/EU_868/2/e/LongFast/+',
      'msh/EU_868/+/2/e/LongFast/+',
    ]);
  });
}
