// "Who was active since T" is a range read on the archive's per-author
// newest time (xprs_activity.dart), and a packet dated in the future counts
// from when it arrived, not from the date it claims.
import 'dart:io';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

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

  test('the authors since a time, newest first; a future date is capped', () {
    a.init('${dir.path}/a.zx');
    void say(String from, DateTime at, {DateTime? heard}) => a.admit(
        XprsPacket.parse('t:identity f:$from ts:${_ts(at)} nick:x')!,
        bearer: 'lan',
        nowMs: (heard ?? now).millisecondsSinceEpoch);
    say('X1OLD', now.subtract(const Duration(days: 3)));
    say('X1DAY', now.subtract(const Duration(hours: 5)));
    say('X3NOW', now.subtract(const Duration(minutes: 1)));
    say('X1FUT', now.add(const Duration(days: 30)));
    a.flush();

    final day = a.activeSince(nowMs - 24 * 3600 * 1000);
    expect([for (final r in day) r.call], ['X1FUT', 'X3NOW', 'X1DAY']);
    final fut = day.first.tsMs;
    expect(fut, lessThanOrEqualTo(nowMs + 5 * 60 * 1000),
        reason: 'a month ahead counts as arrival plus the allowed skew');
    expect(a.activeSince(nowMs + 10 * 60 * 1000), isEmpty,
        reason: 'so it stops being active like anybody else');
  });
}
