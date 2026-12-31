// A frequency is a fixed station or a satellite, and says so itself.
import 'package:test/test.dart';
import 'package:xprs_core/src/services/radio/radio_service.dart';

void main() {
  test('one switch for each frequency; the usual one of a satellite starts tracked', () {
    final s = RadioService.instance;
    final call = s.debugAdd('kind');
    addTearDown(() => s.debugRemove('kind'));
    List<Map> tuned() => ((s.stateJson()['radios'] as List).cast<Map>().firstWhere((r) => r['call'] == call)['tuned'] as List).cast<Map>();
    expect(s.set({'radio': call, 'add': '145.825'}), '');
    expect(s.set({'radio': call, 'add': '437.825', 'sky': true}), '');
    expect(s.set({'radio': call, 'add': '145.990', 'sky': false}), '');
    expect([for (final t in tuned()) t['sky']], [false, true, true, false]);
    expect(s.set({'radio': call, 'freq': '144.800', 'sky': true}), '');
    expect(s.set({'radio': call, 'freq': '145.825', 'sky': false}), '');
    expect([for (final t in tuned()) t['sky']], [true, false, true, false]);
    expect(tuned().first.containsKey('shift'), isFalse, reason: 'nothing was measured');
  });
}
