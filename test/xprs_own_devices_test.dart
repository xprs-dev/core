// The person's other devices (XprsOwnDevices): what one of them said is
// kept by the others, and they keep one archiver list.
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_own_devices.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';

void main() {
  final me = BigInt.parse('c3' * 32, radix: 16);
  final other = BigInt.parse('d4' * 32, radix: 16);
  final Uint8List myPub = XprsCrypto.publicKeyXOnly(me);
  const call = 'X1ME';
  final o = XprsOwnDevices.instance;
  late Set<String> held;
  late List<String> kept, list;
  late int chosen, declared;
  late List<int?> setAt;

  XprsPacket signed(Map<String, String?> f, {BigInt? by}) =>
      xprsSign(XprsPacket.of({'f': call, ...f}), by ?? me);

  setUp(() {
    o.resetForTest();
    held = {};
    kept = [];
    list = ['X3N5K5'];
    chosen = 0;
    declared = 0;
    setAt = [];
    o
      ..held = held.contains
      ..ownKey = (() => myPub)
      ..deviceX3 = (() => 'X3PHON')
      ..keep = ((p, _) => kept.add(p['m'] ?? ''))
      ..list = (() => list)
      ..chosenAt = (() => chosen)
      ..setList = (before, after, at) {
        list = after;
        if (at != null) chosen = at;
        setAt.add(at);
        if (after.join(',') != before.join(',')) declared++;
      }
      ..declare = (() => declared++);
  });

  test('a status from another device of mine is kept; my own echo is not', () {
    final echo = signed({'t': 'status', 'ts': '2026-12-11_10:00:00', 'm': 'echo'});
    held.add(xprsIdentifier(echo));
    o.heard(echo, bearer: 'lan');
    final fromDesk =
        signed({'t': 'status', 'ts': '2026-12-11_10:01:00', 'm': 'from the desk'});
    o.heard(fromDesk, bearer: 'rns');
    o.heard(fromDesk, bearer: 'lan'); // the same, on a second bearer
    expect(kept, ['from the desk']);
  });

  test('a packet under my callsign not signed by my key is not kept', () {
    o.heard(signed({'t': 'status', 'ts': '2026-12-11_10:02:00', 'm': 'forged'}, by: other),
        bearer: 'rns');
    o.heard(XprsPacket.of({'t': 'status', 'f': call, 'ts': '2026-12-11_10:03:00', 'm': 'bare'}),
        bearer: 'rns');
    expect(kept, isEmpty);
    expect(o.notSigned, 2);
  });

  test('mail I wrote on another device is kept; presence is not', () {
    o.heard(signed({'t': 'message', 'd': 'X1YOU', 'ts': '2026-12-11_10:04:00', 'm': 'hi'}),
        bearer: 'rns');
    o.heard(signed({'t': 'observation', 'ts': '2026-12-11_10:05:00'}), bearer: 'lan');
    o.heard(signed({'t': 'receipt', 'd': 'X1YOU', 'r': 'abcdef', 's': 'ack'}), bearer: 'lan');
    expect(kept, ['hi']);
  });

  test('a letter to an e-mail address is shown, and kept once somebody took it', () {
    final letter = signed({'t': 'message', 'd': 'ann@example.org',
        'ts': '2026-12-11_10:06:00', 'relay': 'X3GW', 'm': 'letter'});
    var there = false;
    final shown = <String>[];
    o.letter = (p, _) {
      if (there) shown.add(p['m'] ?? '');
      return there;
    };
    addTearDown(() => o.letter = (_, _) => true);
    o.heard(letter, bearer: 'rns');
    expect(kept, isEmpty);
    there = true;
    o.heard(letter, bearer: 'rns');
    o.heard(letter, bearer: 'lan');
    expect(shown, ['letter']);
    expect(kept, ['letter']);
  });

  test('an ask to this device\'s X3 from another device of mine is answered', () {
    final answered = <String>[];
    o.answer = (p, bearer) => answered.add('${p['only']} $bearer');
    o.heard(
        signed({'t': 'command', 'd': 'X3PHON', 'ts': '2026-12-11_10:11:00',
            'cmd': 'history', 'only': call}),
        bearer: 'lan', answerOn: 'lan');
    // Asked of somebody else (my own ask's echo), or not signed by me: not mine to answer.
    o.heard(
        signed({'t': 'command', 'd': 'X3N5K5', 'ts': '2026-12-11_10:12:00',
            'cmd': 'history', 'only': call}),
        bearer: 'lan');
    o.heard(
        signed({'t': 'command', 'd': 'X3PHON', 'ts': '2026-12-11_10:13:00',
            'cmd': 'history', 'only': call}, by: other),
        bearer: 'lan');
    expect(answered, ['$call lan']);
    expect(kept, isEmpty);
  });

  test('a list chosen later on another device replaces mine', () {
    chosen = 1000;
    o.heard(
        signed({
          't': 'mailbox', 'ts': '2026-12-11_10:06:00',
          'hold': 'X3DESK,X3PHON,X3ARCH', 'since': '2026-12-11_09:00:00',
        }),
        bearer: 'lan');
    expect(list, ['X3DESK', 'X3ARCH']);
    expect(chosen, DateTime.utc(2026, 12, 11, 9).millisecondsSinceEpoch ~/ 1000);
    expect(declared, 1); // the list changed: it is declared again
  });

  test('an older choice does not replace mine; a default is merged', () {
    chosen = DateTime.utc(2026, 12, 11, 12).millisecondsSinceEpoch ~/ 1000;
    o.heard(
        signed({
          't': 'mailbox', 'ts': '2026-12-11_10:07:00',
          'hold': 'X3DESK,X3OLD', 'since': '2026-12-01_00:00:00',
        }),
        bearer: 'lan');
    expect(list, ['X3N5K5', 'X3DESK', 'X3OLD']);
    expect(setAt, [null]);
    o.heard(signed({'t': 'mailbox', 'ts': '2026-12-11_10:08:00', 'hold': 'X3NEW'}),
        bearer: 'lan');
    expect(list, ['X3N5K5', 'X3DESK', 'X3OLD', 'X3NEW']);
  });

  test('a device that does not name mine yet hears mine again', () {
    list = ['X3DESK'];
    o.heard(signed({'t': 'mailbox', 'ts': '2026-12-11_10:09:00', 'hold': 'X3DESK'}),
        bearer: 'lan');
    expect(list, ['X3DESK']);
    expect(declared, 1);
    o.heard(signed({'t': 'mailbox', 'ts': '2026-12-11_10:10:00', 'hold': 'X3DESK,X3PHON'}),
        bearer: 'lan');
    expect(declared, 1); // it knows us: nothing to say
  });
}
