import 'package:test/test.dart';
import 'package:xprs_core/src/platform/key_value_store.dart';
import 'package:xprs_core/src/services/station/station_visitors.dart';

void main() {
  final v = StationVisitors.instance;
  var now = DateTime.utc(2026, 12, 12, 10).millisecondsSinceEpoch;
  setUp(() {
    v.resetForTest();
    now = DateTime.utc(2026, 12, 12, 10).millisecondsSinceEpoch;
    v.nowMs = () => now;
  });

  test('a peer is one visit until half an hour of silence', () {
    v.request('rns:aa');
    v.request('rns:aa');
    now += const Duration(minutes: 29).inMilliseconds;
    v.request('rns:aa');
    expect(v.total, 1);
    now += const Duration(minutes: 31).inMilliseconds;
    v.request('rns:aa');
    v.request('rns:bb');
    expect(v.total, 3);
    expect(v.view()['today'], 3);
  });

  test('the owner\'s own screens and the gateway are not visitors', () {
    v.request('self');
    v.request('gateway');
    v.request('');
    expect(v.total, 0);
  });

  test('a proof names the visit once; an owner\'s visit is taken back', () {
    v.isOwner = (c) => c == 'X1OWNR';
    v.request('rns:aa');
    v.proven('rns:aa', 'X1ABCD-2');
    v.proven('rns:aa', 'X1ABCD');
    v.request('rns:bb');
    v.proven('rns:bb', 'X1OWNR');
    final w = v.view();
    expect(w['total'], 1);
    expect(w['people'], 1);
    final who = (w['who'] as List).single as Map;
    expect(who['call'], 'X1ABCD');
    expect(who['visits'], 1);
  });

  test('the most recent visitor first, with the name the owner knows', () {
    v.request('a');
    v.proven('a', 'X1AAAA');
    now += 1000;
    v.request('b');
    v.proven('b', 'X1BBBB');
    final who = v.view(nameOf: (c) => c == 'X1BBBB' ? 'Bea' : null)['who'] as List;
    expect([for (final r in who) (r as Map)['call']], ['X1BBBB', 'X1AAAA']);
    expect((who.first as Map)['name'], 'Bea');
    expect((who.last as Map).containsKey('name'), isFalse);
  });

  test('fourteen days, oldest first; older days are dropped', () {
    v.request('a');
    now += const Duration(days: 20).inMilliseconds;
    v.request('b');
    v.request('c');
    final d = v.view()['days'] as List;
    expect(d.length, StationVisitors.days);
    expect(d.last, 2);
    expect(d.reduce((a, b) => (a as int) + (b as int)), 2);
    expect(v.total, 3);
  });

  test('kept across a restart in the settings store', () {
    final store = MemoryKeyValueStore();
    v.attach(store);
    v.request('a');
    v.proven('a', 'X1AAAA');
    v.flush();
    v.resetForTest();
    v.nowMs = () => now;
    v.attach(store);
    expect(v.total, 1);
    expect(v.view()['people'], 1);
  });
}
