// Somebody else's mail that was handed over again and again without a receipt
// waits hours; a reader who was away and is back gets it at once
// (performance.md 8.58, store-and-forward.md 5.5).
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/mesh/mesh_store.dart';
import 'package:xprs_core/src/services/xprs/xprs_monitor.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

void main() {
  late Directory tmp;
  final store = MeshStore.instance;
  final mon = XprsMonitor.instance;
  const reader = 'X1READ';

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('comesback');
    store.init('${tmp.path}/mesh.zx');
    mon
      ..clear()
      ..onBack = store.releaseAfresh;
  });
  tearDown(() async {
    mon.onBack = null;
    await store.whenWorkerUp();
    store.close();
    tmp.deleteSync(recursive: true);
  });

  void park(String am, String from) => store.offer(
      target: reader,
      sender: from,
      am: am,
      wire: Uint8List.fromList(utf8.encode(
          't:message f:$from d:$reader ts:2026-12-11_10:00:00 m:letter $am')));

  List<String> due(int at) => [
        for (final m
            in store.releasableFor(reader, selfCallsign: 'X1SELF', nowMs: at))
          m.key
      ];

  /// Hands over whatever is due every minute for [minutes]; how often each
  /// row left.
  Map<String, int> carry(int from, int minutes) {
    final n = <String, int>{};
    for (var i = 0; i < minutes; i++) {
      final at = from + i * 60;
      for (final k in due(at)) {
        n[k] = (n[k] ?? 0) + 1;
        store.noteReleased(k, nowMs: at);
      }
    }
    return n;
  }

  // The store counts in the unit of its own clock (seconds).
  final t0 = DateTime.now().millisecondsSinceEpoch ~/ 1000;

  test('a letter of somebody else goes quiet after five tries, ours does not',
      () {
    park('aaaaaa', 'X1OTHR');
    park('bbbbbb', 'X1SELF');
    final day = carry(t0, 24 * 60);
    expect(day['aaaaaa'], inInclusiveRange(12, 18),
        reason: 'five tries, then every two hours');
    expect(day['bbbbbb'], greaterThan(130), reason: 'every ten minutes');
  });

  String ts(int ms) =>
      DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true)
          .toIso8601String()
          .substring(0, 19)
          .replaceFirst('T', '_');
  void heard(int ms) => mon.offer(
      XprsPacket.parse('t:observation f:$reader ts:${ts(ms)}')!,
      bearer: 'ble',
      selfCallsign: 'X1SELF',
      nowMs: ms);

  test('a reader who was away and is back gets it at once', () {
    park('aaaaaa', 'X1OTHR');
    heard(t0 * 1000);
    carry(t0, 60);
    final gone = t0 + 3600;
    expect(due(gone), isEmpty);

    // Still here, beaconing every minute: nothing starts over.
    for (var i = 1; i <= 60; i++) {
      heard((t0 + i * 60) * 1000);
    }
    expect(due(gone + 1), isEmpty);

    // Eleven minutes of silence, then heard again.
    heard((gone + 11 * 60) * 1000);
    expect(due(gone + 11 * 60), ['aaaaaa']);
  });

  test('back over the internet counts too, a packet handed on does not', () {
    park('aaaaaa', 'X1OTHR');
    mon.noteRemote(reader, nowMs: t0 * 1000);
    carry(t0, 60);
    final later = t0 + 3600 + 11 * 60;
    mon.noteRemote(reader, nowMs: later * 1000, present: false);
    expect(due(later), isEmpty);
    mon.noteRemote(reader, nowMs: later * 1000);
    expect(due(later), ['aaaaaa']);
  });
}
