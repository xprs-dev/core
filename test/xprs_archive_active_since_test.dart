// "Who was active since T" is a range read on the archive's per-author
// newest time (xprs_activity.dart), and an author dated in the future is not
// counted (it would stay "active" for good).
import 'dart:io';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/storage/store_db.dart';

String _ts(DateTime d) =>
    '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}_'
    '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}:'
    '${d.second.toString().padLeft(2, '0')}';

void main() {
  late Directory dir;
  final a = XprsArchive.instance;
  final now = DateTime.utc(2026, 12, 6, 18);
  final nowMs = now.millisecondsSinceEpoch;

  setUp(() => dir = Directory.systemTemp.createTempSync('xprs-active'));
  tearDown(() {
    a.close();
    dir.deleteSync(recursive: true);
  });

  test('the authors since a time, newest first; a future date is left out', () {
    a.init('${dir.path}/a.zx');
    void say(String from, DateTime at, {DateTime? heard}) => a.admit(
        XprsPacket.parse(
            't:message f:$from ts:${_ts(at)} scope:regional link:lan m:hello')!,
        bearer: 'lan',
        nowMs: (heard ?? now).millisecondsSinceEpoch);
    say('X1OLD', now.subtract(const Duration(days: 3)));
    say('X1DAY', now.subtract(const Duration(hours: 5)));
    say('X3NOW', now.subtract(const Duration(minutes: 1)));
    say('X1FUT', now.add(const Duration(days: 30)));
    a.flush();

    final day = a.activeSince(nowMs - 24 * 3600 * 1000, nowMs: nowMs);
    expect([for (final r in day) r.call], ['X3NOW', 'X1DAY'],
        reason: 'a month ahead is not active, now or ever');
    expect(a.activeSince(nowMs - 24 * 3600 * 1000, nowMs: nowMs + 31 * 86400 * 1000)
            .map((r) => r.call),
        contains('X1FUT'),
        reason: 'once its date has come, it counts like anybody');
  });

  test('an author a gateway brought in says its network; a simulated one is left out', () {
    a.init('${dir.path}/a.zx');
    final at = _ts(now.subtract(const Duration(minutes: 5)));
    void hear(String wire) => a.admit(XprsPacket.parse(wire)!,
        bearer: 'lan', nowMs: nowMs);
    hear('t:message f:CT2XYZ ts:$at scope:regional link:vhf freq:144.800MHz '
        'znet:aprs zmid:1 via:X3GATE m:hello');
    hear('t:message f:CT3SIM ts:$at scope:regional link:vhf znet:aprs zsim:1 '
        'zmid:2 via:X3GATE m:hello');
    hear('t:message f:MT0C39F654 ts:$at scope:regional link:lora zmid:3 '
        'via:X3GATE m:hello');
    hear('t:identity f:CT1ABC ts:$at nick:x');
    a.flush();
    final day = {
      for (final r in a.activeSince(nowMs - 24 * 3600 * 1000, nowMs: nowMs))
        r.call: r.net,
    };
    expect(day, {'CT2XYZ': 'aprs', 'MT0C39F654': ''},
        reason: 'the callsign of a node says its network itself; CT1ABC '
            'only announced who it is');
  });

  test('an identity announcement is not something said', () {
    a.init('${dir.path}/a.zx');
    String at(int min) => _ts(now.subtract(Duration(minutes: min)));
    void hear(String wire) => a.admit(XprsPacket.parse(wire)!,
        bearer: 'lan', nowMs: nowMs);
    // An install announces itself every thirty minutes and says nothing.
    hear('t:identity f:X1IDLE ts:${at(20)} nick:x');
    hear('t:identity f:X3IDLE ts:${at(20)} nick:y');
    // Somebody who wrote three hours ago and whose phone announced since.
    hear('t:message f:X1TALK ts:${at(180)} scope:regional link:lan m:hello');
    hear('t:identity f:X1TALK ts:${at(5)} nick:z');
    a.flush();
    final day = a.activeSince(nowMs - 24 * 3600 * 1000, nowMs: nowMs);
    expect([for (final r in day) r.call], ['X1TALK']);
    expect(nowMs - day.single.tsMs, 180 * 60000,
        reason: 'active since what they said, not since the announcement');
  });

  test('an archive written before the rule learns who said something, once', () {
    final path = '${dir.path}/a.zx';
    a.init(path);
    final t = DateTime.now().toUtc();
    final at = _ts(t.subtract(const Duration(hours: 2)));
    void hear(String wire) => a.admit(XprsPacket.parse(wire)!, bearer: 'lan');
    hear('t:message f:X1TALK ts:$at scope:regional link:lan m:hello');
    hear('t:identity f:X1TALK ts:${_ts(t.subtract(const Duration(minutes: 3)))} nick:z');
    hear('t:identity f:X1IDLE ts:$at nick:x');
    a.flush();
    a.close();
    // As the store was before: no row of who said something, no mark.
    final db = openStoreDb(path, autoCompact: false);
    db.execute('DELETE FROM said');
    db.execute('DELETE FROM fixes');
    db.dispose();
    a.init(path);
    a.flush(); // the housekeeping of a start
    final day = a.activeSince(t.millisecondsSinceEpoch - 86400000);
    expect([for (final r in day) r.call], ['X1TALK']);
  });
}
