// What a phone on battery does not do for others (PowerState.worksForOthers,
// performance.md 8.54). Each of these ran all day on an unplugged phone and
// no test said so: the hub "on request" held open by strangers' mail, a copy
// to every archive per packet heard, an absent peer asked every minute.
import 'dart:async';

import 'package:test/test.dart';
import 'package:xprs_core/src/platform/core_host.dart';
import 'package:xprs_core/src/platform/key_value_store.dart';
import 'package:xprs_core/src/profile/iwi_profile.dart';
import 'package:xprs_core/src/services/power_state.dart';
import 'package:xprs_core/src/services/xprs/xprs_bridge.dart';
import 'package:xprs_core/src/services/xprs/xprs_catchup.dart';
import 'package:xprs_core/src/services/xprs/xprs_group_mirror.dart';
import 'package:xprs_core/src/services/xprs/xprs_mailbox.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_publisher.dart';
import 'package:xprs_core/src/services/xprs/xprs_self.dart';

XprsPacket p(String w) => XprsPacket.parse(w)!;
void onBattery(bool b) => PowerState.instance.profile.value =
    b ? PowerProfile.normal : PowerProfile.station;

void main() {
  tearDown(() => onBattery(false));

  test('the charger decides who this device works for', () {
    onBattery(true);
    expect(PowerState.instance.worksForOthers, isFalse);
    onBattery(false);
    expect(PowerState.instance.worksForOthers, isTrue);
  });

  test('only our own mail and receipts are worth a hub', () {
    final was = XprsSelf.instance.profile;
    addTearDown(() => XprsSelf.instance.profile = was);
    XprsSelf.instance.profile =
        () => const IwiProfile(
            id: 'X1MINE',
            nickname: '',
            callsign: 'X1MINE',
            npub: '',
            nsec: '',
            createdAt: 1);
    const at = 'ts:2026-12-25_10:00:00';
    final then = DateTime.utc(2026, 12, 25, 10).millisecondsSinceEpoch;
    bool worth(String w, [int later = 60000]) =>
        XprsPublisher.worthHub(p(w), nowMs: then + later);
    expect(worth('t:message f:X1MINE d:X1THEM $at m:hi'), isTrue);
    expect(worth('t:message f:X1MINE d:X1THEM $at m:hi', 2 * 86400000), isFalse,
        reason: 'said again two days later: its copy is with the archives');
    expect(worth('t:receipt f:X1MINE d:X1THEM $at r:abcdef s:received'), isTrue);
    expect(worth('t:message f:X1ELSE d:X1THEM $at m:hi via:X1MINE'), isFalse,
        reason: 'carried for somebody else');
    expect(worth('t:command f:X1MINE d:X3ARCH $at cmd:history'), isFalse);
  });

  group('the sweep of held mail', () {
    late List<String> sent;
    var here = false;
    final m = XprsMailbox.instance;
    setUp(() {
      m.debugReset();
      XprsMailboxCounters.debugReset();
      sent = [];
      here = false;
      m
        ..selfCallsign = (() => 'X1MINE')
        ..reachable = ((_) => true) // a path remembered from the station day
        ..here = ((_) => here)
        ..mine = ((c) => c == 'X1MINE')
        ..noteAttempt = ((_) {})
        ..drop = ((_) {})
        ..sendTo = ((c, w) async {
          sent.add(w);
          return true;
        });
    });
    void holds(String f) => m.held = () => [
          HeldMail(
              key: 'k',
              target: 'X1THEM',
              wire: 't:message f:$f d:X1THEM ts:2026-12-25_10:00:00 m:hi'),
        ];

    test('a stranger\'s letter waits on battery, and goes with the charger',
        () async {
      holds('X1ELSE');
      onBattery(true);
      for (var i = 0; i < 60; i++) {
        await m.sweepHeld(); // an hour of minutes
      }
      expect(sent, isEmpty);
      expect(XprsMailboxCounters.sweepWaiting, 60);
      onBattery(false);
      await m.sweepHeld();
      expect(sent, hasLength(1));
    });

    test('its recipient heard here gets it whatever the battery (5.5)',
        () async {
      holds('X1ELSE');
      onBattery(true);
      here = true;
      await m.sweepHeld();
      expect(sent, hasLength(1));
    });

    test('our own letter goes', () async {
      holds('X1MINE');
      onBattery(true);
      await m.sweepHeld();
      expect(sent, hasLength(1));
    });
  });

  test('copies for the archives wait for the charger, bounded', () async {
    XprsBridge.debugReset();
    addTearDown(XprsBridge.debugReset);
    final aired = <String>[];
    XprsBridge.instance
      ..relayable = ((w) => w)
      ..air = ((w, lane) async {
        aired.add(lane);
        return true;
      });
    onBattery(true);
    for (var i = 0; i < XprsBridge.maxWaiting + 20; i++) {
      final w = 't:message f:X1ELSE ts:2026-12-25_10:00:00 m:word $i';
      XprsBridge.instance.heard(p(w), w, 'lan');
    }
    await Future<void>.delayed(Duration.zero);
    expect(XprsBridge.instance.waiting, XprsBridge.maxWaiting);
    expect(XprsBridge.offered, 0);
    expect(aired, hasLength(XprsBridge.maxWaiting + 20),
        reason: 'words still cross between the LAN and Bluetooth');
    onBattery(false);
    for (var i = 0; i < 2000 && XprsBridge.instance.waiting > 0; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(XprsBridge.instance.waiting, 0);
  });

  group('rooms kept in step', () {
    final m = XprsGroupMirror.instance;
    late int now, asks;
    setUp(() {
      m.clear();
      now = DateTime.utc(2026, 12, 25, 10).millisecondsSinceEpoch;
      asks = 0;
      m
        ..send = ((_) async => asks++)
        ..selfCallsign = (() => 'X3SELF')
        ..nowMs = (() => now)
        ..store = MemoryKeyValueStore()
        ..haveKey = ((_) => true)
        ..pairs = (() => const [MirrorPair(group: 'X5R00M', peer: 'X3AWAY')]);
    });
    tearDown(m.clear);
    Future<void> hours(int h) async {
      for (var i = 0; i < h * 60; i++) {
        await m.tick();
        now += 60000;
      }
    }

    test('a peer that does not answer is asked less and less', () async {
      await hours(12);
      expect(asks, lessThanOrEqualTo(20), reason: 'it was 720');
      expect(asks, greaterThanOrEqualTo(12), reason: 'still looked for');
    });

    test('a phone on battery does not ask, unless somebody waits', () async {
      onBattery(true);
      await hours(2);
      expect(asks, 0);
      await m.tick(wanted: true);
      expect(asks, 1);
    });
  });

  group('a look at the network', () {
    final c = XprsCatchup.instance;
    final was = CoreHost.requestHub;
    final looking = CoreHost.anyoneLooking;
    late List<String> hub;
    setUp(() {
      hub = [];
      CoreHost.requestHub = (why, hold) async => hub.add(why);
      CoreHost.anyoneLooking = () => false;
      c.archiveSocketUp = () => false;
    });
    tearDown(() {
      CoreHost.requestHub = was;
      CoreHost.anyoneLooking = looking;
    });
    const t0 = 1800000000000;
    void hour() {
      onBattery(false);
      c.lookIfDue(t0);
      onBattery(true);
      for (var s = 10; s <= 3600; s += 10) {
        c.lookIfDue(t0 + s * 1000);
      }
    }

    test('with no socket to an archive, four an hour', () {
      hour();
      expect(hub, List.filled(4, 'look'));
    });
    test('with the socket up, none', () {
      c.archiveSocketUp = () => true;
      hour();
      expect(hub, isEmpty);
    });
  });
}
