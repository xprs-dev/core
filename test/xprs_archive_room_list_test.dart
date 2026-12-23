// A chat room is a key of the archive (app/docs/performance.md 8.51).
//
// The room of a message is a word in its wire's header and was in no index:
// an ask for a room that holds little read every undirected message in the
// window to find it (383 to 806 ms for an empty Local room on a phone, at
// every start, on the thread that draws). `room_of` lists each talk row
// sent to nobody under its room; a room ask reads that list on its index.
// The scan guard is on in tests, so an ask that reads a whole table fails
// here by itself.
import 'dart:io';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/storage/store_db.dart';

void main() {
  late Directory dir;
  final a = XprsArchive.instance;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('xprs-rooms');
    a.init('${dir.path}/archive.zx');
  });
  tearDown(() {
    a.close();
    dir.deleteSync(recursive: true);
  });

  void pkt(String type, String from, String time, String rest) => a.admit(
      XprsPacket.parse('t:$type f:$from ts:2026-11-22_$time $rest')!,
      bearer: 'lan');

  String two(int n) => n.toString().padLeft(2, '0');

  /// A busy Global room, a little Regional, three lines of Local.
  void fill() {
    for (var i = 0; i < 120; i++) {
      pkt('message', 'X1GLOB', '10:${two(i ~/ 60)}:${two(i % 60)}',
          'm:global $i');
    }
    pkt('message', 'X1AAAA', '09:00:01', 'scope:local m:local one');
    pkt('message', 'X1BBBB', '09:00:02', 'scope:local m:local two');
    pkt('message', 'X1AAAA', '11:00:03', 'scope:local m:local three');
    pkt('message', 'X1CCCC', '09:30:00', 'scope:regional m:regional one');
    pkt('message', 'X1CCCC', '11:30:00', 'scope:regional m:regional two');
    // Not a room's: addressed, and a word after m: that looks like a scope.
    pkt('message', 'X1AAAA', '11:40:00', 'd:X1BBBB scope:local m:to one person');
    pkt('message', 'X1DDDD', '11:41:00', 'm:says scope:local in its words');
    pkt('reaction', 'X1BBBB', '11:42:00', 'scope:local r:abcdef m:+');
    a.flush();
  }

  List<String> said(List<Map<String, dynamic>> rows) => [
        for (final r in rows)
          (r['wire'] as String).substring((r['wire'] as String).indexOf(' m:') + 3)
      ];

  List<Map<String, dynamic>> room(String name,
          {List<String> types = const ['message'],
          int limit = 60,
          int? sinceMs,
          int? untilMs}) =>
      a.query(
          types: types,
          to: const [''],
          room: name,
          limit: limit,
          sinceMs: sinceMs,
          untilMs: untilMs);

  test('the list is there from the first start', () {
    expect(a.roomListReady, isTrue);
  });

  test('a room with little in it is answered from the list, newest first', () {
    fill();
    final before = a.roomOfAsks;
    expect(said(room('local')), ['local three', 'local two', 'local one']);
    expect(said(room('regional')), ['regional two', 'regional one']);
    expect(a.roomOfAsks, before + 2);
  });

  test('Global is everything that is neither, words after m: decide nothing',
      () {
    fill();
    final rows = said(room('global', limit: 200));
    expect(rows.length, 121);
    expect(rows.first, 'says scope:local in its words');
    expect(rows, isNot(contains('to one person')));
    expect(said(room('global', limit: 5)).length, 5);
  });

  test('a type is its own range, and types merge newest first', () {
    fill();
    expect(said(room('local', types: const ['reaction'])), ['+']);
    expect(said(room('local', types: const ['message', 'reaction'])),
        ['+', 'local three', 'local two', 'local one']);
  });

  test('the window is applied to the list', () {
    fill();
    final ten = DateTime.utc(2026, 11, 22, 10).millisecondsSinceEpoch;
    expect(said(room('local', sinceMs: ten)), ['local three']);
    expect(said(room('local', untilMs: ten)), ['local two', 'local one']);
  });

  test('a room with nothing answers nothing, from the list', () {
    for (var i = 0; i < 50; i++) {
      pkt('message', 'X1GLOB', '10:00:${two(i)}', 'm:global $i');
    }
    a.flush();
    final before = a.roomOfAsks;
    expect(room('local'), isEmpty);
    expect(a.roomOfAsks, before + 1);
  });

  test('a message that is gone is not answered, and leaves the list', () {
    fill();
    a.debugDelete(
        "DELETE FROM packets WHERE fromc = 'X1BBBB' AND type = 'message' "
        "AND toc = ''");
    expect(said(room('local')), ['local three', 'local one']);
    expect(said(room('local')), ['local three', 'local one']);
  });

  test('an ask narrowed another way is answered as before', () {
    fill();
    final before = a.roomOfAsks;
    final rows = a.query(
        types: const ['message'],
        to: const [''],
        room: 'local',
        from: 'X1AAAA',
        limit: 60);
    expect(said(rows), ['local three', 'local one']);
    expect(a.roomOfAsks, before);
  });

  test('an archive from before the list is listed once, and answers the same',
      () {
    fill();
    final want = said(room('local'));
    final wantGlobal = said(room('global', limit: 200));
    a.close();
    // As a build before this one left the file: no list.
    final db = openStoreDb('${dir.path}/archive.zx');
    db.execute('DROP TABLE room_of');
    db.dispose();
    a.init('${dir.path}/archive.zx');
    expect(a.roomListReady, isTrue);
    final before = a.roomOfAsks;
    expect(said(room('local')), want);
    expect(said(room('global', limit: 200)), wantGlobal);
    expect(a.roomOfAsks, before + 2);
    // New rows are kept in it from then on.
    pkt('message', 'X1EEEE', '12:00:00', 'scope:local m:local four');
    a.flush();
    expect(said(room('local')).first, 'local four');
  });
}
