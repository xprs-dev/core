import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/mesh/mesh_courier.dart';
import 'package:xprs_core/src/services/mesh/mesh_frame.dart';

/// XPRS.md 9.3: a recipient "does answer each copy, with the same receipt",
/// at most once per message per 20 seconds. A copy of a message already
/// delivered used to be dropped in silence, so a holder whose first receipt
/// was lost re-delivered it for hours (n5, 2026-12-09).
void main() {
  MeshFrame frame(String wire) =>
      MeshFrame.parse(Uint8List.fromList(utf8.encode(wire)))!;

  test('a copy of a delivered message is answered, then not again inside 20 s', () {
    final c = MeshCourier.instance;
    final f = frame('t:message f:X1EPZ2 d:X1ME ts:2026-12-09_00:57:10 n:2/3 '
        'x:${base64Url.encode(List.filled(48, 3)).replaceAll('=', '')} '
        'via:X1XYH2,X3N5K5');
    c.debugNoteDelivered(f.id);
    final before = MeshCourierCounters.reAcked;
    expect(c.deliverXprs(f, via: 'lan'), isFalse,
        reason: 'shown once: the copy is not delivered again');
    expect(MeshCourierCounters.reAcked, before + 1,
        reason: 'but it is answered: its holder never heard the receipt');
    c.deliverXprs(f, via: 'rns');
    expect(MeshCourierCounters.reAcked, before + 1,
        reason: 'the same message again inside 20 s is the same answer');
  });

  test('a receipt is not a repeat to answer', () {
    final c = MeshCourier.instance;
    final before = MeshCourierCounters.reAcked;
    final r = frame('t:receipt f:X1EPZ2 d:X1ME r:abcdef ts:2026-12-09_01:00:00 '
        's:ack');
    c.debugNoteDelivered(r.id);
    c.deliverXprs(r, via: 'lan');
    expect(MeshCourierCounters.reAcked, before,
        reason: 'a receipt is never acknowledged');
  });
}
