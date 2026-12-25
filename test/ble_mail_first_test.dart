// Which packets go first on the shared Bluetooth advert (docs/ble5.md 1).
import 'package:test/test.dart';
import 'package:xprs_core/src/profile/iwi_profile.dart';
import 'package:xprs_core/src/services/xprs/xprs_publisher.dart';
import 'package:xprs_core/src/services/xprs/xprs_self.dart';

void main() {
  final was = XprsSelf.instance.profile;
  setUp(() => XprsSelf.instance.profile = () => const IwiProfile(
      id: 'X1M1NE', nickname: '', callsign: 'X1M1NE', npub: '', nsec: '', createdAt: 1));
  tearDown(() => XprsSelf.instance.profile = was);
  const ts = 'ts:2026-12-25_10:00:00';
  void check(String w, bool first) =>
      expect(xprsSaidByAPerson(w), first, reason: w);

  test('our own words, likes, votes and receipts go first', () {
    check('t:message f:X1M1NE d:X1TH3M $ts n:2/4 x:abcd', true);
    check('t:message f:X1M1NE d:HAMS $ts m:hello', true);
    check('t:message f:X1M1NE $ts scope:local m:hello', true);
    check('t:reaction f:X1M1NE d:X1TH3M $ts add:like r:abcdef', true);
    check('t:poll f:X1M1NE $ts m:who', true);
    check('t:receipt f:X1M1NE d:X1TH3M $ts r:abcdef s:received', true);
  });
  test('a letter left with us for somebody goes first too', () {
    check('t:message f:X1ELS3 d:X1TH3M $ts m:hi', true);
    check('t:receipt f:X1ELS3 d:X1TH3M $ts r:abcdef s:received', true);
  });
  test('asks, a room\'s talk repeated, files and beacons do not', () {
    check('t:command f:X1M1NE d:X3ARC1 $ts cmd:history', false);
    check('t:message f:X1ELS3 d:X5GR0P $ts m:hi', false);
    check('t:message f:X1ELS3 $ts m:hi', false);
    check('t:file f:X1M1NE d:X1TH3M $ts file:abc', false);
    check('t:observation f:X1M1NE $ts link:ble', false);
  });
}
