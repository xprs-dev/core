// Somebody logs in on a station and their mail is looked for: on n5 that stood
// the whole server still for 5 s (2026-12-31). What was sent to them is read on
// (toc, type, pts), without the commands addressed to them, and on a thread of
// its own.
import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

void main() {
  final a = XprsArchive.instance;
  final t0 = DateTime.utc(2026, 11, 23, 10);
  late Directory dir;
  void put(String type, int i, String rest, {bool own = false}) {
    final at = t0.add(Duration(seconds: i));
    final ts = at.toIso8601String().substring(0, 19).replaceFirst('T', '_');
    a.admit(XprsPacket.parse('t:$type f:X1N${i % 7} ts:$ts $rest')!,
        bearer: 'lan', own: own, nowMs: at.millisecondsSinceEpoch);
  }

  List<String> said(List<Map<String, dynamic>> rows) =>
      [for (final r in rows) '${r['wire']}'.split(' m:').last];

  setUp(() => dir = Directory.systemTemp.createTempSync('xprs-reader'));
  tearDown(() {
    a
      ..close()
      ..offThreadWrites = false;
    dir.deleteSync(recursive: true);
  });

  test('few messages among many commands to one person: the same rows, no walk', () {
    a.init('${dir.path}/a.zx');
    for (var i = 0; i < 30000; i++) {
      i % 3000 == 7
          ? put('message', i, 'd:X1DEST m:mail $i')
          : put('command', i, 'd:X1DEST cmd:history kind:file only:X1K$i');
    }
    put('message', 40000, 'd:X1ELSE m:not theirs');
    a.flush();
    expect(a.callTypeIndexReady, isTrue);
    final all = [for (var k = 9; k >= 0; k--) 'mail ${k * 3000 + 7}'];
    List<Map<String, dynamic>> ask({int? since, int limit = 60, bool email = false}) =>
        a.query(types: const ['message', 'reaction'], to: const ['X1DEST'],
            sinceMs: since, fromEmail: email, limit: limit);
    ask(since: 1, limit: 3); // the code and the pages are warm
    final sw = Stopwatch()..start();
    final got = ask(since: 1);
    final ms = sw.elapsedMilliseconds;
    printOnFailure('took $ms ms');
    expect(said(got), all);
    expect(ms, lessThan(60));
    expect(said(ask()), all, reason: 'the kept answer');
    expect(said(ask()), all);
    expect(said(ask(limit: 2)), all.take(2));
    expect(ask(email: true), isEmpty);
    expect(said(ask(since: t0.add(const Duration(seconds: 20000)).millisecondsSinceEpoch)),
        all.take(3));
    expect(said(a.query(types: const ['message'], to: const ['X1DEST', 'X1ELSE'], limit: 60)),
        ['not theirs', ...all]);
  });

  test('asked for later: read by the thread, and this one goes on', () async {
    a
      ..offThreadWrites = true
      ..init('${dir.path}/a.zx');
    while (!a.writesOffThread) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    XprsArchive.drainReaderStats();
    for (var i = 0; i < 6000; i++) {
      put('message', i, 'd:X1DEST m:mail $i');
      if (i % 200 == 0) await Future<void>.delayed(Duration.zero);
    }
    await a.flushNow();
    Future<List<Map<String, dynamic>>> ask({bool email = false}) => a.queryLater(
        types: const ['message'], to: const ['X1DEST'], fromEmail: email, limit: 60);
    expect(said(await ask()), [for (var i = 5999; i > 5939; i--) 'mail $i']);
    // A search that reads every message and finds nothing.
    var longest = 0;
    final beat = Stopwatch()..start();
    final t = Timer.periodic(const Duration(milliseconds: 2), (_) {
      if (beat.elapsedMilliseconds > longest) longest = beat.elapsedMilliseconds;
      beat.reset();
    });
    expect(await ask(email: true), isEmpty);
    t.cancel();
    final s = XprsArchive.drainReaderStats();
    printOnFailure('the thread $s, longest pause here $longest ms');
    expect(s.asks, 2, reason: 'both were read by the thread');
    expect(longest, lessThan(s.slowest < 60 ? 60 : s.slowest));
    // What is written afterwards is seen by the next ask.
    put('message', 7000, 'd:X1DEST m:the newest');
    await a.flushNow();
    expect(said(await ask()).first, 'the newest');
    // Closed while an ask is out: no rows, and nobody waits for ever.
    final out = ask();
    a.close();
    expect(await out.timeout(const Duration(seconds: 5)), isEmpty);
  });

  test('every kind of question: the same rows here and on the thread', () async {
    a
      ..offThreadWrites = true
      ..selfCallsign = 'X1N3'
      ..init('${dir.path}/a.zx');
    addTearDown(() => a.selfCallsign = '');
    while (!a.writesOffThread) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    for (var i = 0; i < 700; i++) {
      put(const ['message', 'reaction', 'identity', 'file'][i % 4], i,
          '${i % 3 == 0 ? 'd:X1DEST ' : ''}m:row $i', own: i % 7 == 3);
    }
    await a.flushNow();
    final at = t0.add(const Duration(seconds: 300)).millisecondsSinceEpoch;
    final asks = {
      'all': const XprsArchiveAsk(limit: 50),
      'window': XprsArchiveAsk(sinceMs: at, untilMs: at + 60000, limit: 50),
      'only': const XprsArchiveAsk(only: 'X1N2', limit: 50),
      'own': const XprsArchiveAsk(ownOnly: true, limit: 50),
      'mail': const XprsArchiveAsk(mailFor: 'X1DEST', only: 'X1N1', limit: 50),
      'about': const XprsArchiveAsk(about: {'X1N4', 'X1DEST'}, limit: 50),
      'said to nobody': const XprsArchiveAsk(to: [''], types: ['message'], limit: 50),
      'from': const XprsArchiveAsk(from: 'X1N5', corrections: false, limit: 50),
    };
    for (final e in asks.entries) {
      final here = a.ask(e.value);
      expect(here, isNotEmpty, reason: e.key);
      expect(await a.askLater(e.value), here, reason: e.key);
    }
    expect({for (final r in a.ask(asks['own']!)) r['from']}, {'X1N3'});
  });
}
