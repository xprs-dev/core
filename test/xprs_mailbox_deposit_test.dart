// Where a copy of unanswered mail is left (XPRS.md 12.8.3 step 1, 9.12).
//
// One archive the operator chose takes it, the first in reach; none in reach,
// the copy waits for whichever comes back first, and the person's archives
// keep each other in step (12.9.9). One more copy goes to a station in reach,
// the recipient's own mailbox first. Nobody gets the same message twice.
import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_copy_ledger.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_mailbox.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

void main() {
  const wire = 't:message f:X1ME d:X1YOU ts:2026-12-07_09:00:00 m:hello';
  late List<String> gave;
  late Set<String> inReach;
  late List<String> preferred;
  late List<String> recipientHolds;
  late List<String> nearby;
  late int now;
  String? state;

  setUp(() {
    XprsMailbox.instance.debugReset();
    XprsMailboxCounters.debugReset();
    XprsCopyLedger.instance.debugReset();
    gave = [];
    inReach = {};
    preferred = ['X3HOME'];
    recipientHolds = [];
    nearby = [];
    now = 1000000;
    state = null;
    XprsMailbox.instance
      ..selfCallsign = (() => 'X1ME')
      ..archivers = (() => preferred)
      ..holdersOf = ((_) => recipientHolds)
      ..nearbyArchivers = (() => nearby)
      ..canHand = ((c) => inReach.contains(c))
      ..outboxState = ((_) => state)
      ..receiptSeen = ((_) => false)
      ..onDeposited = ((_, __) {})
      ..nowMs = (() => now)
      ..sendTo = ((c, w) async {
        gave.add(c);
        return true;
      });
  });

  group('an ask', () {
    const ask = 't:command f:X1ME d:X3HOME ts:2026-12-07_09:00:00 '
        'cmd:history only:X5ROOM';
    final id = xprsIdentifier(XprsPacket.parse(ask)!);
    XprsPacket result(String r, {String d = 'X1ME'}) => XprsPacket.parse(
        't:result f:X3HOME d:$d ts:2026-12-07_09:00:01 r:$r code:404 '
        'm:try X3CAFE')!;
    Future<void> window() =>
        Future<void>.delayed(const Duration(milliseconds: 80));

    setUp(() {
      XprsMailbox.instance.depositAfter = const Duration(milliseconds: 20);
      inReach = {'X3CAFE'};
      nearby = ['X3CAFE'];
      preferred = ['X3CAFE'];
    });
    tearDown(() => XprsMailbox.instance.depositAfter =
        const Duration(seconds: 30));

    test('answered with a result is not left with anybody', () async {
      XprsMailbox.instance.armDeposit(ask);
      XprsMailbox.instance.noteResult(result(id));
      await window();
      expect(gave, isEmpty);
    });

    test('answered before it was even armed neither', () async {
      XprsMailbox.instance.noteResult(result(id));
      XprsMailbox.instance.armDeposit(ask);
      await window();
      expect(gave, isEmpty);
    });

    test('with no answer, or an answer to another, it is', () async {
      XprsMailbox.instance.armDeposit(ask);
      XprsMailbox.instance.noteResult(result('abcdef'));
      XprsMailbox.instance.noteResult(result('fedcba', d: 'X1YOU'));
      await window();
      expect(gave, ['X3CAFE']);
    });
  });

  test('at home: the chosen archiver and one more in reach', () async {
    inReach = {'X3HOME', 'X3CAFE', 'X3PARK'};
    nearby = ['X3CAFE', 'X3PARK'];
    expect(await XprsMailbox.instance.depositIfUnanswered(wire), 2);
    expect(gave, ['X3HOME', 'X3CAFE']);
  });

  test('the recipient\'s own mailbox is the one more copy', () async {
    inReach = {'X3HOME', 'X3CAFE', 'X3THEIRS'};
    nearby = ['X3CAFE'];
    recipientHolds = ['X3THEIRS'];
    await XprsMailbox.instance.depositIfUnanswered(wire);
    expect(gave, ['X3HOME', 'X3THEIRS']);
  });

  test('travelling: the copy goes to a station in reach, the chosen archiver '
      'gets its own when it is back', () async {
    inReach = {'X3HOTEL'};
    nearby = ['X3HOTEL', 'X3TRAIN'];
    expect(await XprsMailbox.instance.depositIfUnanswered(wire), 1);
    expect(gave, ['X3HOTEL'], reason: 'nothing tried into the void');
    expect(XprsMailbox.instance.waitingCount, 1);

    expect(await XprsMailbox.instance.flushWaiting(), 0,
        reason: 'still away');
    inReach.add('X3HOME');
    expect(await XprsMailbox.instance.flushWaiting(), 1);
    expect(gave, ['X3HOTEL', 'X3HOME']);
    expect(XprsMailbox.instance.waitingCount, 0);
    expect(await XprsMailbox.instance.flushWaiting(), 0);
  });

  test('the first chosen archive in reach takes it for all of them', () async {
    preferred = ['X3HOME', 'X3WORK'];
    inReach = {'X3WORK'};
    await XprsMailbox.instance.depositIfUnanswered(wire);
    expect(gave, ['X3WORK']);
    expect(XprsMailbox.instance.waitingCount, 0,
        reason: 'X3HOME is handed it by X3WORK (12.9.9)');
  });

  test('a message delivered before the archiver is back: its copy still goes',
      () async {
    await XprsMailbox.instance.depositIfUnanswered(wire);
    state = 'delivered';
    inReach.add('X3HOME');
    expect(await XprsMailbox.instance.flushWaiting(), 1,
        reason: 'the archive keeps the conversation, delivered or not');
    expect(gave, ['X3HOME']);
  });

  test('an ask answered before the archiver is back: nothing is sent',
      () async {
    const ask = 't:command f:X1ME d:X3FAR ts:2026-12-07_09:00:00 cmd:history';
    await XprsMailbox.instance.depositIfUnanswered(ask);
    state = 'delivered';
    inReach.add('X3HOME');
    expect(await XprsMailbox.instance.flushWaiting(), 0);
    expect(gave, isEmpty);
  });

  group('one archive of each person, delivered or not (2026-12-19)', () {
    test('one of mine and one of theirs, no spare with a stranger', () async {
      preferred = ['X3PHONE', 'X3HOME', 'X3WORK'];
      recipientHolds = ['X3HOME', 'X3YOURS', 'X3YOURS2'];
      nearby = ['X3CAFE'];
      inReach = {'X3PHONE', 'X3HOME', 'X3WORK', 'X3YOURS', 'X3YOURS2', 'X3CAFE'};
      state = 'delivered';
      expect(await XprsMailbox.instance.depositCopies(wire), 2);
      expect(gave, ['X3PHONE', 'X3YOURS'],
          reason: 'X3HOME is one of mine already; theirs start at X3YOURS');
      expect(XprsMailboxCounters.depositTheirs, 1);
    });

    test('the first of theirs out of reach: the next one takes it', () async {
      recipientHolds = ['X3YOURS', 'X3YOURS2'];
      inReach = {'X3HOME', 'X3YOURS2'};
      state = 'delivered';
      await XprsMailbox.instance.depositCopies(wire);
      expect(gave, ['X3HOME', 'X3YOURS2']);
    });

    test('nothing answered and none of theirs known: one spare in reach',
        () async {
      inReach = {'X3HOME', 'X3CAFE', 'X3PARK'};
      nearby = ['X3CAFE', 'X3PARK'];
      expect(await XprsMailbox.instance.depositCopies(wire), 2);
      expect(gave, ['X3HOME', 'X3CAFE']);
    });

    test('one of theirs out of reach is left to our archives', () async {
      recipientHolds = ['X3YOURS'];
      inReach = {'X3HOME'};
      expect(await XprsMailbox.instance.depositCopies(wire), 1);
      expect(gave, ['X3HOME']);
      expect(XprsMailbox.instance.waitingCount, 0);
    });

    test('only with the archives I chose: none for theirs', () async {
      recipientHolds = ['X3YOURS'];
      inReach = {'X3HOME', 'X3YOURS'};
      XprsMailbox.instance.onlyChosen = () => true;
      state = 'delivered';
      await XprsMailbox.instance.depositCopies(wire);
      expect(gave, ['X3HOME']);
    });

    test('delivered on mobile data: the copies wait for Wi-Fi', () async {
      var cellular = true;
      XprsMailbox.instance.metered = () => cellular;
      recipientHolds = ['X3YOURS'];
      inReach = {'X3HOME', 'X3YOURS'};
      state = 'delivered';
      expect(await XprsMailbox.instance.depositCopies(wire), 0);
      expect(gave, isEmpty);
      expect(XprsMailbox.instance.waitingCount, 2);
      expect(await XprsMailbox.instance.flushWaiting(), 0,
          reason: 'still on mobile data');
      cellular = false;
      expect(await XprsMailbox.instance.flushWaiting(), 2);
      expect(gave, ['X3HOME', 'X3YOURS']);
    });

    test('not answered on mobile data: the copies go at once', () async {
      XprsMailbox.instance.metered = () => true;
      inReach = {'X3HOME'};
      expect(await XprsMailbox.instance.depositCopies(wire), 1);
      expect(gave, ['X3HOME']);
    });

    test('a group post goes to nobody personal archives', () async {
      // Group traffic (d:X5, folders included) is kept by the archives the
      // group named, not by the writer or a member (10.9).
      inReach = {'X3HOME', 'X3YOURS'};
      recipientHolds = ['X3YOURS'];
      XprsMailbox.instance.armDeposit(
          't:message f:X1ME d:X5GRUP ts:2026-12-07_09:00:00 m:hello all');
      XprsMailbox.instance.armDeposit('t:message f:X1ME d:X1YOU '
          'ts:2026-12-07_09:00:00 m:carried via:X2KARMA');
      await Future<void>.delayed(Duration.zero);
      expect(gave, isEmpty);
    });

    test('an archive that refuses the copy: the next one takes it', () async {
      preferred = ['X3HOME', 'X3WORK'];
      inReach = {'X3HOME', 'X3WORK'};
      XprsMailbox.instance.sendTo = (c, w) async {
        if (c == 'X3HOME') return false;
        gave.add(c);
        return true;
      };
      expect(await XprsMailbox.instance.depositCopies(wire), 1);
      expect(gave, ['X3WORK']);
      expect(XprsMailboxCounters.depositFailed, 1);
      expect(XprsMailbox.instance.waitingCount, 0);
    });

    test('every archive refuses: the copy waits and goes later', () async {
      preferred = ['X3HOME', 'X3WORK'];
      inReach = {'X3HOME', 'X3WORK'};
      var refuse = true;
      XprsMailbox.instance.sendTo = (c, w) async {
        if (refuse) return false;
        gave.add(c);
        return true;
      };
      expect(await XprsMailbox.instance.depositCopies(wire), 0);
      expect(XprsMailboxCounters.depositFailed, 2);
      refuse = false;
      expect(await XprsMailbox.instance.flushWaiting(), 1);
      expect(gave, ['X3HOME'], reason: 'one takes it; the other drops it');
      expect(XprsMailbox.instance.waitingCount, 0);
    });

    test('every archive down and the device offline: nothing is lost',
        () async {
      preferred = ['X3HOME', 'X3WORK'];
      recipientHolds = ['X3YOURS'];
      inReach = {};
      for (var i = 0; i < 5; i++) {
        await XprsMailbox.instance.depositCopies(
            't:message f:X1ME d:X1YOU ts:2026-12-07_09:00:0$i m:n$i');
      }
      expect(gave, isEmpty);
      expect(XprsMailbox.instance.waitingCount, 10,
          reason: 'five messages, each waiting at both chosen archives');
      inReach = {'X3WORK'};
      expect(await XprsMailbox.instance.flushWaiting(), 5,
          reason: 'whichever comes back first takes them');
      expect(gave.toSet(), {'X3WORK'});
      inReach = {'X3HOME', 'X3WORK'};
      expect(await XprsMailbox.instance.flushWaiting(), 0,
          reason: 'X3HOME is handed them by X3WORK (12.9.9)');
      expect(XprsMailbox.instance.waitingCount, 0);
    });

    test('the same message is never given twice, however often it is sent',
        () async {
      inReach = {'X3HOME'};
      await XprsMailbox.instance.depositCopies(wire);
      await XprsMailbox.instance.depositCopies(wire);
      XprsMailbox.instance.armDeposit(wire);
      await Future<void>.delayed(Duration.zero);
      expect(gave, ['X3HOME']);
    });

    test('the waiting list is bounded: the oldest copy goes first', () async {
      inReach = {};
      for (var i = 0; i < XprsMailbox.waitingMax + 3; i++) {
        await XprsMailbox.instance.depositCopies(
            't:message f:X1ME d:X1YOU ts:2026-12-07_09:00:00 m:n$i');
      }
      expect(XprsMailbox.instance.waitingCount, XprsMailbox.waitingMax);
    });

    test('a message is deposited as soon as it is sent', () async {
      inReach = {'X3HOME'};
      XprsMailbox.instance.armDeposit(wire);
      await Future<void>.delayed(Duration.zero);
      expect(gave, ['X3HOME']);
    });
  });

  test('a copy waiting longer than three days is not sent', () async {
    await XprsMailbox.instance.depositIfUnanswered(wire);
    now += const Duration(days: 3, minutes: 1).inMilliseconds;
    inReach.add('X3HOME');
    expect(await XprsMailbox.instance.flushWaiting(), 0);
    expect(gave, isEmpty);
  });

  test('a station that has it already (Bluetooth, LAN) is not given it again',
      () async {
    inReach = {'X3HOME', 'X3CAFE'};
    nearby = ['X3CAFE'];
    XprsCopyLedger.instance.note('a1b2c3', 'X3HOME');
    XprsCopyLedger.instance.note('a1b2c3', 'X3CAFE');
    await XprsMailbox.instance.depositIfUnanswered(wire, id: 'a1b2c3');
    expect(gave, isEmpty);
  });

  test('no archiver chosen and none in reach: counted, nothing sent',
      () async {
    preferred = [];
    expect(await XprsMailbox.instance.depositIfUnanswered(wire), 0);
    expect(XprsMailboxCounters.depositNoArchiver, 1);
  });

  group('XprsCopyLedger', () {
    test('remembers who has what, bounded', () {
      final l = XprsCopyLedger.instance;
      l.note('m1', 'x3a');
      expect(l.has('m1', 'X3A'), isTrue);
      expect(l.has('m1', 'X3B'), isFalse);
      for (var i = 0; i < XprsCopyLedger.maxIds + 5; i++) {
        l.note('n$i', 'X3A');
      }
      expect(l.has('m1', 'X3A'), isFalse, reason: 'oldest forgotten');
    });

    test('a station\'s hourly share of Bluetooth copies', () {
      final l = XprsCopyLedger.instance;
      for (var i = 0; i < XprsCopyLedger.bluetoothPerHour; i++) {
        expect(l.bluetoothRoom('X1NEAR', 0), isTrue);
        l.countBluetooth('X1NEAR', 0);
      }
      expect(l.bluetoothRoom('X1NEAR', 1000), isFalse);
      expect(l.bluetoothRoom('X1OTHER', 1000), isTrue);
      expect(l.bluetoothRoom('X1NEAR', 3600001), isTrue, reason: 'next hour');
    });
  });

  group('mail to an e-mail address waits for its gateway (2026-12-22)', () {
    const mail = 't:message f:X1ME d:tom@example.net '
        'ts:2026-12-22_08:00:00 relay:X3GATE x:sealed';

    test('written offline, it goes when the gateway is back', () async {
      preferred = [];
      recipientHolds = ['X3GATE'];
      XprsMailbox.instance.armDeposit(mail);
      await Future<void>.delayed(Duration.zero);
      expect(gave, isEmpty, reason: 'nothing in reach');
      expect(XprsMailbox.instance.waitingCount, 1,
          reason: 'it was told "Sent."; the copy must not be lost');
      inReach.add('X3GATE');
      expect(await XprsMailbox.instance.flushWaiting(), 1);
      expect(gave, ['X3GATE']);
    });

    test('online, the gateway takes it at once', () async {
      preferred = [];
      recipientHolds = ['X3GATE'];
      inReach = {'X3GATE'};
      XprsMailbox.instance.armDeposit(mail);
      await Future<void>.delayed(Duration.zero);
      expect(gave, ['X3GATE']);
    });

    test('the gateway is also a chosen archive: it still gets its own copy',
        () async {
      // Found on TANK2: the phone's chosen archives were X3XZTZ, X3N5K5 and
      // X3PTZM, X3N5K5 also the gateway. One side, one copy: another
      // archive back first took it, and the gateway's wait was dropped.
      preferred = ['X3HOME', 'X3GATE'];
      recipientHolds = ['X3GATE'];
      XprsMailbox.instance.armDeposit(mail);
      await Future<void>.delayed(Duration.zero);
      expect(gave, isEmpty);
      inReach.add('X3HOME'); // another chosen archive is back first
      await XprsMailbox.instance.flushWaiting();
      expect(gave, ['X3HOME']);
      inReach.add('X3GATE');
      await XprsMailbox.instance.flushWaiting();
      expect(gave, ['X3HOME', 'X3GATE'],
          reason: 'only the gateway writes the mail out');
    });

    test('online, a chosen archive and the gateway each take one', () async {
      preferred = ['X3HOME', 'X3GATE'];
      recipientHolds = ['X3GATE'];
      inReach = {'X3HOME', 'X3GATE'};
      XprsMailbox.instance.armDeposit(mail);
      await Future<void>.delayed(Duration.zero);
      expect(gave.toSet(), {'X3HOME', 'X3GATE'});
    });
  });
}

