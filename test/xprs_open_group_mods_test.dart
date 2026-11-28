// Who moderates an open group (XPRS.md 10.10.4): the published moderators,
// and whoever a moderator of the group appointed; a dismissal takes the
// whole line with it.
import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_open_group_mods.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

XprsPacket pk(String w) => XprsPacket.parse(w)!;
String at(int minute) => '2026-11-28_10:${minute.toString().padLeft(2, '0')}:00';

void main() {
  final mods = XprsOpenGroupMods.instance;
  // The published moderator is X1WATT; everybody signs their own acts.
  const listed = {'X1WATT', 'X1GLOB'};
  var forged = <String>{};

  setUp(() {
    mods.reset();
    forged = {};
    mods
      ..signedByListed = ((p) => listed.contains(p['f']) && p.has('sig'))
      ..signedByAuthor = ((p) => p.has('sig') && !forged.contains(p['f']))
      ..stored = null;
  });

  bool act(String from, int minute, String what, {String g = 'LISBOA'}) =>
      mods.offer(pk('t:moderate f:$from d:$g ts:${at(minute)} $what sig:x'));

  test('only the three acts, only in an open group', () {
    expect(XprsOpenGroupMods.groupOf(pk('t:moderate f:X1WATT d:LISBOA ts:${at(1)} r:89a9c8 remove:message')), 'LISBOA');
    expect(XprsOpenGroupMods.groupOf(pk('t:moderate f:X1WATT d:LISBOA ts:${at(1)} grant:X1ANNA role:mod')), 'LISBOA');
    expect(XprsOpenGroupMods.groupOf(pk('t:moderate f:X1WATT d:LISBOA ts:${at(1)} revoke:X1ANNA')), 'LISBOA');
    // A closed group's act, the public rooms' (no d:), a plain membership
    // grant, a correction: none of these is this record's.
    expect(XprsOpenGroupMods.groupOf(pk('t:moderate f:X1WATT d:X5A3F2 ts:${at(1)} revoke:X1ANNA')), isNull);
    expect(XprsOpenGroupMods.groupOf(pk('t:moderate f:X1WATT ts:${at(1)} r:89a9c8 remove:message')), isNull);
    expect(XprsOpenGroupMods.groupOf(pk('t:moderate f:X1WATT d:LISBOA ts:${at(1)} grant:X1ANNA')), isNull);
    expect(XprsOpenGroupMods.groupOf(pk('t:message f:X1WATT d:LISBOA ts:${at(1)} m:hi')), isNull);
  });

  test('a published moderator removes in any open group; a stranger does not', () {
    expect(act('X1WATT', 1, 'r:aaaaaa remove:message'), isTrue);
    expect(act('X1CARO', 2, 'r:bbbbbb remove:message'), isTrue,
        reason: 'kept: an appointment may still arrive that makes it stand');
    expect(mods.isRemoved('LISBOA', 'aaaaaa'), isTrue);
    expect(mods.isRemoved('LISBOA', 'bbbbbb'), isFalse);
    expect(mods.isRemoved('PORTO', 'aaaaaa'), isFalse, reason: 'that group only');
  });

  test('an appointed moderator removes, and appoints in turn', () {
    act('X1WATT', 1, 'grant:X1ANNA role:mod');
    expect(mods.isMod('LISBOA', 'X1ANNA'), isTrue);
    expect(mods.isMod('PORTO', 'X1ANNA'), isFalse);
    act('X1ANNA', 2, 'r:aaaaaa remove:message');
    act('X1ANNA', 3, 'grant:X1BOBB role:mod');
    act('X1BOBB', 4, 'r:bbbbbb remove:message');
    expect(mods.isRemoved('LISBOA', 'aaaaaa'), isTrue);
    expect(mods.isRemoved('LISBOA', 'bbbbbb'), isTrue);
    expect(mods.rosterOf('LISBOA').mods, {'X1ANNA': '*', 'X1BOBB': 'X1ANNA'});
    // Somebody who was never appointed appoints nobody.
    act('X1CARO', 5, 'grant:X1DAVE role:mod');
    expect(mods.isMod('LISBOA', 'X1DAVE'), isFalse);
  });

  test('a dismissal takes the whole line; what was removed stays removed', () {
    act('X1WATT', 1, 'grant:X1ANNA role:mod');
    act('X1ANNA', 2, 'grant:X1BOBB role:mod');
    act('X1BOBB', 3, 'grant:X1CARO role:mod');
    act('X1WATT', 4, 'grant:X1ZOEE role:mod');
    act('X1CARO', 5, 'r:cccccc remove:message');
    expect(mods.rosterOf('LISBOA').lineOf('X1ANNA'), ['X1BOBB', 'X1CARO']);
    // Any published moderator dismisses anybody.
    act('X1GLOB', 6, 'revoke:X1ANNA');
    final r = mods.rosterOf('LISBOA');
    expect(r.mods.keys, ['X1ZOEE'], reason: 'the other line is untouched');
    expect(r.removed, contains('cccccc'));
    // After it, the line acts no more.
    act('X1CARO', 7, 'r:dddddd remove:message');
    expect(mods.isRemoved('LISBOA', 'dddddd'), isFalse);
    // And one of them may be appointed again.
    act('X1WATT', 8, 'grant:X1CARO role:mod');
    expect(mods.isMod('LISBOA', 'X1CARO'), isTrue);
  });

  test("a group's moderator dismisses only somebody of their own line", () {
    act('X1WATT', 1, 'grant:X1ANNA role:mod');
    act('X1WATT', 2, 'grant:X1ZOEE role:mod');
    act('X1ANNA', 3, 'grant:X1BOBB role:mod');
    act('X1ZOEE', 4, 'revoke:X1BOBB');
    act('X1BOBB', 5, 'revoke:X1ANNA');
    expect(mods.rosterOf('LISBOA').mods.keys, ['X1ANNA', 'X1ZOEE', 'X1BOBB']);
    act('X1ANNA', 6, 'revoke:X1BOBB');
    expect(mods.isMod('LISBOA', 'X1BOBB'), isFalse);
  });

  test('naming a moderator again does not move them into another line', () {
    act('X1WATT', 1, 'grant:X1ANNA role:mod');
    act('X1WATT', 2, 'grant:X1BOBB role:mod');
    act('X1BOBB', 3, 'grant:X1ANNA role:mod');
    act('X1WATT', 4, 'revoke:X1BOBB');
    expect(mods.isMod('LISBOA', 'X1ANNA'), isTrue);
  });

  test('judged at its own date, whatever order the acts arrive in', () {
    // The removal arrives before the appointment that makes it stand.
    act('X1ANNA', 2, 'r:aaaaaa remove:message');
    expect(mods.isRemoved('LISBOA', 'aaaaaa'), isFalse);
    act('X1WATT', 1, 'grant:X1ANNA role:mod');
    expect(mods.isRemoved('LISBOA', 'aaaaaa'), isTrue);
    // A removal dated after the dismissal does not, though it arrived first.
    mods.reset();
    act('X1ANNA', 5, 'r:bbbbbb remove:message');
    act('X1WATT', 4, 'revoke:X1ANNA');
    act('X1WATT', 1, 'grant:X1ANNA role:mod');
    expect(mods.isRemoved('LISBOA', 'bbbbbb'), isFalse);
  });

  test('an act is kept once, and only when its signature holds', () {
    expect(act('X1WATT', 1, 'grant:X1ANNA role:mod'), isTrue);
    expect(act('X1WATT', 1, 'grant:X1ANNA role:mod'), isFalse);
    forged = {'X1ANNA'};
    expect(act('X1ANNA', 2, 'r:aaaaaa remove:message'), isFalse);
    expect(mods.refused, 1);
    expect(mods.isRemoved('LISBOA', 'aaaaaa'), isFalse);
  });

  test('an act that counted is told from one kept and inert', () {
    act('X1WATT', 1, 'grant:X1ANNA role:mod');
    act('X1CARO', 2, 'r:aaaaaa remove:message');
    final r = mods.rosterOf('LISBOA');
    expect(r.counted, hasLength(1));
    expect(r.removed, isEmpty);
  });

  test('the record kept by the station is read when the group is asked about', () {
    mods.stored = (g) => g == 'LISBOA'
        ? [
            't:moderate f:X1WATT d:LISBOA ts:${at(1)} grant:X1ANNA role:mod sig:x',
            't:moderate f:X1ANNA d:LISBOA ts:${at(2)} r:aaaaaa remove:message sig:x',
          ]
        : const [];
    expect(mods.isMod('LISBOA', 'X1ANNA'), isTrue);
    expect(mods.isRemoved('LISBOA', 'aaaaaa'), isTrue);
  });

  test('a change is said once, for what changed', () async {
    final said = <String>[];
    final sub = mods.changes.listen(said.add);
    act('X1WATT', 1, 'grant:X1ANNA role:mod');
    act('X1CARO', 2, 'r:aaaaaa remove:message'); // no authority: nothing changed
    act('X1ANNA', 3, 'r:bbbbbb remove:message');
    await Future<void>.delayed(Duration.zero);
    await sub.cancel();
    expect(said, ['LISBOA', 'LISBOA']);
  });
}
