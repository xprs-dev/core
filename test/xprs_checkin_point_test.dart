// A check-in point is a station setting (XPRS.md 11.9.1): its owners set it
// with cmd:set from anywhere, and the station decides an ask and words the
// certificate exactly as the Check-in wapp's ci.c does. Also room: (13.0.2)
// made settable (11.9).
import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/profile/device_identity.dart';
import 'package:xprs_core/src/services/xprs/xprs_checkin_point.dart';
import 'package:xprs_core/src/services/xprs/xprs_device_admin.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_station_policy.dart';

void main() {
  group('the decision (ci_decide)', () {
    XprsCheckinAsk ask({
      String sig = 'verified',
      String scope = 'local',
      String bearer = 'ble',
      bool inRange = true,
      int ts = 1000,
    }) =>
        XprsCheckinAsk(
            id: 'abc123',
            from: 'X1VSTR',
            scope: scope,
            sig: sig,
            bearer: bearer,
            inRange: inRange,
            ts: ts);
    int decide(XprsCheckinAsk a, {bool inPerson = true, bool today = false}) =>
        xprsCheckinDecide(a, inPersonOnly: inPerson, nowS: 1010, today: today);

    test('a signed, fresh, in-person ask is certified', () {
      expect(decide(ask()), 200);
    });
    test('a key not heard yet waits; a forged or unsigned one is refused', () {
      expect(decide(ask(sig: 'unverified')), XprsCheckinCode.wait);
      expect(decide(ask(sig: 'forged')), 403);
      expect(decide(ask(sig: 'unsigned')), 403);
    });
    test('in person only refuses a regional ask; open to radio takes it', () {
      expect(decide(ask(scope: 'regional', bearer: 'lora')), 403);
      expect(decide(ask(scope: 'regional', bearer: 'lora'), inPerson: false), 200);
    });
    test('over the internet, out of range or too old is refused', () {
      expect(decide(ask(bearer: 'rns')), 403);
      expect(decide(ask(inRange: false)), 403);
      expect(decide(ask(ts: 1)), 408);
      expect(decide(ask(ts: 0)), 408);
    });
    test('once a day', () {
      expect(decide(ask(), today: true), 429);
    });
  });

  group('the wires', () {
    const a = XprsCheckinAsk(
        id: 'abc123',
        from: 'X1VSTR',
        scope: 'local',
        sig: 'verified',
        bearer: 'ble5',
        inRange: true,
        rssi: -61,
        ts: 1000);

    test('a certificate carries the radio, the place, the badge and the event', () {
      final w = xprsCheckinResultWire('X3ROOF', a,
          nowTs: '2026-11-28_18:00:01',
          code: 200,
          badge: 'qA7d.png',
          title: 'open-day',
          pos: '38.7071,-9.1355')!;
      expect(w,
          't:result f:X3ROOF d:X1VSTR ts:2026-11-28_18:00:01 r:abc123 code:200 '
          'scope:local link:ble pos:38.7071,-9.1355 file:qA7d.png '
          'title:open-day rssi:-61dBm');
    });
    test('no place, no certificate; a refusal needs none', () {
      expect(
          xprsCheckinResultWire('X3ROOF', a,
              nowTs: '2026-11-28_18:00:01', code: 200),
          isNull);
      expect(
          xprsCheckinResultWire('X3ROOF', a,
              nowTs: '2026-11-28_18:00:01', code: 429),
          't:result f:X3ROOF d:X1VSTR ts:2026-11-28_18:00:01 r:abc123 '
          'code:429 scope:local');
    });
    test('the standing announcement says what the owner set', () {
      const s = XprsCheckinSettings(
          open: true, kind: 'park', badge: 'qA7d.png', welcome: 'Hello there');
      expect(
          xprsCheckinPointWire('X3ROOF', s,
              nowTs: '2026-11-28_18:00:00',
              untilTs: '2026-11-28_19:00:00',
              pos: '38.7071,-9.1355'),
          't:event f:X3ROOF ts:2026-11-28_18:00:00 title:check-ins-open '
          'tag:checkin,park,in-person until:2026-11-28_19:00:00 '
          'pos:38.7071,-9.1355 file:qA7d.png m:Hello there');
      expect(
          xprsCheckinPointWire('X3ROOF', s,
              nowTs: 'x', untilTs: 'y', pos: ''),
          isNull,
          reason: 'a check-in is a meeting at a place');
    });
  });

  group('settings', () {
    XprsPacket set(String keys) => XprsPacket.parse(
        't:command f:X1OWNR d:X3ROOF ts:2026-11-28_18:00:00 cmd:set $keys')!;

    test('tag: opens and closes, with the kind and in-person', () {
      var s = const XprsCheckinSettings().merge(set('tag:checkin,Coffee'));
      expect(s.open, isTrue);
      expect(s.kind, 'coffee');
      expect(s.inPerson, isFalse);
      expect(s.tags, 'checkin,coffee');
      s = s.merge(set('tag:none'));
      expect(s.open, isFalse);
      expect(s.tags, 'none');
    });
    test('file: is the station badge, or the event badge beside title:', () {
      var s = const XprsCheckinSettings().merge(set('tag:checkin file:aa.png'));
      expect(s.badge, 'aa.png');
      s = s.merge(set('title:Open-Day until:2026-11-29_00:00:00 file:bb.png'));
      expect(s.badge, 'aa.png');
      expect(s.eventBadge, 'bb.png');
      expect(s.eventTitle, 'open-day');
      expect(s.eventRuns('2026-11-28_20:00:00'), isTrue);
      expect(s.eventRuns('2026-11-29_00:00:01'), isFalse);
    });
    test('a device being switched is not a check-in point', () {
      final p = set('state:on m:lamp');
      expect(xprsIsCheckinSet(p), isFalse);
      expect(xprsIsPolicyCommand(p), isFalse);
      expect(xprsIsPolicyCommand(set('tag:checkin')), isTrue);
      expect(xprsIsPolicyCommand(set('room:no')), isTrue);
    });
  });

  group('set by its owners (XprsDeviceAdmin)', () {
    final keys = NostrKeyGenerator.generateKeyPair();
    final admin = XprsDeviceAdmin.instance;
    final point = XprsCheckinPoint.instance;
    late String dev;
    Map<String, dynamic>? kept, keptPoint;
    var roomOpen = true;
    var changed = 0;

    XprsPacket cmd(String from, String k, String ts) => XprsPacket.parse(
        't:command f:$from d:$dev ts:$ts cmd:set $k')!;

    setUp(() {
      DeviceIdentity.instance
        ..resetForTest()
        ..adoptForTest(keys.nsec);
      dev = DeviceIdentity.instance.callsign;
      kept = keptPoint = null;
      roomOpen = true;
      changed = 0;
      admin
        ..debugReset()
        ..load = (() => kept)
        ..save = ((j) => kept = j)
        ..serveClaim = (() => 'archive')
        ..roomOpen = (() => roomOpen)
        ..setRoom = ((o) => roomOpen = o)
        ..onCheckinChanged = (() => changed++);
      point
        ..debugReset()
        ..load = (() => keptPoint)
        ..save = ((j) => keptPoint = j);
      admin.onCommand(cmd('X1OWNR', 'owner:X1OWNR', '2026-11-28_10:00:00'),
          verified: true, bearer: 'lan');
    });
    tearDown(() {
      admin.debugReset();
      point.debugReset();
      DeviceIdentity.instance.resetForTest();
    });

    test('an owner opens a point from afar; the result says what is', () {
      final r = XprsPacket.parse(admin.onCommand(
          cmd('X1OWNR', 'tag:checkin,park file:aa.png m:Welcome',
              '2026-11-28_11:00:00'),
          verified: true,
          bearer: 'rns')!)!;
      expect(r['code'], '200');
      expect(r['tag'], 'checkin,park');
      expect(r['file'], 'aa.png');
      expect(point.settings.welcome, 'Welcome');
      expect(changed, 1, reason: 'announced at once');
      expect(keptPoint!['settings']['open'], isTrue, reason: 'kept on disk');
      expect(admin.pointKeys(), {'tag': 'checkin,park'});
    });

    test('nobody else may, and an old command is not replayed', () {
      final r = XprsPacket.parse(admin.onCommand(
          cmd('X1THEM', 'tag:checkin', '2026-11-28_11:00:00'),
          verified: true,
          bearer: 'ble')!)!;
      expect(r['code'], '403');
      expect(point.settings.open, isFalse);
      final old = XprsPacket.parse(admin.onCommand(
          cmd('X1OWNR', 'tag:checkin', '2026-11-28_09:00:00'),
          verified: true,
          bearer: 'ble')!)!;
      expect(old['code'], '408');
      expect(point.settings.open, isFalse);
    });

    test('room:no closes the archiver to newcomers, room:yes reopens it', () {
      expect(admin.policy().toKeys(), containsPair('room', 'yes'));
      var r = XprsPacket.parse(admin.onCommand(
          cmd('X1OWNR', 'room:no', '2026-11-28_11:00:00'),
          verified: true,
          bearer: 'rns')!)!;
      expect(r['code'], '200');
      expect(roomOpen, isFalse);
      expect(r['room'], 'no');
      r = XprsPacket.parse(admin.onCommand(
          cmd('X1OWNR', 'room:yes', '2026-11-28_11:01:00'),
          verified: true,
          bearer: 'rns')!)!;
      expect(r['room'], 'yes');
      expect(roomOpen, isTrue);
    });

    test('the policy anybody may ask carries room: and the open point', () {
      admin.onCommand(cmd('X1OWNR', 'tag:checkin', '2026-11-28_11:00:00'),
          verified: true, bearer: 'lan');
      final w = xprsPolicyReportWire(dev, 'X1VSTR', admin.policy(),
          ts: '2026-11-28_11:00:05', point: admin.pointKeys())!;
      final p = XprsPacket.parse(w)!;
      expect(p['room'], 'yes');
      expect(p['tag'], 'checkin');
    });
  });

  test('a repeated ask gets the same bytes; one visitor once a day', () {
    final point = XprsCheckinPoint.instance..debugReset();
    final day = XprsCheckinPoint.day(86400 * 3 + 10, Duration.zero);
    expect(point.checkedIn('X1VSTR', day), isFalse);
    point.remember('abc123', 'X1VSTR', day, 'signed bytes');
    expect(point.givenFor('abc123'), 'signed bytes');
    expect(point.checkedIn('X1VSTR', day), isTrue);
    expect(point.checkedIn('X1VSTR', day + 1), isFalse);
    point.debugReset();
  });
}
