import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/mqtt/meshtastic_inbox.dart';
import 'package:xprs_core/src/services/mqtt/xprs_mqtt_listener_io.dart';
import 'package:xprs_core/src/services/mqtt/xprs_mqtt_uplink.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

XprsPacket _p(String w) => XprsPacket.parse(w)!;

const _msg = 't:message f:X1K5W4 d:X1WATT ts:2026-12-14_17:13:07 '
    'sig:abcdefghij m:MQTT bridge test';

void main() {
  test('nodes and the channel hash are the firmware\'s', () {
    expect(mtNodeOfCall('X1K5W4'), 0xc8b09e82);
    expect(mtNodeOfCall('x1k5w4-7'), 0xc8b09e82);
    expect(mtNodeOfCall('X3N5K5'), 0x653cea00);
    expect(kLongFastHash, 8); // test_mt_host.c: LongFast is channel 8
  });

  group('XprsMqttUplink', () {
    test('a signed global message goes up as a stock gateway would send it',
        () {
      final up = XprsMqttUplink(gatewayCall: 'X3N5K5');
      expect(up.gatewayId, '!653cea00');
      final env = up.take(_p(_msg), _msg)!;
      final hit = MeshtasticInbox().read(env)!;
      expect(utf8.decode(hit.wire), _msg);
      expect(hit.gateway, '!653cea00');
      expect(hit.from, 0xc8b09e82);
      expect(hit.okToMqtt, isTrue);
      expect(up.sent, 1);
    });

    test('once per packet, whichever relay it came through', () {
      final up = XprsMqttUplink(gatewayCall: 'X3N5K5');
      expect(up.take(_p(_msg), _msg), isNotNull);
      final relayed = _msg.replaceFirst(' m:', ' via:X3SEP2 m:');
      expect(up.take(_p(relayed), relayed), isNull);
      expect(up.last, UplinkVerdict.seen);
    });

    test('Local, Regional and country scopes stay off the internet', () {
      final up = XprsMqttUplink(gatewayCall: 'X3N5K5');
      for (final s in ['local', 'regional', 'DE']) {
        final w = _msg.replaceFirst(' m:', ' scope:$s m:');
        expect(up.take(_p(w), w), isNull, reason: s);
        expect(up.last, UplinkVerdict.scope);
      }
      final g = _msg.replaceFirst(' m:', ' scope:global m:');
      expect(up.take(_p(g), g), isNotNull);
    });

    test('presence, unsigned and Meshtastic packets never go up', () {
      final up = XprsMqttUplink(gatewayCall: 'X3N5K5');
      const obs = 't:observation f:X3SEP2 hears:X1K5W4 sig:abcdefghij';
      expect(up.take(_p(obs), obs), isNull);
      expect(up.last, UplinkVerdict.notForUplink);
      const unsigned = 't:message f:X1K5W4 d:X1WATT m:hi';
      expect(up.take(_p(unsigned), unsigned), isNull);
      const mt = 't:message f:MTA1B2C3D4 d:X1WATT sig:abcdefghij m:hi';
      expect(up.take(_p(mt), mt), isNull);
      expect(up.last, UplinkVerdict.fromMeshtastic);
      const z = 't:message f:X1K5W4 d:X1WATT zmid:a1b2 sig:abcdefghij m:hi';
      expect(up.take(_p(z), z), isNull);
      expect(up.last, UplinkVerdict.fromMeshtastic);
    });

    test('too long for one frame is not cut', () {
      final up = XprsMqttUplink(gatewayCall: 'X3N5K5');
      final w = _msg.replaceFirst('m:MQTT', 'm:${'x' * 200}');
      expect(up.take(_p(w), w), isNull);
      expect(up.last, UplinkVerdict.tooBig);
    });

    test('at most perHour an hour, and the next hour starts again', () {
      var now = 1000000;
      final up = XprsMqttUplink(
          gatewayCall: 'X3N5K5', perHour: 2, nowMs: () => now);
      String w(int i) => _msg.replaceFirst('test', 'test $i');
      expect(up.take(_p(w(1)), w(1)), isNotNull);
      expect(up.take(_p(w(2)), w(2)), isNotNull);
      expect(up.take(_p(w(3)), w(3)), isNull);
      expect(up.last, UplinkVerdict.capped);
      now += 3600 * 1000;
      expect(up.take(_p(w(3)), w(3)), isNotNull);
      expect(up.capped, 1);
    });
  });

  test('the listener does not take its own uploads in again', () {
    final l = XprsMqttListener.instance..debugReset();
    final got = <Uint8List>[];
    l.deliver = (from, wire) => got.add(wire);
    l.uplink = XprsMqttUplink(gatewayCall: 'X3N5K5');
    final env = l.uplink!.take(_p(_msg), _msg)!;
    l.take(env);
    expect(got, isEmpty);
    expect(l.ownEcho, 1);
    l.uplink = null;
    l.take(env);
    expect(got.length, 1);
    l.debugReset();
  });
}
