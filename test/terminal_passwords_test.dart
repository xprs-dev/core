/// A password instead of the nsec: the rule for one, how the key is locked,
/// and what guessing costs.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/terminal/terminal_passwords.dart';

void main() {
  late TerminalPasswords p;
  late Map<String, Map<String, dynamic>> store;
  late int now;
  late String nsec, me;
  late BigInt scalar;
  var pepper = Uint8List.fromList(List.generate(32, (i) => i));
  const good = 'Harbour#42x';

  setUp(() {
    store = {};
    now = 1800000000000;
    pepper = Uint8List.fromList(List.generate(32, (i) => i));
    p = TerminalPasswords()
      ..logN = 4
      ..nowMs = (() => now)
      ..pepper = (() => pepper)
      ..count = (() => store.length)
      ..read = ((c) => store[c])
      ..write = (c, e) => e == null ? store.remove(c) : store[c] = e;
    final k = NostrKeyGenerator.generateKeyPair(
        callsignLength: NostrCrypto.kDefaultCallsignLength);
    nsec = k.nsec;
    me = k.callsign;
    scalar = BigInt.parse(NostrCrypto.decodeNsec(nsec), radix: 16);
  });

  test('the rule: 8 characters, an uppercase letter, a number, a special one',
      () {
    for (final (pw, why) in [
      ('Ab1!xyz', 'at least 8'),
      ('harbour#42', 'uppercase'),
      ('Harbour#xx', 'number'),
      ('Harbour42x', 'special'),
      ('Password1!', 'easy to guess'),
      ('Qwerty123!', 'easy to guess'),
      ('Aaaa1111!', 'easy to guess'),
      ('Harbour#42é', 'every keyboard'),
      ('${me.toLowerCase()}#A1x', 'callsign'),
      ('A1#${'x' * 70}', 'at most'),
    ]) {
      expect(TerminalPasswords.faultOf(pw, me), contains(why), reason: pw);
    }
    expect(TerminalPasswords.faultOf(good, me), isNull);
    expect(TerminalPasswords.faultOf('Tr0ub4dor&3 horse', me), isNull);
  });

  test('repeated until it is longer than 50 characters, six ways to do it',
      () {
    expect(TerminalPasswords.repeats(8), [7, 8, 9, 10, 11, 12]);
    expect(TerminalPasswords.repeats(30), [2, 3, 4, 5, 6, 7]);
    expect(TerminalPasswords.repeats(64), [1, 2, 3, 4, 5, 6]);
    for (var n = TerminalPasswords.passwordMin;
        n <= TerminalPasswords.passwordMax;
        n++) {
      final r = TerminalPasswords.repeats(n);
      expect(r, hasLength(TerminalPasswords.counts));
      expect(n * r.first, greaterThanOrEqualTo(50));
      // Every way that was drawn before (50 to 100 characters) still opens.
      for (var k = 1; k * n <= 100; k++) {
        if (k * n >= 50) expect(r, contains(k), reason: '$n x $k');
      }
    }
  });

  test('the password opens the key, and the store holds neither', () async {
    expect(await p.set(me, scalar, good), isNull);
    expect(p.has(me), isTrue);
    final kept = jsonEncode(store);
    expect(kept, isNot(contains(nsec)));
    expect(kept, isNot(contains(NostrCrypto.decodeNsec(nsec))));
    expect(kept, isNot(contains(good)));
    expect(kept, isNot(contains('ncryptsec')), reason: 'locked once more');
    expect((await p.unlock(me.toLowerCase(), good)).nsec, nsec);
    // Whatever number of repeats was drawn.
    for (var i = 0; i < 8; i++) {
      await p.set(me, scalar, good);
      expect((await p.unlock(me, good)).nsec, nsec);
    }
  });

  test('a password that breaks the rule is not set', () async {
    expect(await p.set(me, scalar, 'password'), isNotNull);
    expect(p.has(me), isFalse);
  });

  test('a wrong password and a callsign with none are answered alike',
      () async {
    await p.set(me, scalar, good);
    final a = await p.unlock(me, 'Harbour#42y');
    final b = await p.unlock('X1NONE', 'Harbour#42y');
    expect([a.nsec, a.wait], [null, Duration.zero]);
    expect([b.nsec, b.wait], [null, Duration.zero]);
    // And both are held back alike afterwards.
    expect((await p.unlock(me, good)).wait, greaterThan(Duration.zero));
    expect((await p.unlock('X1NONE', good)).wait, greaterThan(Duration.zero));
    now += GuessGate.fastSpacingMs;
    expect((await p.unlock(me, good)).nsec, nsec);
  });

  test('what cannot be a password is not counted', () async {
    await p.set(me, scalar, good);
    for (final t in ['', 'short', 'x' * 80]) {
      expect((await p.unlock(me, t)).nsec, isNull);
    }
    expect((await p.unlock(me, good)).nsec, nsec);
  });

  test('guesses slow down, then lock the password for hours', () async {
    await p.set(me, scalar, good);
    for (var i = 0; i < GuessGate.fastTries; i++) {
      expect(
          (await p.unlock(me, 'Wrong#Guess$i', peer: '10.0.0.$i')).wait,
          Duration.zero);
      now += GuessGate.fastSpacingMs;
    }
    expect((await p.unlock(me, good)).wait,
        greaterThan(const Duration(seconds: 50)));
    for (var i = GuessGate.fastTries; i < GuessGate.lockAfter; i++) {
      now += GuessGate.slowEvery.inMilliseconds;
      await p.unlock(me, 'Wrong#Guess$i', peer: '10.0.1.$i');
    }
    now += GuessGate.slowEvery.inMilliseconds;
    final r = await p.unlock(me, good);
    expect(r.nsec, isNull);
    expect(r.wait, greaterThan(const Duration(hours: 5)));
    // A new instance on the same store: the count outlived the restart.
    final again = TerminalPasswords()
      ..logN = 4
      ..nowMs = (() => now)
      ..pepper = (() => pepper)
      ..read = ((c) => store[c])
      ..write = (c, e) => e == null ? store.remove(c) : store[c] = e;
    expect((await again.unlock(me, good)).wait,
        greaterThan(const Duration(hours: 5)));
    now += GuessGate.lockFor.inMilliseconds;
    expect((await p.unlock(me, good)).nsec, nsec);
  });

  test('one address guessing at many callsigns is held back', () async {
    for (var i = 0; i < TerminalPasswords.perPeer; i++) {
      expect(
          (await p.unlock('X1AA$i', 'Wrong#Guess1', peer: '9.9.9.9')).wait,
          Duration.zero);
    }
    expect((await p.unlock('X1ZZZZ', 'Wrong#Guess1', peer: '9.9.9.9')).wait,
        greaterThan(const Duration(minutes: 50)));
    expect((await p.unlock('X1ZZZZ', 'Wrong#Guess1', peer: '9.9.9.8')).wait,
        Duration.zero);
  });

  test('the store without the secret of the station opens nothing', () async {
    await p.set(me, scalar, good);
    pepper = Uint8List(32);
    expect((await p.unlock(me, good)).nsec, isNull);
    p.pepper = () => null;
    expect(await p.set(me, scalar, good), contains('keeps no passwords'));
  });

  test('removed: nothing is kept and the password opens nothing', () async {
    await p.set(me, scalar, good);
    p.remove(me);
    expect(p.has(me), isFalse);
    expect(jsonEncode(store), isNot(contains('box')));
    expect((await p.unlock(me, good)).nsec, isNull);
  });

  test('a key that is not the one the password was set for is refused',
      () async {
    await p.set(me, scalar, good);
    store[me] = {...store[me]!, 'npub': 'npub1other'};
    expect((await p.unlock(me, good)).nsec, isNull);
  });

  test('waits in words', () {
    expect(TerminalPasswords.waitWords(const Duration(hours: 5, minutes: 59)),
        '6 h');
    expect(TerminalPasswords.waitWords(const Duration(seconds: 61)), '2 min');
    expect(TerminalPasswords.waitWords(const Duration(seconds: 20)), '20 s');
  });
}
