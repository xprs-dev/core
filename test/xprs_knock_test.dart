// A request reaches a device that is asleep (app docs/plan-wake-a-holder.md):
// the asker, the archive with the socket of the holder, and the holder.
import 'dart:async';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_knock.dart';
import 'package:xprs_core/src/services/xprs/xprs_mailbox.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_vocab.dart';

const asker = 'X3ASKR', archive = 'X3ARCH', phone = 'X3PHNE';
const ref = 'cTsPYj_z0bPA0MstoCrhEsGvc7Wtw6eZscFs0qzBGHQ.mp4';

void main() {
  late XprsKnock a, m, h; // the asker, the archive, the holder
  late bool socket;
  late List<String> down; // what the phone got on its socket
  late List<String> Function(XprsPacket ask) answers;
  var now = 0;

  XprsKnock station(String call) => XprsKnock.debugFresh()
    ..isMine = ((c) => c == call)
    ..onSocket = ((_) => false)
    ..downSocket = ((_, _) => false)
    ..archivesOf = ((_) => const [])
    ..forged = ((p) => p['sig'] == 'forged')
    ..bindingOf = ((_) => null)
    ..relayed = ((w) => xprsAppendVia(XprsPacket.parse(w)!, call).encode())
    ..nowMs = (() => now)
    ..hand = ((_, _) async => false);

  XprsPacket result(XprsPacket ask, String code, {String? m}) => XprsPacket.of({
        't': 'result', 'f': phone, 'd': ask['f'], 'ts': xprsNowTs(), 'r': xprsIdentifier(ask), 'code': code, 'm': m, 'sig': 'S' * 60,
      });

  setUp(() {
    now = DateTime.now().millisecondsSinceEpoch;
    XprsKnock.within = const Duration(milliseconds: 400);
    socket = true;
    down = [];
    answers = (ask) => [result(ask, '202').encode()];
    h = station(phone);
    m = station(archive)
      ..archivesOf = ((c) => c == phone ? [archive] : const [])
      ..bindingOf = ((c) => 't:identity f:$c ts:${xprsNowTs()} k:npub1x sig:S')
      ..onSocket = ((c) => socket && c == phone)
      ..downSocket = ((c, w) {
        if (!socket || c != phone) return false;
        down.add(w);
        final p = XprsPacket.parse(w)!;
        h.arrived(p, 'line:$archive');
        if (p.type == 'command') {
          for (final r in answers(p)) {
            final q = XprsPacket.parse(r)!;
            // The holder has no other way: up the socket the ask came by.
            expect(h.backBy(q), archive);
            scheduleMicrotask(() => m.arrived(q, 'lanhub#1'));
          }
        }
        return true;
      })
      ..hand = ((c, w) async {
        if (c != asker) return false;
        a.answered(XprsPacket.parse(w)!);
        return true;
      });
    a = station(asker)
      ..archivesOf = ((c) => c == phone ? [archive] : const [])
      ..sign = ((w) async => '$w sig:S')
      ..direct = ((_) async {})
      ..ownBinding = ((c) => 't:identity f:$c ts:${xprsNowTs()} k:npub1x sig:S')
      ..learnArchives = ((_, _) async {})
      ..hand = ((c, w) async {
        if (c != archive) return false;
        m.arrived(XprsPacket.parse(w)!, 'rns');
        return true;
      });
  });

  test('through its archive, at once, and the answer comes back', () async {
    expect(await a.ask(phone, self: asker, ref: ref), KnockAnswer.gives);
    expect(down, hasLength(2));
    expect(down.first, contains('t:identity f:$asker'), reason: 'who asks, before the ask');
    expect(XprsPacket.parse(down.last)!['file'], ref);
    expect(xprsVia(XprsPacket.parse(down.last)!), [archive]);
    expect(m.passed, 1);
    expect(m.answersBack, 1);
  });

  test('asked, and the yes of the owner comes later', () async {
    late XprsPacket ask;
    answers = (p) {
      ask = p;
      return [result(p, '429', m: XprsKnock.askingWords).encode()];
    };
    final later = <KnockAnswer>[];
    expect(await a.ask(phone, self: asker, ref: ref, later: later.add), KnockAnswer.asking);
    m.arrived(result(ask, '202'), 'lanhub#1');
    await Future<void>.delayed(Duration.zero);
    expect(later, [KnockAnswer.gives]);
  });

  test('the list of a torrent wakes its device too, any other history does not', () async {
    expect(await a.ask(phone, self: asker, x6: 'X6FILM'), KnockAnswer.gives);
    expect(XprsPacket.parse(down.last)!['only'], 'X6FILM');
    expect(XprsKnock.isAsk(XprsPacket.parse('t:command f:$asker d:$phone cmd:history only:X1AAA')!), isFalse);
  });

  test('its socket is down: kept, and given when it is back', () async {
    socket = false;
    final later = <KnockAnswer>[];
    expect(await a.ask(phone, self: asker, ref: ref, later: later.add), KnockAnswer.silent);
    expect(m.json['waiting'], 1);
    socket = true;
    m.onPeer(phone);
    await Future<void>.delayed(Duration.zero);
    expect(later, [KnockAnswer.gives], reason: 'late, and heard');
    expect(m.json['waiting'], 0);
  });

  test('kept for minutes, not for ever', () async {
    socket = false;
    await a.ask(phone, self: asker, ref: ref);
    now += XprsKnock.fresh.inMilliseconds + 1000;
    socket = true;
    m.onPeer(phone);
    expect(down, isEmpty);
  });

  test('an archive nobody named keeps nothing, and a forged ask goes nowhere', () async {
    m.archivesOf = (_) => const [];
    socket = false;
    await a.ask(phone, self: asker, ref: ref);
    expect(m.json['waiting'], 0);
    socket = true;
    m.arrived(XprsPacket.parse('t:command f:$asker d:$phone ts:${xprsNowTs()} cmd:file file:$ref sig:forged')!, 'rns');
    m.arrived(XprsPacket.parse('t:command f:$asker d:$phone ts:${xprsNowTs()} cmd:file file:$ref')!, 'rns');
    m.arrived(XprsPacket.parse('t:command f:$asker d:$phone ts:${xprsNowTs()} cmd:history kind:message sig:S')!, 'rns');
    expect(down, isEmpty);
  });

  test('one ask on two ways is passed once, and an hour has its limit', () async {
    XprsPacket ask(int n) => XprsPacket.parse(
        't:command f:$asker d:$phone ts:${xprsNowTs()} cmd:file file:$ref off:$n sig:S')!;
    final one = ask(0);
    m.arrived(one, 'rns');
    m.arrived(one, 'lanhub#2');
    expect(m.passed, 1);
    for (var i = 1; i < 40; i++) {
      m.arrived(ask(i), 'rns');
    }
    expect(m.passed, XprsKnock.perAsker);
    expect(m.limited, greaterThan(0));
  });

  test('an answer is handed on only to who asked, and only from who was asked', () {
    final ask = XprsPacket.parse('t:command f:$asker d:$phone ts:${xprsNowTs()} cmd:file file:$ref sig:S')!;
    answers = (_) => const [];
    m.arrived(ask, 'rns');
    final id = xprsIdentifier(ask);
    XprsPacket said(String f, String d) => XprsPacket.of({'t': 'result', 'f': f, 'd': d, 'ts': xprsNowTs(), 'r': id, 'code': '202'});
    expect(m.arrived(said('X3EVIL', asker), 'rns'), isFalse);
    expect(m.arrived(said(phone, 'X3EVIL'), 'rns'), isFalse);
    expect(m.arrived(said(phone, asker), 'rns'), isTrue);
  });

  test('what comes in while a sweep runs does not wait for the next minute', () async {
    final gate = Completer<bool>();
    final store = [const HeldMail(key: 'a', target: 'X3AAA', wire: 't:message f:X1A d:X3AAA ts:2026-12-31_01:00:00 m:one')];
    final released = <String>{}, sent = <String>[];
    XprsMailbox.instance
      ..debugReset()
      ..selfCallsign = (() => archive)
      ..held = (() => [for (final r in store) if (!released.contains(r.key)) r])
      ..reachable = ((_) => true)
      ..noteAttempt = released.add
      ..sendTo = ((c, _) {
        sent.add(c);
        return c == 'X3AAA' ? gate.future : Future.value(true);
      });
    final first = XprsMailbox.instance.sweepHeld();
    await Future<void>.delayed(Duration.zero);
    store.add(const HeldMail(key: 'b', target: 'X3BBB', wire: 't:message f:X1A d:X3BBB ts:2026-12-31_01:00:01 m:two'));
    expect(await XprsMailbox.instance.sweepHeld(), 0);
    gate.complete(true);
    expect(await first, 2);
    expect(sent, ['X3AAA', 'X3BBB']);
    XprsMailbox.instance.debugReset();
  });
}
