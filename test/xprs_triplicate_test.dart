import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_triplicate.dart';

/// Archives of a few people, joined by calls that fail when one is off.
class _World {
  int now = DateTime.utc(2026, 12, 29, 12).millisecondsSinceEpoch;
  final Map<String, _Archive> archives = {};
  final Set<String> off = {};

  /// Who named whom.
  final Map<String, List<String>> declared = {
    'X1ANA': ['X3ONE', 'X3TWO', 'X3SIX'],
    'X1BEN': ['X3TWO', 'X3TEN'],
  };
  int calls = 0;
  final List<String> packets = [];

  _Archive add(String c) => archives[c] = _Archive(this, c);

  Future<Map<String, dynamic>?> call(
      String from, String to, Map<String, String> q, Map<String, Object?>? body) async {
    calls++;
    if (off.contains(to) || off.contains(from)) return null;
    final r = await archives[to]!.copies.answer(from, q, body?.cast<String, dynamic>());
    return r?.cast<String, dynamic>();
  }
}

class _Archive implements XprsTriplicateStore {
  _Archive(this.w, this.name) {
    copies = XprsTriplicate(this, (to, q, b) => w.call(name, to, q, b),
        nowMs: () => w.now,
        byPacket: (to, wire) async {
          w.packets.add('$to $wire');
          return true;
        },
        log: (_) {});
  }
  final _World w;
  final String name;
  late final XprsTriplicate copies;

  /// id -> (person, when). A record's wire is `<id>:<person>:<when>`.
  final Map<String, (String, int)> rows = {};
  final Set<String> refuses = {};

  void put(String id, String person, {int? at, bool hand = true, List<String> via = const []}) {
    rows[id] = (person, at ?? w.now);
    if (hand) copies.fresh(id, [person], knownBy: via);
  }

  @override
  Future<void> ready() async {}

  @override
  Set<String> sharedWith(String holder) => {
        for (final e in w.declared.entries)
          if (e.value.contains(name) && e.value.contains(holder)) e.key
      };
  @override
  List<String> partners() => {
        for (final e in w.declared.entries)
          if (e.value.contains(name)) ...e.value.where((a) => a != name)
      }.toList();
  @override
  List<String> holdersOf(String person) => [
        if (w.declared[person]?.contains(name) ?? false)
          for (final a in w.declared[person]!) if (a != name) a
      ];
  @override
  Future<List<(String, int)>> held(String person, {required int sinceMs, required int untilMs}) async => [
        for (final e in rows.entries)
          if (e.value.$1 == person && e.value.$2 >= sinceMs && e.value.$2 < untilMs) (e.key, e.value.$2)
      ];
  @override
  List<String> wires(String person, List<String> ids) => [
        for (final i in ids)
          if (rows[i]?.$1 == person) '$i:$person:${rows[i]!.$2}'
      ];
  @override
  List<String> lacking(List<String> ids) => [for (final i in ids) if (!rows.containsKey(i)) i];
  @override
  Future<int> take(String person, List<String> wires) async {
    var n = 0;
    for (final x in wires) {
      final p = x.split(':');
      if (p[1] != person || refuses.contains(p[0]) || rows.containsKey(p[0])) continue;
      rows[p[0]] = (p[1], int.parse(p[2]));
      n++;
    }
    return n;
  }
}

void main() {
  late _World w;
  late _Archive one, two, six, ten;
  setUp(() {
    w = _World();
    one = w.add('X3ONE');
    two = w.add('X3TWO');
    six = w.add('X3SIX');
    ten = w.add('X3TEN');
  });

  test('a week begins on Monday, UTC', () {
    final monday = DateTime.utc(2026, 12, 28).millisecondsSinceEpoch;
    expect(XprsTriplicate.weekStart(XprsTriplicate.weekOf(monday)), monday);
    expect(XprsTriplicate.weekOf(monday - 1), XprsTriplicate.weekOf(monday) - 1);
    expect(XprsTriplicate.weekOf(DateTime.utc(2027, 1, 3, 23, 59).millisecondsSinceEpoch),
        XprsTriplicate.weekOf(monday));
  });

  test('left with one archive, it is at all three, and nowhere else', () async {
    one.put('m1', 'X1ANA');
    await one.copies.flush();
    expect(two.rows.keys, ['m1']);
    expect(six.rows.keys, ['m1']);
    expect(ten.rows, isEmpty);
    expect(one.copies.waiting, 0);
  });

  test('what the others have already costs the identifiers only', () async {
    for (final a in [one, two, six]) {
      a.put('m1', 'X1ANA');
    }
    await one.copies.flush();
    expect(one.copies.given, 0);
    expect(w.calls, 2);
  });

  test('handed on by one of them: the next does not hand it on again', () async {
    two.put('m1', 'X1ANA', via: ['X3ONE']);
    expect(two.copies.waiting, 0);
    two.put('m2', 'X1ANA', via: ['X3ZZZ']);
    expect(two.copies.waiting, 2, reason: 'a stranger in between is no archive of theirs');
  });

  test('one was away: it gets it when it is back', () async {
    w.off.add('X3SIX');
    one.put('m1', 'X1ANA');
    await one.copies.flush();
    expect(two.rows, contains('m1'));
    expect(six.rows, isEmpty);
    expect(one.copies.of('X1ANA').singleWhere((a) => a.archive == 'X3SIX').missing, 1);
    w.off.clear();
    await one.copies.flush();
    expect(six.rows, isEmpty, reason: 'not asked again every moment');
    w.now += XprsTriplicate.tryAgain.inMilliseconds;
    await one.copies.sweep();
    expect(six.rows, contains('m1'));
  });

  test('never reached by a link: by packet after the second time', () async {
    w.off.add('X3SIX');
    one.put('m1', 'X1ANA');
    for (var i = 0; i < 3; i++) {
      await one.copies.flush();
      w.now += XprsTriplicate.tryAgain.inMilliseconds;
    }
    expect(w.packets, ['X3SIX m1:X1ANA:${DateTime.utc(2026, 12, 29, 12).millisecondsSinceEpoch}']);
    expect(one.copies.waiting, 0);
  });

  test('a record lost in one copy is found and fetched, on both sides', () async {
    const day = 86400000;
    for (var i = 0; i < 40; i++) {
      for (final a in [one, two]) {
        a.put('r$i', 'X1ANA', at: w.now - i * day, hand: false);
      }
    }
    one.rows.remove('r3');
    two.rows
      ..remove('r20')
      ..remove('r21');
    expect(await one.copies.compare('X3TWO'), isTrue);
    expect(one.rows.keys.toSet(), two.rows.keys.toSet());
    expect(one.rows, hasLength(40));
    expect(one.copies.repaired, 3);
    final calls = w.calls;
    expect(await one.copies.compare('X3TWO'), isTrue);
    expect(w.calls, calls + 1, reason: 'equal copies cost one question');
    expect(one.copies.of('X1ANA').first.missing, 0);
  });

  test('an archive that was emptied is filled again by the other two', () async {
    for (var i = 0; i < 700; i++) {
      two.put('r$i', 'X1ANA', at: w.now - i * 3600000, hand: false);
      six.put('r$i', 'X1ANA', at: w.now - i * 3600000, hand: false);
    }
    await one.copies.sweep();
    expect(one.rows, hasLength(700));
  });

  test('what the other side refuses is said, not hidden', () async {
    one.put('m1', 'X1ANA', hand: false);
    two.refuses.add('m1');
    await one.copies.compare('X3TWO');
    expect(one.copies.of('X1ANA').first.missing, 1);
  });

  test('nobody learns of people it does not keep', () async {
    two.put('b1', 'X1BEN', hand: false);
    expect(await two.copies.answer('X3ONE', const {'call': 'X1BEN', 'week': '2973'}, null), isNull);
    expect(await two.copies.answer('X3ONE', const {}, {'call': 'X1BEN', 'want': ['b1']}), isNull);
    expect(await two.copies.answer('X3STRANGER', const {}, null), isNull);
    final all = await two.copies.answer('X3ONE', const {}, null);
    expect((all!['people'] as Map).keys, ['X1ANA']);
  });

  test('a person who changed archives: the one left out is not served any more', () async {
    two.put('m1', 'X1ANA', hand: false);
    expect(await two.copies.answer('X3ONE', const {}, null), isNotNull);
    w.declared['X1ANA'] = ['X3TWO', 'X3SIX', 'X3TEN'];
    expect(await two.copies.answer('X3ONE', const {}, null), isNull);
    await two.copies.compare('X3TEN');
    expect(ten.rows, contains('m1'), reason: 'the new one is brought up to date');
  });

  test('compared once a day, one partner a minute', () async {
    for (var i = 0; i < 5; i++) {
      await one.copies.sweep();
      w.now += 60000;
    }
    expect(one.copies.compared, 2);
    w.now += XprsTriplicate.compareEvery.inMilliseconds;
    await one.copies.sweep();
    expect(one.copies.compared, 3);
  });

  test('a longer list of a torrent is fetched from the archive that has it', () async {
    w.declared['X6FILM'] = ['X3DEV', 'X3ONE', 'X3TWO'];
    one.copies.lists = (l) => {for (final x in l) x: ['a.zx', 100]};
    two.copies.lists = (l) => {for (final x in l) x: ['a.zx', 250]};
    final got = <String>[];
    one.copies.longerList = (x6, ref, bytes, from) => got.add('$x6 $ref $bytes $from');
    two.copies.longerList = (x6, ref, bytes, from) => got.add('no');
    await one.copies.compare('X3TWO');
    await two.copies.compare('X3ONE');
    expect(got, ['X6FILM a.zx 250 X3TWO']);
  });

  test('kept between starts', () async {
    one.put('m1', 'X1ANA', hand: false);
    await one.copies.compare('X3TWO');
    final again = XprsTriplicate(one, (_, _, _) async => null, nowMs: () => w.now)..import(one.copies.export());
    expect(again.of('X1ANA').first.atMs, w.now);
    again.import('not json');
  });
}
