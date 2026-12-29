// The keys file an archive names on its directory (XPRS.md 6.4.2, 12.9):
// read when the directory is, held back on mobile data, verified by its
// digest, and hub1's counted only when hub1 signed the announcement.
import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_directory.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_primary.dart';

void main() {
  const npub = 'npub1qz3n7fu9j9uenmyva7ha6x9eqwymytv2847ccv4vxdmn45y50q7h7k5f';
  const t0 = 1797800000000;
  final keys = XprsDirectory.composeKeys(
      [XprsHolderLine('X1WATT', npub, t0 - 100 * 86400000, t0)]);
  final keysSha = XprsDirectory.shaOf(keys);
  final listing = XprsDirectory.compose(
      [XprsDirectoryEntry('X1WATT', t0)],
      keysRef: XprsDirectory.keysRefOf(keysSha));
  final listingRef = XprsDirectory.refOf(XprsDirectory.shaOf(listing))!;

  XprsPacket ann(String from) => XprsPacket.parse(
      't:service f:$from serve:archive count:1 file:$listingRef '
      'ts:2026-12-21_10:00:00')!;

  late List<(String, int, bool)> heard;
  late List<String> keysAsked;
  var metered = false;

  setUp(() {
    heard = [];
    keysAsked = [];
    metered = false;
    XprsDirectoryConsumer.instance
      ..debugReset()
      ..named = (() => ['X3ARC1', kXprsPrimaryCallsign])
      ..store = ((_, _) {})
      ..fetchText = ((a, sha) async => listing)
      ..fetchKeys = ((a, sha) async {
        keysAsked.add('$a|$sha');
        return sha == keysSha ? keys : null;
      })
      ..mayFetchKeys = ((a, primary) => !metered)
      ..onHolders = ((a, held, primary) {
        for (final h in held) {
          heard.add((h.call, h.lastMs, primary));
        }
      });
  });
  tearDown(XprsDirectoryConsumer.instance.debugReset);

  // A listing is hashed and read on another isolate: a moment, not a turn.
  Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 700));

  test('the keys file is read with the directory, once', () async {
    final c = XprsDirectoryConsumer.instance;
    c.offer(ann('X3ARC1'));
    await settle();
    expect(keysAsked, ['X3ARC1|$keysSha']);
    expect(heard, hasLength(1));
    expect(heard.single.$1, 'X1WATT');
    expect(heard.single.$3, isFalse, reason: 'X3ARC1 is not hub1');
    c.offer(ann('X3ARC1'));
    await settle();
    expect(keysAsked, hasLength(1), reason: 'an unchanged file is not read again');
    expect(c.keysFetched, 1);
  });

  test('on mobile data the keys file waits for the next announcement', () async {
    final c = XprsDirectoryConsumer.instance;
    metered = true;
    c.offer(ann('X3ARC1'));
    await settle();
    expect(keysAsked, isEmpty);
    expect(c.keysWaiting, 1);
    metered = false;
    c.offer(ann('X3ARC1')); // the same listing, heard again on Wi-Fi
    await settle();
    expect(keysAsked, hasLength(1));
    expect(heard, hasLength(1));
  });

  test('bytes that are not the named file feed nothing', () async {
    final c = XprsDirectoryConsumer.instance
      ..fetchKeys = ((a, sha) async => 'XKEY1\nXKEY1 X1FAKE $npub '
          '2026-01-01_00:00:00 2026-12-01_00:00:00\n');
    c.offer(ann('X3ARC1'));
    await settle();
    expect(heard, isEmpty);
    expect(c.keysFailed, 1);
  });

  test('an announcement that says it is hub1 but is not signed by hub1 is '
      'ignored', () async {
    final c = XprsDirectoryConsumer.instance;
    c.offer(ann(kXprsPrimaryCallsign)); // unsigned
    await settle();
    expect(keysAsked, isEmpty);
    expect(heard, isEmpty);
    expect(c.ignored, 1);
  });

  test('hub1 is recognised by callsign, with or without a suffix', () {
    expect(xprsIsPrimary('X3N5K5'), isTrue);
    expect(xprsIsPrimary('x3n5k5-2'), isTrue);
    expect(xprsIsPrimary('X3PTZM'), isFalse);
    expect(xprsPrimaryPub(), hasLength(32));
  });
}
