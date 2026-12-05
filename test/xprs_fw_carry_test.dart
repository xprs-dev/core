// The owner's side of a carried update (xprs_fw_carry.dart): the pair of
// signed commands the carrier gets, r: naming the target's command, the
// optional lease, and the carrier's 202 / 206 / 200 reports and failures.
import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_fw_carry.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

class FakeCarrierLink implements XfwCarryLink {
  int now = DateTime.utc(2026, 12, 5, 20).millisecondsSinceEpoch;
  final sent = <({String wire, bool verbatim})>[];
  bool canSign = true;
  @override
  String? sign(String w) => canSign ? '$w sig:${'s' * 60}' : null;
  @override
  Future<void> sendToCarrier(String w, {required bool verbatim}) async =>
      sent.add((wire: w, verbatim: verbatim));
  @override
  int nowMs() => now;
}

XfwCarry carry(FakeCarrierLink l, {bool lease = false, String apv = 'P1PRO_APPROVAL_678901234567890123456789012345678901234567890'}) => XfwCarry(
      link: l,
      owner: 'X1OWNR',
      carrier: 'X3SEP2',
      target: 'X3S7S8',
      version: '0.7.0',
      size: 150000,
      shaHex: 'a' * 64,
      approval85: apv,
      lease: lease,
    );

XprsPacket res(String from, String r, int code, String m) =>
    XprsPacket.parse('t:result f:$from d:X1OWNR r:$r code:$code m:$m')!;

void main() {
  test('the carrier gets its instruction, then exactly the command it names', () async {
    final l = FakeCarrierLink();
    final c = carry(l, lease: true);
    expect(await c.start(), isTrue);
    expect(l.sent.length, 3);
    final zcarry = XprsPacket.parse(l.sent[0].wire)!;
    final update = XprsPacket.parse(l.sent[1].wire)!;
    final chan = XprsPacket.parse(l.sent[2].wire)!;
    expect(zcarry['cmd'], 'zcarry');
    expect(zcarry['d'], 'X3SEP2');
    expect(zcarry['to'], 'X3S7S8');
    expect(zcarry['bearer'], 'lora');
    expect(zcarry['src'], 'folder');
    // The publisher's approval, copied for the carrier to check.
    expect(zcarry['apv'], 'P1PRO_APPROVAL_678901234567890123456789012345678901234567890');
    expect(l.sent[0].verbatim, isFalse);
    expect(update['cmd'], 'update');
    expect(update['d'], 'X3S7S8');
    expect(update['ver'], '0.7.0');
    expect(update['size'], '150000');
    expect(l.sent[1].verbatim, isTrue);
    expect(zcarry['r'], xprsIdentifier(update));
    expect(chan['cmd'], 'zchan');
    expect(chan['lora'], 'xprs');
    expect(chan['until'], '2026-12-05_22:00:00');
    expect(c.phase, XfwCarryPhase.asking);
  });

  test('progress, airtime waits and the target\'s own answers', () async {
    final l = FakeCarrierLink();
    final c = carry(l);
    await c.start();
    c.onResult(res('X3SEP2', c.carryId, 202, 'fetching sensecap-p1-pro 0.7.0'));
    expect(c.phase, XfwCarryPhase.working);
    c.onResult(res('X3SEP2', c.carryId, 206,
        '120/640 blocks, missing 3, air 41/180s this hour, end ~21:40'));
    expect(c.done, 120);
    expect(c.total, 640);
    expect(c.end, '21:40');
    c.onResult(res('X3SEP2', c.carryId, 429, 'airtime: next block at 21:05'));
    expect(c.phase, XfwCarryPhase.working);
    // Someone else's result with the same r: is not the carrier's.
    c.onResult(res('X3ABCD', c.carryId, 500, 'nope'));
    expect(c.phase, XfwCarryPhase.working);
    c.onResult(res('X3SEP2', c.carryId, 200, 'X3S7S8 took 0.7.0: installing'));
    expect(c.phase, XfwCarryPhase.delivered);
    c.onResult(res('X3S7S8', c.updateId, 200, 'running 0.7.0'));
    expect(c.phase, XfwCarryPhase.done);
  });

  test('failures say what to do', () async {
    final l = FakeCarrierLink();
    final c = carry(l);
    await c.start();
    c.onResult(res('X3SEP2', c.carryId, 404, 'sensecap-p1-pro 0.7.0 not in the folder'));
    expect(c.phase, XfwCarryPhase.failed);
    expect(c.message, contains('did not find'));

    final l2 = FakeCarrierLink();
    final c2 = carry(l2);
    await c2.start();
    l2.now += XfwCarry.askWaitMs + 1;
    c2.tick();
    expect(c2.phase, XfwCarryPhase.failed);
    expect(c2.message, contains('directly'));
  });

  test('stop asks the carrier to forget it; no profile, no start', () async {
    final l = FakeCarrierLink();
    final c = carry(l);
    await c.start();
    await c.stop();
    final w = XprsPacket.parse(l.sent.last.wire)!;
    expect(w['cmd'], 'zcarry');
    expect(w['stop'], '1');
    expect(c.phase, XfwCarryPhase.cancelled);

    final l2 = FakeCarrierLink()..canSign = false;
    expect(await carry(l2).start(), isFalse);
    expect(l2.sent, isEmpty);

    // No approval in the folder: nothing is asked of the carrier.
    final l3 = FakeCarrierLink();
    final c3 = carry(l3, apv: '');
    expect(await c3.start(), isFalse);
    expect(l3.sent, isEmpty);
    expect(c3.message, contains('no approval'));
  });
}
