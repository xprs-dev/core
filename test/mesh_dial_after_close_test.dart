/*
 * A dial and the link before it (docs/ble5.md 9.11).
 *
 * TANK2, 2026-12-26: a message written just after a goodbye was dialled 0.04 s
 * later, while the old link was still going down. The new one died with it
 * before the HELLO, nobody told the scheduler, and every message to that
 * person waited out the 110 s it gives a dial.
 */
import 'package:test/test.dart';
import 'package:xprs_core/src/services/mesh/mesh_custody.dart';
import 'package:xprs_core/src/services/mesh/mesh_transfer_scheduler.dart';
import 'package:xprs_core/src/services/xprs/xprs_monitor.dart';

void main() {
  final m = MeshSessionManager.instance;
  final s = MeshTransferScheduler.instance;
  late List<String> dialled;
  late bool closing;
  var n = 0;

  /// A station in reach with something to exchange. A new one each time: the
  /// scheduler looks at the same one again only after a while.
  String peer() {
    final c = 'X3PEER${n++}';
    XprsMonitor.instance
        .noteVisitor(c, nowMs: DateTime.now().millisecondsSinceEpoch);
    XprsMonitor.instance.stations[c]!.mail = 1;
    m.hooks.dialable = () => {c: 0};
    return c;
  }

  int? backoff(String c) => (s.statusJson()['backoff'] as Map)[c] as int?;

  setUp(() {
    dialled = [];
    closing = false;
    m.selfCallsign = () => 'X1AAAA';
    m.hooks
      ..clientSend = ((_) async {})
      ..serverSend = ((_) async {})
      ..dropClientLink = (() {})
      ..linkClosing = (() => closing)
      ..dial = (c) {
        dialled.add(c);
        return true;
      };
  });
  tearDown(() {
    closing = false;
    m.onLinkDown(serverSide: true);
    m.onLinkDown(serverSide: false);
    final d = s.statusJson()['dialing'] as String?;
    if (d != null) s.dialResult(d, clean: true);
  });

  test('no dial while the last link is closing, and one when it is gone', () {
    final c = peer();
    closing = true;
    expect(s.pokeFor(c), isFalse);
    expect(dialled, isEmpty);
    expect(backoff(c), isNull, reason: 'waiting is not a failure');
    s.linkFree();
    expect(dialled, isEmpty, reason: 'still closing');
    closing = false;
    s.linkFree();
    expect(dialled, [c]);
  });

  test('a link that goes with nobody waiting starts no dial', () {
    peer();
    s.linkFree();
    expect(dialled, isEmpty);
  });

  test('a message written during a visit is dialled for when the link goes',
      () {
    m.onLinkUp(serverSide: true);
    final c = peer();
    expect(s.pokeFor(c), isFalse);
    expect(dialled, isEmpty);
    m.onLinkDown(serverSide: true);
    expect(dialled, [c]);
  });

  test('a link lost before the HELLO is a failed dial, at once', () {
    final c = peer();
    expect(s.pokeFor(c), isTrue);
    m.onLinkUp(serverSide: false);
    m.onLinkDown(serverSide: false);
    expect(s.statusJson()['dialing'], isNull);
    expect(backoff(c), inInclusiveRange(10, 15));
  });

  test('a dial that never became a link is a failed dial, at once', () {
    final c = peer();
    expect(s.pokeFor(c), isTrue);
    m.onLinkDown(serverSide: false);
    expect(s.statusJson()['dialing'], isNull);
    expect(backoff(c), inInclusiveRange(10, 15));
  });

  test('a link whose HELLO nobody answered is a failed dial', () {
    final c = peer();
    expect(s.pokeFor(c), isTrue);
    m.onLinkUp(serverSide: false);
    m.clientSession!.close(clean: false);
    m.reapClosed();
    expect(m.clientSession, isNull);
    expect(s.statusJson()['dialing'], isNull);
    expect(backoff(c), inInclusiveRange(10, 15));
  });
}
