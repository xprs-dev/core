import 'dart:convert';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/terminal/terminal_keys.dart';

/// A cheap stand-in for Argon2id: the gate and the locks are what is tested
/// here, not the cost of the derivation.
Future<Uint8List> fastDerive(String pin, Uint8List salt) async {
  final out = Uint8List(32);
  final b = utf8.encode(pin);
  for (var i = 0; i < 32; i++) {
    out[i] = (b[i % b.length] ^ salt[i % salt.length] ^ i) & 0xff;
  }
  return out;
}

void main() {
  late TerminalKeys keys;
  late Map<String, Map<String, dynamic>> store;
  late int now;
  late String nsec, npub, call;

  setUp(() {
    store = {};
    now = 1_000_000_000;
    keys = TerminalKeys.forTest()
      ..read = ((c) => store[c])
      ..write = ((c, e) => e == null ? store.remove(c) : store[c] = e)
      ..pepper = (() => Uint8List.fromList(List.generate(32, (i) => i)))
      ..nowMs = (() => now)
      ..derive = fastDerive;
    final k = NostrKeyGenerator.generateKeyPair(
        callsignLength: NostrCrypto.kDefaultCallsignLength);
    nsec = k.nsec;
    npub = k.npub;
    call = NostrKeyGenerator.deriveMobileCallsign(npub,
        length: NostrCrypto.kDefaultCallsignLength);
  });

  Future<void> enrol({bool telnet = false, List<String> ssh = const []}) async {
    final sealed =
        await TerminalKeys.sealWithPin(nsec, '12345678', derive: fastDerive);
    expect(keys.enrol(call, npub, sealed, sshKeys: ssh, telnet: telnet), isTrue);
  }

  test('the archive keeps no nsec in the clear', () async {
    await enrol();
    expect(jsonEncode(store), isNot(contains(nsec)));
    expect(jsonEncode(store), isNot(contains(NostrCrypto.decodeNsec(nsec))));
  });

  test('the right PIN opens the key, the publisher can sign, close wipes',
      () async {
    await enrol();
    expect(keys.scalarFor(call), isNull);
    final r = await keys.unlock(call, '12345678', door: 'ssh');
    expect(r.outcome, TerminalUnlock.opened);
    expect(keys.scalarFor(call), isNotNull);
    // Two sessions of one person: the key stays until the last one closes.
    await keys.unlock(call, '12345678', door: 'ssh');
    keys.close(call);
    expect(keys.isOpen(call), isTrue);
    keys.close(call);
    expect(keys.scalarFor(call), isNull);
  });

  test('a wrong PIN is counted and refused', () async {
    await enrol();
    final r = await keys.unlock(call, '87654321', door: 'ssh');
    expect(r.outcome, TerminalUnlock.wrong);
    expect(keys.scalarFor(call), isNull);
    expect(keys.entry(call)!.gate.fails, 1);
  });

  test('not eight digits is never counted', () async {
    await enrol();
    for (final p in ['1234', '1234567a', '123456789', '']) {
      expect((await keys.unlock(call, p, door: 'ssh')).outcome,
          TerminalUnlock.malformed);
    }
    expect(keys.entry(call)!.gate.clear, isTrue);
  });

  test('guesses slow down, then lock for six hours, then count again',
      () async {
    await enrol();
    // A try straight after a failure waits.
    await keys.unlock(call, '00000001', door: 'ssh');
    var r = await keys.unlock(call, '00000002', door: 'ssh');
    expect(r.outcome, TerminalUnlock.wait);
    expect(r.wait.inMilliseconds, PinGate.fastSpacingMs);
    // Five fast tries, then one a minute.
    for (var i = 2; i <= PinGate.fastTries; i++) {
      now += PinGate.fastSpacingMs;
      expect((await keys.unlock(call, '0000000$i', door: 'ssh')).outcome,
          TerminalUnlock.wrong);
    }
    now += PinGate.fastSpacingMs;
    r = await keys.unlock(call, '00000099', door: 'ssh');
    expect(r.outcome, TerminalUnlock.wait);
    for (var i = PinGate.fastTries + 1; i <= PinGate.lockAfter; i++) {
      now += PinGate.slowEvery.inMilliseconds;
      expect((await keys.unlock(call, '000000${i + 10}', door: 'ssh')).outcome,
          TerminalUnlock.wrong);
    }
    // Locked: even the right PIN waits.
    now += PinGate.slowEvery.inMilliseconds;
    r = await keys.unlock(call, '12345678', door: 'telnet-or-ssh');
    expect(r.outcome, TerminalUnlock.wait);
    expect(r.wait.inHours, greaterThanOrEqualTo(5));
    // A new PIN from the phone is no way round it.
    await enrol();
    expect((await keys.unlock(call, '12345678', door: 'ssh')).outcome,
        TerminalUnlock.wait);
    // After the lock the right PIN opens and clears the count.
    now += PinGate.lockFor.inMilliseconds;
    expect((await keys.unlock(call, '12345678', door: 'ssh')).outcome,
        TerminalUnlock.opened);
    expect(keys.entry(call)!.gate.clear, isTrue);
  });

  test('the lock is kept in the store, so a restart forgets nothing',
      () async {
    await enrol();
    await keys.unlock(call, '00000001', door: 'ssh');
    final again = TerminalKeys.forTest()
      ..read = ((c) => store[c])
      ..write = ((c, e) => e == null ? store.remove(c) : store[c] = e)
      ..pepper = keys.pepper
      ..nowMs = (() => now)
      ..derive = fastDerive;
    expect((await again.unlock(call, '12345678', door: 'ssh')).outcome,
        TerminalUnlock.wait);
  });

  test('Telnet takes a PIN only from people who allowed it', () async {
    await enrol();
    expect((await keys.unlock(call, '12345678', door: 'telnet')).outcome,
        TerminalUnlock.doorClosed);
    expect(keys.entry(call)!.gate.clear, isTrue);
    await enrol(telnet: true);
    expect((await keys.unlock(call, '12345678', door: 'telnet')).outcome,
        TerminalUnlock.opened);
  });

  test('without the pepper the blob opens for nobody', () async {
    await enrol();
    keys.pepper = () => Uint8List.fromList(List.filled(32, 7));
    expect((await keys.unlock(call, '12345678', door: 'ssh')).outcome,
        TerminalUnlock.wrong);
    keys.pepper = () => null;
    expect(
        keys.enrol(call, npub,
            await TerminalKeys.sealWithPin(nsec, '12345678', derive: fastDerive)),
        isFalse);
  });

  test('a key that is not the enrolled person never opens', () async {
    final other = NostrKeyGenerator.generateKeyPair(
        callsignLength: NostrCrypto.kDefaultCallsignLength);
    final sealed = await TerminalKeys.sealWithPin(other.nsec, '12345678',
        derive: fastDerive);
    keys.enrol(call, npub, sealed);
    expect((await keys.unlock(call, '12345678', door: 'ssh')).outcome,
        TerminalUnlock.wrong);
  });

  test('SSH keys are matched without their comment', () async {
    await enrol(ssh: ['ssh-ed25519 AAAAC3NzaKEY1 me@laptop']);
    expect(keys.sshKeyKnown(call, 'ssh-ed25519 AAAAC3NzaKEY1'), isTrue);
    expect(keys.sshKeyKnown(call, 'ssh-ed25519 AAAAC3NzaKEY2 me@laptop'),
        isFalse);
    expect(keys.sshKeyKnown('X1NOBODY', 'ssh-ed25519 AAAAC3NzaKEY1'), isFalse);
  });

  test('the phone may lift a lock, and forget ends access', () async {
    await enrol();
    await keys.unlock(call, '00000001', door: 'ssh');
    keys.lift(call);
    expect((await keys.unlock(call, '12345678', door: 'ssh')).outcome,
        TerminalUnlock.opened);
    keys.forget(call);
    expect(keys.scalarFor(call), isNull);
    expect(keys.enrolled(call), isFalse);
  });

  test('the real Argon2id round trip (slow, once)', () async {
    final sealed = await TerminalKeys.sealWithPin(nsec, '24681357');
    // The default derive: Argon2id on its own isolate.
    final real = TerminalKeys.forTest()
      ..read = ((c) => store[c])
      ..write = ((c, e) => e == null ? store.remove(c) : store[c] = e)
      ..pepper = keys.pepper
      ..nowMs = (() => now);
    real.enrol(call, npub, sealed);
    expect((await real.unlock(call, '24681357', door: 'ssh')).outcome,
        TerminalUnlock.opened);
  }, timeout: const Timeout(Duration(minutes: 2)));
}
