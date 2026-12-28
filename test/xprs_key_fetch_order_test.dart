import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_fetch.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

/// A key nobody has heard is asked of the archives (2026-12-20, bench: a
/// desktop could not seal to a person it had never heard, because the key
/// fetch asked only its own two archives, phones of other people that had
/// never heard of that person). The order: hub1, the primary directory
/// (6.4.2, 2026-12-21), then the archives the person declared, then ours,
/// then the archives where identities meet (12.9.6, always-on first). Which
/// key holds the callsign is the lease's to say (xprs_callsign_lease_test).
void main() {
  late List<String> sent;
  var now = 1797700000000;

  String dOf(String w) => XprsPacket.parse(w)!['d'] ?? '';
  List<String> asked() =>
      [for (final w in sent) if (w.contains('cmd:history')) dOf(w)];

  setUp(() {
    sent = [];
    now = 1797700000000;
    XprsFetch.instance
      ..debugReset()
      ..autoTick = false
      ..nowMs = (() => now)
      ..selfCallsign = (() => 'X1BEEE')
      ..archiverBusy = ((_) => false)
      ..inEarshot = ((_) => false)
      ..archivers = (() => ['X3MINE1', 'X3MINE2'])
      ..holdersOf = ((c) => c == 'X1AAAA' ? ['X3THEIRS'] : const [])
      ..identityArchives = (() => ['X3MINE1', 'X3HUB1', 'X3HUB2'])
      ..send = ((w) async => sent.add(w));
  });
  tearDown(() => XprsFetch.instance.debugReset());

  /// Nobody answers: the grace runs out and the next one is asked.
  Future<void> silence() async {
    now += XprsFetch.askGrace.inMilliseconds + 1000;
    await XprsFetch.instance.tick();
  }

  test('hub1, then their archives, then ours, then where identities meet',
      () async {
    expect(XprsFetch.instance.requestKey('X1AAAA', reason: 'test'), isTrue);
    await Future<void>.delayed(Duration.zero);
    for (var i = 0; i < 6; i++) {
      await silence();
    }
    final order = asked().toSet().toList();
    expect(order.take(6).toList(),
        ['X3N5K5', 'X3THEIRS', 'X3MINE1', 'X3MINE2', 'X3HUB1', 'X3HUB2'],
        reason: 'each once, hub1 first, then their own archives');
    expect(sent.first, contains('kind:identity'));
    expect(sent.first, contains('only:X1AAAA'));
  });

  test('a miss everywhere still reaches the always-on archives', () async {
    XprsFetch.instance.requestKey('X1AAAA');
    await Future<void>.delayed(Duration.zero);
    // Every archive says it has nothing (404, no m:try).
    for (var i = 0; i < 6 && sent.isNotEmpty; i++) {
      final ask = XprsPacket.parse(sent.last)!;
      XprsFetch.instance.onResult(XprsPacket.of({
        't': 'result',
        'f': ask['d'],
        'd': 'X1BEEE',
        'ts': '2026-12-20_10:00:00',
        'r': _idOf(ask),
        'code': '404',
      }));
      await Future<void>.delayed(Duration.zero);
    }
    expect(asked(), containsAll(['X3HUB1', 'X3HUB2']));
    expect(XprsFetch.instance.json['open'], isEmpty,
        reason: 'closed once nobody is left, not left open for ever');
  });

  test('a busy archive is asked again, and not for ever', () async {
    XprsFetch.instance
      ..holdersOf = ((_) => const [])
      ..archivers = (() => const [])
      ..identityArchives = (() => const []);
    void busy() {
      final ask = XprsPacket.parse(sent.last)!;
      XprsFetch.instance.onResult(XprsPacket.of({
        't': 'result', 'f': ask['d'], 'd': 'X1BEEE',
        'ts': '2026-12-20_10:00:00', 'r': _idOf(ask), 'code': '429', 'm': 'busy',
      }));
    }

    XprsFetch.instance.requestKey('X1AAAA');
    await Future<void>.delayed(Duration.zero);
    for (final (i, wait) in XprsFetch.busyWaits.indexed) {
      busy();
      await XprsFetch.instance.tick();
      expect(asked().length, i + 1, reason: 'not at once');
      now += wait.inMilliseconds;
      await XprsFetch.instance.tick();
      expect(asked().length, i + 2, reason: 'asked again after $wait');
      expect(asked().last, 'X3N5K5');
    }
    busy();
    await Future<void>.delayed(Duration.zero);
    expect(XprsFetch.instance.json['open'], isEmpty);
    expect(XprsFetch.instance.requestKey('X1AAAA'), isTrue,
        reason: 'nobody said no: it may be asked for again');
  });

  test('the key from an always-on archive ends the fetch', () async {
    XprsFetch.instance
      ..holdersOf = ((_) => const [])
      ..archivers = (() => const []);
    XprsFetch.instance.requestKey('X1AAAA');
    await Future<void>.delayed(Duration.zero);
    await silence(); // hub1 does not answer
    final ask = XprsPacket.parse(sent.last)!;
    expect(ask['d'], 'X3MINE1');
    final identity = XprsPacket.of({
      't': 'identity',
      'f': 'X1AAAA',
      'ts': '2026-12-19_10:00:00',
      'k': 'npub1qz3n7fu9j9uenmyva7ha6x9eqwymytv2847ccv4vxdmn45y50q7h7k5f',
    });
    expect(XprsFetch.instance.askedFor(identity), isTrue,
        reason: 'the key it asked for is kept whatever the shelf rules');
    XprsFetch.instance.noteHeard(identity);
    XprsFetch.instance.onResult(XprsPacket.of({
      't': 'result',
      'f': 'X3MINE1',
      'd': 'X1BEEE',
      'ts': '2026-12-20_10:00:01',
      'r': _idOf(ask),
      'code': '200',
    }));
    expect(XprsFetch.instance.json['open'], isEmpty);
    expect(XprsFetch.instance.found, 1);
  });

  test('somebody else\'s identity on the page does not answer the ask',
      () async {
    XprsFetch.instance.requestKey('X1AAAA');
    await Future<void>.delayed(Duration.zero);
    final other = XprsPacket.of({
      't': 'identity',
      'f': 'X1CCCC',
      'ts': '2026-12-19_10:00:00',
      'k': 'npub1qz3n7fu9j9uenmyva7ha6x9eqwymytv2847ccv4vxdmn45y50q7h7k5f',
    });
    expect(XprsFetch.instance.askedFor(other), isFalse);
  });

  test('talk is not asked of the archives where identities meet', () async {
    XprsFetch.instance.requestStation('X1AAAA');
    await Future<void>.delayed(Duration.zero);
    for (var i = 0; i < 8; i++) {
      await silence();
    }
    expect(asked().toSet(), {'X3MINE1', 'X3MINE2'},
        reason: 'a conversation is asked of our archives only (12.6); '
            'only a key goes wider');
  });
}

String _idOf(XprsPacket p) => xprsIdentifier(p);
