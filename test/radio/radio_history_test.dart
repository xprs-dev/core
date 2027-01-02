// What a radio heard and sent, over a restart: kept by page, by protocol and by
// direction, deleted by age and by its owner. And the page that asks for it.
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/radio/radio_history.dart';
import 'package:xprs_core/src/services/radio/radio_service.dart';

Map<String, Object> _line(int n, {String kind = 'APRS', String dir = 'in', int? at}) => {
      'n': n,
      'at': at ?? DateTime.now().millisecondsSinceEpoch ~/ 1000,
      'dir': dir,
      'from': 'CALLSIGN',
      'kind': kind,
      'words': 'words $n',
      'freq': '144.800',
    };

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('radio-history'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('kept over a restart, in pages, newest first', () async {
    final path = '${dir.path}/h.zx';
    var h = RadioHistory();
    expect(await h.open(path), 0);
    for (var n = 1; n <= 60; n++) {
      h.add('X4ONE', _line(n, kind: n % 3 == 0 ? 'Pagers' : 'APRS', dir: n % 10 == 0 ? 'out' : 'in'));
    }
    h
      ..add('X4TWO', _line(61))
      ..close();

    h = RadioHistory();
    expect(await h.open(path), 61, reason: 'the next line is number 62');
    final first = await h.page('X4ONE');
    expect([for (final l in first.lines) l['n']], [for (var n = 60; n > 35; n--) n]);
    expect(first.more, isTrue);
    expect(first.lines.first['words'], 'words 60');
    final second = await h.page('X4ONE', before: 36), third = await h.page('X4ONE', before: 11);
    expect((second.lines.first['n'], second.lines.length, second.more), (35, 25, true));
    expect((third.lines.length, third.more), (10, false));

    expect((await h.page('X4ONE', kind: 'Pagers')).lines.map((l) => l['kind']).toSet(), {'Pagers'});
    expect([for (final l in (await h.page('X4ONE', dir: 'out')).lines) l['n']], [60, 50, 40, 30, 20, 10]);
    expect([for (final l in (await h.page('X4ONE', kind: 'Pagers', dir: 'out')).lines) l['n']], [60, 30]);

    h.clear('X4ONE');
    expect((await h.page('X4ONE')).lines, isEmpty);
    expect((await h.page('X4TWO')).lines, hasLength(1), reason: 'of the other radio nothing is deleted');
    h.close();
  });

  test('after thirty days it is gone', () async {
    final path = '${dir.path}/h.zx', now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    var h = RadioHistory();
    await h.open(path);
    h
      ..add('X4ONE', _line(1, at: now - 31 * 86400))
      ..add('X4ONE', _line(2, at: now - 29 * 86400))
      ..close();
    h = RadioHistory();
    await h.open(path);
    expect([for (final l in (await h.page('X4ONE')).lines) l['n']], [2]);
    h.close();
  });

  test('a page is asked for and comes with the state; private words of a pager are there', () async {
    final s = RadioService.instance;
    await s.history.open('${dir.path}/h.zx');
    final call = s.debugAdd('t1', simulated: true);
    Map<String, dynamic> radio() => ((jsonDecode(jsonEncode(s.stateJson())) as Map)['radios'] as List)
        .firstWhere((r) => r['call'] == call) as Map<String, dynamic>;

    expect(radio().containsKey('history'), isFalse, reason: 'nobody looks');
    s.hear('t1', utf8.encode('not a packet'), carrier: 'ax25');
    expect(s.set({'radio': call, 'history': {'kind': '', 'dir': 'in'}}), '');
    while (radio()['history']['read'] != true) {
      await s.history.page(call);
    }
    final h = radio()['history'] as Map;
    expect((h['lines'] as List).single['took'], 'unknown');
    expect((h['more'], h['kept'], h['dir']), (false, 30, 'in'));

    expect(s.set({'radio': call, 'clearHistory': true}), '');
    await s.history.page(call);
    await pumpEventQueue();
    expect(radio()['history']['lines'], isEmpty);
    expect(radio()['traffic'], isEmpty);
    expect(s.set({'radio': call, 'history': false}), '');
    expect(radio().containsKey('history'), isFalse);
    s
      ..debugRemove('t1')
      ..history.close();
  });

  test('a template sets all of it, and what was set by hand comes back', () {
    final s = RadioService.instance;
    final call = s.debugAdd('t3');
    Map radio() => (s.stateJson()['radios'] as List).cast<Map>().firstWhere((r) => r['call'] == call);
    List<String> on() => [for (final t in (radio()['tuned'] as List).cast<Map>()) '${t['freq']}'];
    final usual = '${(radio()['tuned'] as List).cast<Map>().single['freq']}';
    for (final w in (s.stateJson()['templates'] as List).cast<Map>()) {
      expect(s.set({'radio': call, 'template': w['id']}), '');
      expect(radio()['template'], w['id']);
      expect(on().join(', '), w['freqs']);
    }
    s.set({'radio': call, 'template': 'both'});
    final weather = (radio()['tuned'] as List).cast<Map>().last;
    expect((weather['freq'], weather['ahead'], weather['sky']), ('137.900', true, true));

    // By hand: one more frequency, and it is no template any more.
    s.set({'radio': call, 'template': 'pagers'});
    s.set({'radio': call, 'add': '433.5'});
    s.set({'radio': call, 'share': 'order'});
    expect(radio()['template'], 'own');
    final mine = on();
    s.set({'radio': call, 'template': 'weather'});
    expect(on(), ['137.900']);
    expect(s.set({'radio': call, 'template': 'own'}), '');
    expect(on(), mine);
    expect((radio()['share'], radio()['template']), ('order', 'own'));
    expect(s.set({'radio': call, 'template': 'nothing'}), isNotEmpty);
    expect(usual, isNotEmpty);
    s.debugRemove('t3');
  });

  test('the order and the one frequency are set, and sending stays where it was', () {
    final s = RadioService.instance;
    final call = s.debugAdd('t2');
    List<String> on() => [for (final t in ((s.stateJson()['radios'] as List).cast<Map>().firstWhere((r) => r['call'] == call)['tuned'] as List)) '${t['freq']}'];
    Map of(String f) => ((s.stateJson()['radios'] as List).cast<Map>().firstWhere((r) => r['call'] == call)['tuned'] as List)
        .cast<Map>()
        .firstWhere((t) => t['freq'] == f);
    for (final f in ['432.500', '439.9875']) {
      expect(s.set({'radio': call, 'add': f}), '');
    }
    expect(of('144.800')['first'], isTrue);
    s.set({'radio': call, 'share': 'order', 'up': '439.9875'});
    s.set({'radio': call, 'up': '439.9875'});
    s.set({'radio': call, 'up': '439.9875'});
    expect(on(), ['439.9875', '144.800', '432.500']);
    expect(of('144.800')['first'], isTrue, reason: 'it sends where it sent');
    expect(s.set({'radio': call, 'share': 'one', 'only': '432.500'}), '');
    expect((of('432.500')['alone'], of('144.800')['alone']), (true, false));
    expect(s.set({'radio': call, 'only': '100.0'}), 'It does not listen there');
    s.set({'radio': call, 'remove': '432.500'});
    expect(of('439.9875')['alone'], isTrue, reason: 'the one that is gone gives way to the first');
    s.set({'radio': call, 'remove': '144.800'});
    expect(of('439.9875')['first'], isTrue);
    s.debugRemove('t2');
  });
}
