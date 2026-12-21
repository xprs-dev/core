// A profile whose X1 another key holds moves to a longer label of its own
// key (XPRS.md 3.0.1, 6.4.2): only the name on the air changes; the id, the
// folder and the derived callsign stay.
import 'package:test/test.dart';
import 'package:xprs_core/src/profile/iwi_profile.dart';

void main() {
  const base = IwiProfile(
      id: 'X1QPZR',
      nickname: '',
      callsign: 'X1QPZR',
      npub: 'npub1qpzr8abc',
      nsec: '',
      createdAt: 1);

  test('the label is what goes on the air, and the base stays', () {
    final moved = base.copyWith(label: 'X1QPZR8');
    expect(moved.wireCallsign, 'X1QPZR8');
    expect(moved.ownCallsign, 'X1QPZR8');
    expect(moved.callsign, 'X1QPZR');
    expect(moved.id, 'X1QPZR');
    expect(moved.allCallsigns, ['X1QPZR8'],
        reason: 'the short label is given up, not answered to');
  });

  test('an issued callsign still goes first', () {
    final p = base.copyWith(label: 'X1QPZR8', licenceCallsign: 'CT1ABC');
    expect(p.wireCallsign, 'CT1ABC');
    expect(p.allCallsigns, ['X1QPZR8', 'CT1ABC']);
  });

  test('kept in profiles.json only when set', () {
    expect(base.toJson().containsKey('label'), isFalse);
    final back =
        IwiProfile.fromJson(base.copyWith(label: 'x1qpzr8').toJson());
    expect(back.label, 'X1QPZR8');
    expect(back.wireCallsign, 'X1QPZR8');
    expect(IwiProfile.fromJson(base.toJson()).label, '');
  });
}
