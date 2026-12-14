import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/mqtt/meshtastic_inbox.dart';
import 'package:xprs_core/src/services/mqtt/xprs_mqtt_listener_io.dart';
import 'package:xprs_core/src/services/mqtt/xprs_mqtt_uplink.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

XprsPacket _p(String w) => XprsPacket.parse(w)!;

// Seven minutes after _msg was written.
int _now() => DateTime.utc(2026, 12, 14, 17, 20).millisecondsSinceEpoch;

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
      final up = XprsMqttUplink(gatewayCall: 'X3N5K5', nowMs: _now);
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
      final up = XprsMqttUplink(gatewayCall: 'X3N5K5', nowMs: _now);
      expect(up.take(_p(_msg), _msg), isNotNull);
      final relayed = _msg.replaceFirst(' m:', ' via:X3SEP2 m:');
      expect(up.take(_p(relayed), relayed), isNull);
      expect(up.last, UplinkVerdict.seen);
    });

    test('Local, Regional and country scopes stay off the internet', () {
      final up = XprsMqttUplink(gatewayCall: 'X3N5K5', nowMs: _now);
      for (final s in ['local', 'regional', 'DE']) {
        final w = _msg.replaceFirst(' m:', ' scope:$s m:');
        expect(up.take(_p(w), w), isNull, reason: s);
        expect(up.last, UplinkVerdict.scope);
      }
      final g = _msg.replaceFirst(' m:', ' scope:global m:');
      expect(up.take(_p(g), g), isNotNull);
    });

    test('presence, unsigned and Meshtastic packets never go up', () {
      final up = XprsMqttUplink(gatewayCall: 'X3N5K5', nowMs: _now);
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

    test('the station\'s own packets and its machinery stay off', () {
      final up = XprsMqttUplink(gatewayCall: 'X3N5K5', nowMs: _now);
      const own = 't:message f:X3N5K5 d:X1WATT ts:2026-12-14_17:13:07 '
          'sig:abcdefghij m:hi';
      expect(up.take(_p(own), own), isNull);
      expect(up.last, UplinkVerdict.own);
      const res = 't:result f:X3PTZM d:X1Q67Z ts:2026-12-14_17:13:07 '
          'code:200 sig:abcdefghij';
      expect(up.take(_p(res), res), isNull);
      expect(up.last, UplinkVerdict.notForUplink);
      const cmd = 't:command f:X1EPZ2 d:X3PTZM ts:2026-12-14_17:13:07 '
          'cmd:history sig:abcdefghij';
      expect(up.take(_p(cmd), cmd), isNull);
    });

    test('old news does not cross: 30 min broadcast, 6 h direct', () {
      final up = XprsMqttUplink(gatewayCall: 'X3N5K5', nowMs: _now);
      const oldDm = 't:message f:X1K5W4 d:X1WATT ts:2026-12-14_10:00:00 '
          'sig:abcdefghij m:hi';
      expect(up.take(_p(oldDm), oldDm), isNull);
      expect(up.last, UplinkVerdict.stale);
      const dm = 't:message f:X1K5W4 d:X1WATT ts:2026-12-14_12:00:00 '
          'sig:abcdefghij m:hi';
      expect(up.take(_p(dm), dm), isNotNull);
      const oldBc = 't:message f:X1K5W4 ts:2026-12-14_16:40:00 '
          'sig:abcdefghij m:hi';
      expect(up.take(_p(oldBc), oldBc), isNull);
      expect(up.last, UplinkVerdict.stale);
      const noTs = 't:message f:X1K5W4 d:X1WATT sig:abcdefghij m:x';
      expect(up.take(_p(noTs), noTs), isNull);
    });

    test('a group: no read receipts, and its posts age as broadcasts', () {
      final up = XprsMqttUplink(gatewayCall: 'X3N5K5', nowMs: _now);
      const rc = 't:receipt f:X1EPZ2 d:X5PD2X r:75ee73 '
          'ts:2026-12-14_17:19:00 s:ack sig:abcdefghij';
      expect(up.take(_p(rc), rc), isNull);
      expect(up.last, UplinkVerdict.notForUplink);
      const old = 't:message f:X1EPZ2 d:X5PD2X ts:2026-12-14_16:00:00 '
          'sig:abcdefghij m:hi';
      expect(up.take(_p(old), old), isNull);
      expect(up.last, UplinkVerdict.stale);
      const now = 't:message f:X1EPZ2 d:X5PD2X ts:2026-12-14_17:15:00 '
          'sig:abcdefghij m:hi';
      expect(up.take(_p(now), now), isNotNull);
    });

    test('too long for one frame is not cut', () {
      final up = XprsMqttUplink(gatewayCall: 'X3N5K5', nowMs: _now);
      final w = _msg.replaceFirst('m:MQTT', 'm:${'x' * 200}');
      expect(up.take(_p(w), w), isNull);
      expect(up.last, UplinkVerdict.tooBig);
    });

    test('at most perHour an hour, and the next hour starts again', () {
      var now = _now();
      final up = XprsMqttUplink(
          gatewayCall: 'X3N5K5', perHour: 2, nowMs: () => now);
      String w(int i) => _msg.replaceFirst('test', 'test $i');
      expect(up.take(_p(w(1)), w(1)), isNotNull);
      expect(up.take(_p(w(2)), w(2)), isNotNull);
      expect(up.take(_p(w(3)), w(3)), isNull);
      expect(up.last, UplinkVerdict.capped);
      now += 3600 * 1000;
      final w4 = w(4).replaceFirst('17:13:07', '18:13:07');
      expect(up.take(_p(w4), w4), isNotNull);
      expect(up.capped, 1);
    });
  });

  test('the listener does not take its own uploads in again', () {
    final l = XprsMqttListener.instance..debugReset();
    final got = <Uint8List>[];
    l.deliver = (from, wire) => got.add(wire);
    l.uplink = XprsMqttUplink(gatewayCall: 'X3N5K5', nowMs: _now);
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
