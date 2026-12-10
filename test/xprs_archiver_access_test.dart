// Who may use this device's archiver (XprsArchiverAccess): an archiver closed
// to all but the people its owner lets in, the people put out whatever the
// mode, and the owner setting both from afar with 11.9's `use:` / `first:`.
import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/profile/device_identity.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive_policy.dart';
import 'package:xprs_core/src/services/xprs/xprs_archiver_access.dart';
import 'package:xprs_core/src/services/xprs/xprs_device_admin.dart';
import 'package:xprs_core/src/services/preferences_service.dart';
import 'package:xprs_core/src/services/xprs/xprs_names.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

void main() {
  final access = XprsArchiverAccess.instance;
  final keys = NostrKeyGenerator.generateKeyPair();
  late String dev;

  setUp(() {
    DeviceIdentity.instance
      ..resetForTest()
      ..adoptForTest(keys.nsec);
    dev = DeviceIdentity.instance.callsign;
    DeviceIdentity.instance.addedOwners = ['X1OWNR'];
    access.debugSet();
  });
  tearDown(() {
    access.debugSet();
    XprsDeviceAdmin.instance
      ..debugReset()
      ..access = null;
    DeviceIdentity.instance.resetForTest();
  });

  test('open: everybody but the people put out', () {
    expect(access.admits('X1ANYB'), isTrue);
    access.debugSet(blocked: {'X1BADD'});
    expect(access.admits('X1ANYB'), isTrue);
    expect(access.admits('X1BADD'), isFalse);
    expect(access.admits('X1BADD-7'), isFalse, reason: 'any SSID of theirs');
  });

  test('closed: the owners and the members, nobody else', () {
    access.debugSet(closed: true, members: {'X1FRND'});
    expect(access.admits('X1FRND'), isTrue);
    expect(access.admits('X1OWNR'), isTrue, reason: 'an owner always');
    expect(access.admits(dev), isTrue, reason: 'the device itself');
    expect(access.admits('X1ANYB'), isFalse);
    // A member's mail is held for them whoever wrote it; a stranger's
    // broadcast is not kept, nor anything from somebody put out.
    expect(access.admitsTraffic('X1ANYB', 'X1FRND'), isTrue);
    expect(access.admitsTraffic('X1ANYB', ''), isFalse);
    access.debugSet(closed: true, members: {'X1FRND'}, blocked: {'X1BADD'});
    expect(access.admitsTraffic('X1BADD', 'X1FRND'), isFalse);
  });

  test('an owner cannot be put out', () {
    access.block('X1OWNR');
    expect(access.isBlocked('X1OWNR'), isFalse);
    expect(access.admits('X1OWNR'), isTrue);
  });

  test('allowing takes a person off the blocked list and back', () {
    access.block('X1PERS');
    expect(access.admits('X1PERS'), isFalse);
    access.allow('X1PERS');
    expect(access.isBlocked('X1PERS'), isFalse);
    expect(access.isMember('X1PERS'), isTrue);
    access.setClosed(true);
    expect(access.admits('X1PERS'), isTrue);
    access.forget('X1PERS');
    expect(access.admits('X1PERS'), isFalse);
  });

  test('the archive keeps a stranger only when let in', () {
    const policy = XprsArchivePolicy(public: true);
    Tier? admit({required bool admitted}) => xprsAdmitTier(
          tier: Tier.stranger,
          type: 'status',
          publication: true,
          declared: false,
          internet: true,
          policy: policy,
          admitted: admitted,
        );
    expect(admit(admitted: true), Tier.stranger);
    expect(admit(admitted: false), isNull);
    // The operator's own consent does not ask: a followed person's words
    // are kept whatever the archiver's door says.
    expect(
        xprsAdmitTier(
            tier: Tier.followed,
            type: 'status',
            publication: true,
            declared: false,
            internet: true,
            policy: policy,
            admitted: false),
        Tier.followed);
  });

  test('an owner closes and opens it from afar with use: and first:', () {
    final admin = XprsDeviceAdmin.instance
      ..debugReset()
      ..access = access;
    DeviceIdentity.instance.addedOwners = ['X1OWNR'];
    XprsPacket cmd(String keysText, String ts) => XprsPacket.parse(
        't:command f:X1OWNR d:$dev ts:$ts cmd:set $keysText')!;
    final r = XprsPacket.parse(admin.onCommand(
        cmd('use:listed first:X1FRND,X1PAL2', '2026-12-10_10:00:00'),
        verified: true,
        bearer: 'rns')!)!;
    expect(r['code'], '200');
    expect(r['use'], 'listed');
    expect(r['first'], 'X1FRND,X1PAL2');
    expect(access.closed, isTrue);
    expect(access.admits('X1PAL2'), isTrue);
    expect(access.admits('X1ANYB'), isFalse);
    final open = XprsPacket.parse(admin.onCommand(
        cmd('use:all', '2026-12-10_10:00:01'),
        verified: true,
        bearer: 'rns')!)!;
    expect(open['use'], 'all');
    expect(access.admits('X1ANYB'), isTrue);
  });

  test("a closed public archiver keeps its members' words protected", () async {
    final prefs = await PreferencesService.instance();
    await prefs.setXprsPublicArchiver(true);
    access.debugSet(closed: true, members: {'X1FRND'});
    expect(access.protects('X1FRND', ''), isTrue);
    expect(access.protects('X1ANYB', 'X1FRND'), isTrue, reason: 'their mail');
    expect(access.protects('X1ANYB', ''), isFalse);
    access.debugSet(members: {'X1FRND'});
    expect(access.protects('X1FRND', ''), isFalse, reason: 'open: no circle');
    await prefs.setXprsPublicArchiver(false);
  });

  test("a station's key names its station in the archiver search", () {
    XprsNames.learnKey = (_, __) {};
    final st = NostrKeyGenerator.generateKeyPair();
    final rows = XprsNames.find(query: st.npub, kind: 'station');
    expect(rows.single['call'],
        NostrKeyGenerator.deriveStationCallsign(st.npub));
    expect('${rows.single['call']}', startsWith('X3'));
    XprsNames.debugReset();
  });
}
