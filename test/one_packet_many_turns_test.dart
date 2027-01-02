// One packet does many small things (app performance.md 8.69): each is done
// once, or later, and nothing is lost by it.
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/events/wapp_event_broker.dart';
import 'package:xprs_core/src/services/media/media_ref_index.dart';
import 'package:xprs_core/src/services/mesh/mesh_store.dart';
import 'package:xprs_core/src/services/xprs/xprs_file_index.dart';
import 'package:xprs_core/src/services/xprs/xprs_own_devices.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

XprsPacket p(String w) => XprsPacket.parse(w)!;
const sha = 'DgWAXu8RqphgMaLm7UEwsGjHWPKU1AbVoMrw11psD_8';
const orig = 'mhHYoSzpqG5Bs4V3OqQXo8LNhBJXioFzv1tvfC8GqWc';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('turns'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('what is said of files is read at once, written together and kept', () async {
    final m = MediaRefIndex.instance..init('${dir.path}/refs.zx');
    final told = <String>[];
    m.onOriginal = told.add;
    addTearDown(() {
      m.onOriginal = null;
      m.close();
    });
    m.note(p('t:message f:X1AAAA ts:2027-01-02_09:00:00 file:$sha.jpg size:100 m:look'), msgId: 'aaaaaa');
    expect(m.describe(sha)?.size, 100, reason: 'a read sees what waits');
    // Said again without its size: the size stays.
    m.note(p('t:message f:X1AAAA ts:2027-01-02_09:00:00 file:$sha.jpg name:a.jpg m:look'), msgId: 'aaaaaa');
    m.note(p('t:file f:X1AAAA ts:2027-01-02_09:00:01 file:$orig.jpg size:900 r:aaaaaa'), msgId: 'bbbbbb');
    expect(told, isEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 700));
    expect(told, [sha], reason: 'the preview learns of its original');
    expect(m.describe(sha)?.size, 100);
    expect(m.describe(sha)?.name, 'a.jpg');
    expect(m.originalOf(sha)?.size, 900);
    // Closed before the half second is over: on disk all the same.
    m.note(p('t:message f:X1AAAA ts:2027-01-02_09:00:05 file:$orig.png size:7 m:x'), msgId: 'cccccc');
    m.init('${dir.path}/refs.zx');
    expect(m.describe(orig)?.msg, 'cccccc');
  });

  test('a holder said again is looked up once', () {
    final x = XprsFileIndex.instance..reset();
    final was = (x.keep, x.holdersOf, x.verified, x.onRecord, x.self, x.warm);
    addTearDown(() {
      x
        ..keep = was.$1
        ..holdersOf = was.$2
        ..verified = was.$3
        ..onRecord = was.$4
        ..self = was.$5
        ..warm = was.$6
        ..reset();
    });
    final kept = <String>[];
    var reads = 0, records = 0;
    x
      ..self = (() => 'X3SELF')
      ..warm = null
      ..verified = ((_) => true)
      ..onRecord = ((a, b, c) => records++)
      ..holdersOf = ((_) {
        reads++;
        return kept;
      })
      ..keep = ((s, h) => kept.add(h));
    final said = p('t:file f:X3AAAA ts:2027-01-02_09:00:00 file:$sha.bin size:5');
    expect(x.offer(said), isTrue);
    expect(x.offer(said), isFalse);
    expect(x.offer(said), isFalse);
    expect((reads, records, kept.length), (1, 3, 1));
  });

  test('a packet of mine is looked up elsewhere, and once', () async {
    final d = XprsOwnDevices.instance..resetForTest();
    final was = (d.held, d.heldAway, d.checkAway);
    addTearDown(() {
      d
        ..held = was.$1
        ..heldAway = was.$2
        ..checkAway = was.$3
        ..resetForTest();
    });
    final asked = <String>[];
    d
      ..held = ((_) => fail('read on the thread that draws'))
      ..heldAway = ((id) async {
        asked.add(id);
        return true;
      });
    final e = d.echoes;
    d.heard(p('t:status f:X1AAAA ts:2027-01-02_09:00:00 m:mine'), bearer: 'lan');
    d.heard(p('t:status f:X1AAAA ts:2027-01-02_09:00:00 m:mine'), bearer: 'lan');
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect((asked.length, d.echoes), (1, e + 1));
  });

  test('each wapp takes an event in a turn of its own, in order', () async {
    final b = WappEventBroker.instance;
    WappEventBroker.ownTurns = true;
    final seen = <String>[];
    for (final id in ['a', 'b', 'gone']) {
      b.registerEngine(id, onEvent: () => seen.add('$id ${b.recv(id)?.data}'));
      b.subscribe(id, 'xprs.message');
    }
    addTearDown(() {
      WappEventBroker.ownTurns = false;
      for (final id in ['a', 'b', 'gone']) {
        b.unregisterEngine(id);
      }
    });
    expect(b.publish('core', 'xprs.message', '1'), 3);
    expect(b.publish('core', 'xprs.message', '2'), 3);
    expect(seen, isEmpty);
    b.unregisterEngine('gone');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(seen, ['a 1', 'b 1', 'a 2', 'b 2']);
    // A job of somebody's own waits its turn behind them.
    b
      ..publish('core', 'xprs.message', '3')
      ..later(() => seen.add('saved'));
    expect(seen, hasLength(4));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(seen.skip(4), ['a 3', 'b 3', 'saved']);
  });

  test('the store of held mail still refuses at its limit', () {
    final m = MeshStore.instance..init('${dir.path}/mesh.zx');
    addTearDown(m.close);
    var took = 0;
    for (var i = 0; i < MeshStore.inTransitMax + 60; i++) {
      if (m.offer(
          am: 'am$i',
          target: 'X1BBBB',
          sender: 'X1S$i',
          wire: Uint8List.fromList('w$i'.codeUnits),
          ours: true, // others stop at a limit of their own
          urg: MeshUrgency.low,
          durable: false)) {
        took++;
      }
    }
    expect(took, lessThan(MeshStore.inTransitMax + 60));
    expect(took, greaterThan(MeshStore.inTransitMax * 9 ~/ 10));
  });
}
