/// The terminal doors as their owner and their users meet them: enrolment
/// here and at another archive, who is let in, and a real Telnet login.
@TestOn('linux')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/platform/key_value_store.dart';
import 'package:xprs_core/src/services/bridges/terminal/xprs_terminal.dart';
import 'package:xprs_core/src/services/station/station_api.dart';
import 'package:xprs_core/src/services/terminal/terminal_doors_io.dart';
import 'package:xprs_core/src/services/terminal/terminal_keys.dart';

Future<Uint8List> fastDerive(String pin, Uint8List salt) async =>
    Uint8List.fromList(List.generate(
        32, (i) => pin.codeUnitAt(i % pin.length) ^ salt[i % salt.length] ^ i));

typedef Person = ({String call, String npub, String nsec});

Person newPerson() {
  final k = NostrKeyGenerator.generateKeyPair(
      callsignLength: NostrCrypto.kDefaultCallsignLength);
  return (
    call: NostrKeyGenerator.deriveMobileCallsign(k.npub,
            length: NostrCrypto.kDefaultCallsignLength)
        .toUpperCase(),
    npub: k.npub,
    nsec: k.nsec
  );
}

class Machine {
  Machine(this.dir, this.call, {this.person, this.visit}) {
    keys = TerminalKeys.forTest()..derive = fastDerive;
    t = XprsTerminal(
      doors: TerminalDoors.forTest(dir, keys),
      settings: store,
      person: () => person,
      device: () => call,
      visit: visit,
      admits: (_) => true,
      owners: () => [if (person != null) person!.call],
      seal: (nsec, pin) =>
          TerminalKeys.sealWithPassword(nsec, pin, derive: fastDerive),
    );
  }
  final String dir, call;
  Person? person;
  final Future<StationVisit?> Function(String)? visit;
  final store = MemoryKeyValueStore();
  late final TerminalKeys keys;
  late final XprsTerminal t;
}

Future<int> freePort() async {
  final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final p = s.port;
  await s.close();
  return p;
}

const sshLine =
    'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4f me@laptop';

void main() {
  late Directory dir;
  setUp(() async => dir = await Directory.systemTemp.createTemp('xprs_term_'));
  tearDown(() => dir.delete(recursive: true));

  test('off by default: nothing is opened or written', () async {
    final m = Machine('${dir.path}/t', 'X3PHONE', person: newPerson());
    await m.t.apply();
    expect(m.t.state()['ssh'],
        {'on': false, 'port': 2222, 'open': 0, 'error': '', 'fingerprint': ''});
    expect((m.t.state()['telnet'] as Map)['port'], 2323);
    expect(Directory('${dir.path}/t').existsSync(), isFalse);
  });

  test('the owner opens SSH, moves the port, closes it', () async {
    final m = Machine('${dir.path}/t', 'X3PHONE', person: newPerson());
    final a = await freePort(), b = await freePort();
    expect(await m.t.act({'action': 'terminal.ssh', 'port': 22}),
        'a port from 1024 to 65535');
    expect(await m.t.act({'action': 'terminal.ssh', 'on': true, 'port': '$a'}),
        isNull);
    expect(m.t.doors.sshPort, a);
    final fp = m.t.doors.sshFingerprint;
    expect(await m.t.act({'action': 'terminal.ssh', 'port': b}), isNull);
    expect(m.t.doors.sshPort, b);
    expect(m.t.doors.sshFingerprint, fp, reason: 'the host key stays');
    expect(await m.t.act({'action': 'terminal.telnet', 'on': true, 'port': b}),
        contains('different ports'));
    expect(await m.t.act({'action': 'terminal.ssh', 'on': false}), isNull);
    expect(m.t.doors.sshPort, 0);
    final mode = (await File('${dir.path}/t/pepper').stat()).mode & 0x1ff;
    expect(mode.toRadixString(8), '600');
    await m.t.doors.close();
  });

  test('a port in use is said, and opens once it is free', () async {
    final m = Machine('${dir.path}/t', 'X3PHONE', person: newPerson());
    final busy = await ServerSocket.bind(InternetAddress.anyIPv6, 0);
    final why = await m.t
        .act({'action': 'terminal.ssh', 'on': true, 'port': busy.port});
    expect(why, isNotEmpty);
    expect((m.t.state()['ssh'] as Map)['error'], why);
    final port = busy.port;
    await busy.close();
    await m.t.apply();
    expect(m.t.doors.sshPort, port);
    expect((m.t.state()['ssh'] as Map)['error'], '');
    await m.t.doors.close();
  });

  test('the owner list: refused text, who enters, the owner always', () async {
    final me = newPerson();
    final m = Machine('${dir.path}/t', 'X3PHONE', person: me);
    expect(m.t.mayEnter('X1OTHER'), isTrue);
    expect(await m.t.act({'action': 'terminal.allow', 'callsigns': 'X1!!, x'}),
        'not a callsign');
    expect(
        await m.t.act(
            {'action': 'terminal.allow', 'callsigns': 'x1anna, X1WATT\nx1anna'}),
        isNull);
    expect(m.t.allowed, ['X1ANNA', 'X1WATT']);
    expect(m.t.mayEnter('x1anna'), isTrue);
    expect(m.t.mayEnter('X1OTHER'), isFalse);
    expect(m.t.mayEnter(me.call), isTrue);
  });

  test('enrol on this device, then log in over Telnet', () async {
    final me = newPerson();
    final m = Machine('${dir.path}/t', 'X3PHONE', person: me);
    final port = await freePort();
    await m.t.act({'action': 'terminal.telnet', 'on': true, 'port': port});
    expect(await m.t.act({'action': 'terminal.enrol', 'password': '1234'}),
        startsWith('the password is 8 to 64'));
    expect(
        await m.t.act({
          'action': 'terminal.enrol',
          'password': '24681357',
          'ssh_keys': 'not a key',
        }),
        'not an SSH key we take');
    expect(
        await m.t.act({
          'action': 'terminal.enrol',
          'password': '24681357',
          'ssh_keys': sshLine,
          'telnet': true,
        }),
        isNull);
    expect((m.t.state()['access'] as List).single['archive'], 'X3PHONE');
    expect(m.keys.sshKeyKnown(me.call, sshLine), isTrue);
    expect(jsonEncode(m.store.getString('door.mine')), isNot(contains('246')));

    final s = await Socket.connect('127.0.0.1', port);
    final out = BytesBuilder();
    final done = Completer<void>();
    s.listen(out.add, onDone: done.complete);
    // As a client would: refuse nothing, say the size, type ahead.
    s.add([255, 253, 1, 255, 253, 3, 255, 251, 31]);
    s.add([255, 250, 31, 0, 132, 0, 43, 255, 240]);
    s.add('${me.call.toLowerCase()}\r\u000024681357\r\u0000pwd\r\u0000'.codeUnits);
    for (var i = 0; i < 50 && !m.keys.isOpen(me.call); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(m.keys.isOpen(me.call), isTrue);
    s.add('exit\r\u0000'.codeUnits);
    await done.future.timeout(const Duration(seconds: 10));
    final text = latin1.decode(out.takeBytes());
    expect(text, contains('Telnet is not encrypted'));
    expect(text, contains('login: ${me.call.toLowerCase()}'));
    expect(text, isNot(contains('24681357')), reason: 'the password is not echoed');
    expect(text, contains('${me.call.toLowerCase()}@x3phone:/\$ '));
    expect(m.keys.isOpen(me.call), isFalse, reason: 'gone with the line');
    await m.t.doors.close();
  });

  test('Telnet refuses an account that did not allow it, three tries',
      () async {
    final me = newPerson();
    final m = Machine('${dir.path}/t', 'X3PHONE', person: me);
    final port = await freePort();
    await m.t.act({'action': 'terminal.telnet', 'on': true, 'port': port});
    await m.t.act({'action': 'terminal.enrol', 'password': '24681357'});
    final s = await Socket.connect('127.0.0.1', port);
    final out = BytesBuilder();
    final done = Completer<void>();
    s.listen(out.add, onDone: done.complete);
    s.add('${me.call}\r\n24681357\r\n${me.call}\r\n24681357\r\nX1NOONE\r\n'
            '24681357\r\n'
        .codeUnits);
    await done.future.timeout(const Duration(seconds: 10));
    final text = latin1.decode(out.takeBytes());
    expect('does not allow login over Telnet'.allMatches(text).length, 2);
    expect('Login incorrect'.allMatches(text).length, 1);
    await m.t.doors.close();
  });

  test('enrol at another archive over a visit, and end it there', () async {
    final me = newPerson();
    final server = Machine('${dir.path}/s', 'X3SERVER');
    final port = await freePort();
    await server.t.act({'action': 'terminal.ssh', 'on': true, 'port': port});
    final seen = <String>[];
    var dead = 0; // answers lost, as on a link a restart left behind
    final phone = Machine('${dir.path}/p', 'X3PHONE', person: me,
        visit: (call) async {
      expect(call, 'X3SERVER');
      return StationVisit(
        call,
        (method, path, query, body, {headers = const {}}) async {
          StationReply json(int s, Map m) =>
              StationReply(s, json: m.cast<String, dynamic>());
          if (dead > 0) {
            dead--;
            return null;
          }
          if (path == '/api/session') {
            return json(200, method == 'GET'
                ? {'ok': true, 'nonce': 'abcdefgh'}
                : {'ok': true, 'session': 's1'});
          }
          final text = utf8.decode(body!);
          seen.add(text);
          final (s, m) = await server.t.serve(
              me.call, (jsonDecode(text) as Map).cast<String, dynamic>(),
              peer: 'rns:00',
              keyOf: (_) => Uint8List.fromList(
                  HEX.decode(NostrCrypto.decodeNpub(me.npub))),
              host: 'xprs.chat');
          return json(s, m);
        },
        visitor: StationVisitor(
            call: me.call, identityWire: () => null, sign: (w) => w),
      );
    });
    expect(
        await phone.t.act({
          'action': 'terminal.enrol',
          'archive': 'x3server',
          'password': '24681357',
          'ssh_keys': sshLine,
        }),
        isNull);
    expect(seen.single, isNot(contains(me.nsec)));
    expect(seen.single, isNot(contains('24681357')));
    final row = (phone.t.state()['access'] as List).single as Map;
    expect(row['archive'], 'X3SERVER');
    expect(row['ssh_port'], port);
    expect(row['host'], 'xprs.chat');
    expect(row['fingerprint'], server.t.doors.sshFingerprint);
    expect(
        (await server.keys.unlock(me.call, '24681357', door: 'ssh')).outcome,
        TerminalUnlock.opened);
    dead = 5;
    expect(
        await phone.t
            .act({'action': 'terminal.forget', 'archive': 'X3SERVER'}),
        isNotNull);
    expect(phone.t.state()['access'], hasLength(1),
        reason: 'kept while the archive may still hold the key');
    dead = 1;
    expect(
        await phone.t
            .act({'action': 'terminal.forget', 'archive': 'X3SERVER'}),
        isNull);
    expect(server.keys.enrolled(me.call), isFalse);
    expect(phone.t.state()['access'], isEmpty);
    await server.t.doors.close();
  });

  test('the archive refuses what it should', () async {
    final me = newPerson();
    final m = Machine('${dir.path}/s', 'X3SERVER');
    Uint8List? key(String _) =>
        Uint8List.fromList(HEX.decode(NostrCrypto.decodeNpub(me.npub)));
    final good = {
      'action': 'enrol',
      'sealed': await TerminalKeys.sealWithPassword(me.nsec, '24681357',
          derive: fastDerive),
      'ssh_keys': <String>[],
    };
    Future<int> ask(Map<String, dynamic> b,
            {String peer = 'rns:1', bool known = true}) async =>
        (await m.t.serve(me.call, b,
                peer: peer, keyOf: known ? key : (_) => null))
            .$1;
    expect(await ask(good), 404, reason: 'both doors are closed');
    await m.t.act(
        {'action': 'terminal.ssh', 'on': true, 'port': await freePort()});
    expect(await ask(good, peer: '192.168.1.5'), 403, reason: 'plain HTTP');
    expect(await ask({'action': 'dance'}), 400);
    expect(await ask({...good, 'sealed': 'x'}), 400);
    expect(await ask({...good, 'ssh_keys': ['nonsense']}), 400);
    expect(await ask(good, known: false), 409);
    // Behind a router that maps 22 here, people are told 22.
    await m.t.configure(ssh: m.t.sshPort, telnet: 0, publicSsh: 22);
    expect(
        (await m.t.serve(me.call, good, peer: 'rns:1', keyOf: key)).$2['ssh'],
        22);
    await m.t.act({'action': 'terminal.allow', 'callsigns': 'X1ANNA'});
    expect(await ask(good), 403);
    await m.t.act({'action': 'terminal.allow', 'callsigns': ''});
    expect(await ask(good), 200);
    await m.t.doors.close();
  });
}
