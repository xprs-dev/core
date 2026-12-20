// A room shows one copy of each message (Global, 2026-12-20): the rows below
// are the ones TANK2 held for two messages, a clean copy each and one
// damaged on a Bluetooth hop, plus the half of a split copy.
import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_copies.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';

const _sig = r'VT(J,>%l@j=%dDWfZk&mN$?kY<E^uYJCu?*Ng=42(ryI^o6oQ,ob4n3-mN6_';
const _head = 't:message f:X1MCHJ ts:2026-12-20_04:28:03 r:7f69b2';
const _clean = '$_head m:i mean donating even a bit of storage / network is great sig:$_sig';
const _damaged = '$_clean via:X3PTZM,X3K9Y4,X333SM K9Y4,X333SM';

Map<String, Object?> _row(String id, String wire, String sig) =>
    {'id': id, 'wire': wire, 'sig': sig, 'from': 'X1MCHJ'};

void main() {
  test('a damaged copy stored under its own id collapses onto the clean one', () {
    final out = xprsOneCopyEach([
      _row('022889', _damaged, 'unsigned'),
      _row('13e471', _clean, 'verified'),
    ]);
    expect(out, hasLength(1));
    expect(out.single['sig'], 'verified');
  });

  test('alone, the damaged copy is shown under the message id', () {
    final out = xprsOneCopyEach([_row('022889', _damaged, 'unsigned')]);
    expect(out.single['id'], xprsIdentifierOf(_clean));
  });

  test('a copy with other words at the same second is left out when one verifies', () {
    final out = xprsOneCopyEach([
      _row('aaaaaa', '$_head m:i mean donating even a bit of stor', 'unsigned'),
      _row('13e471', _clean, 'verified'),
    ]);
    expect(out.map((r) => r['id']), ['13e471']);
  });

  test('two messages of one author at different seconds both stay', () {
    final other = _clean.replaceFirst('04:28:03', '04:28:09');
    final out = xprsOneCopyEach([
      _row('13e471', _clean, 'verified'),
      _row('bbbbbb', other, 'verified'),
    ]);
    expect(out, hasLength(2));
  });

  test('a part is left for its own rules', () {
    final part = 't:message f:X1MCHJ ts:2026-12-20_04:28:03 n:1/2 m:i mean';
    final out = xprsOneCopyEach([
      _row('cccccc', part, 'unsigned'),
      _row('13e471', _clean, 'verified'),
    ]);
    expect(out, hasLength(2));
  });
}
