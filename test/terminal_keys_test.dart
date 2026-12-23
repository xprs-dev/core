/// Logging in with the private key itself: who it is, and that nothing stays.
library;

import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/terminal/terminal_keys.dart';

void main() {
  late Map<String, String> directory;
  late TerminalKeys keys;
  late String nsec, npub, me;

  setUp(() {
    directory = {};
    keys = TerminalKeys(holderOf: (c) => directory[c]);
    final k = NostrKeyGenerator.generateKeyPair(
        callsignLength: NostrCrypto.kDefaultCallsignLength);
    nsec = k.nsec;
    npub = k.npub;
    me = k.callsign;
  });

  test('a callsign is somebody, a computer account is not', () {
    directory['CT1ABC'] = npub;
    for (final n in ['x1abcd', 'X1ABCD', 'x1ab', 'x1abcde', 'ct1abc']) {
      expect(keys.isCallsign(n), isTrue, reason: n);
    }
    for (final n in ['brito', 'root', 'admin', 'pi', '', 'x1', 'x3n5k5', 'ct1xyz']) {
      expect(keys.isCallsign(n), isFalse, reason: n);
    }
  });

  test('the key is the identity, until the last session ends', () {
    expect(keys.open(nsec, me.toLowerCase()), me);
    expect(keys.scalarFor(me), isNotNull);
    expect(keys.open(' $nsec\n', me), me, reason: 'pasted with a line end');
    keys.close(me);
    expect(keys.isOpen(me), isTrue);
    keys.close(me);
    expect(keys.scalarFor(me), isNull);
  });

  test('the name typed is kept when it is this key', () {
    final pub = NostrCrypto.decodeNpub(npub);
    final longer = 'X1${NostrCrypto.deriveCallsign(pub, length: 5)}';
    expect(keys.open(nsec, longer), longer);
    directory['CT1ABC'] = npub;
    expect(keys.open(nsec, 'ct1abc'), 'CT1ABC');
    expect(keys.open(nsec, 'x1zzzz'), me, reason: 'somebody else: who it is');
  });

  test('what is no key opens nothing', () {
    for (final p in ['', 'a password', 'nsec1nonsense', '${nsec}x', npub]) {
      expect(keys.open(p, me), isNull, reason: p);
    }
  });

  test('a key searched for to derive somebody else is refused', () {
    final other = NostrKeyGenerator.generateKeyPair(
        callsignLength: NostrCrypto.kDefaultCallsignLength);
    directory[me] = other.npub;
    expect(keys.open(nsec, me), isNull);
    expect(keys.isOpen(me), isFalse);
    directory[me] = npub;
    expect(keys.open(nsec, me), me);
  });
}
