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
import 'package:xprs_core/src/services/terminal/terminal_door.dart';
import 'package:xprs_core/src/services/terminal/terminal_keys.dart';
import 'package:xprs_core/src/services/terminal/terminal_relay.dart';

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

class MemoryVault implements TerminalVault {
  final Map<String, Map<String, dynamic>> kept = {};
  @override
  Future<Map<String, dynamic>?> read(String call) async => kept[call];
  @override
  Future<void> write(String call, Map<String, dynamic> m) async =>
      kept[call] = (jsonDecode(jsonEncode(m)) as Map).cast<String, dynamic>();
}

class Machine {
  Machine(this.dir, this.call,
      {this.person, this.visit, this.named = const [], this.holders}) {
    keys = TerminalKeys.forTest()..derive = fastDerive;
    t = XprsTerminal(
      doors: TerminalDoors.forTest(dir, keys),
      settings: store,
      person: () => person,
      device: () => call,
      visit: visit,
      vault: vault,
      named: () => named,
      holders: holders ?? (_) => const [],
      admits: (_) => true,
      owners: () => [if (person != null) person!.call],
      seal: (nsec, pin) =>
          TerminalKeys.sealWithPassword(nsec, pin, derive: fastDerive),
    );
  }
  final String dir, call;
  Person? person;
  List<String> named;
  final List<String> Function(String)? holders;
  final vault = MemoryVault();
  final Future<StationVisit?> Function(String)? visit;
  final store = MemoryKeyValueStore();
  late final TerminalKeys keys;
  late final XprsTerminal t;
}

/// A visit from [from] (a callsign and its key) to whichever of [stations]
/// is asked for: `serve` on the other machine, as the API calls it.
Future<StationVisit?> Function(String) visits(
    String from, String? npub, List<Machine> Function() stations,
    {List<String>? seen, bool Function(String call)? away}) {
  return (call) async {
    final to = stations().where((m) => m.call == call).firstOrNull;
    if (to == null || (away?.call(call) ?? false)) return null;
    return StationVisit(call, (method, path, query, body,
        {headers = const {}}) async {
      if (path == '/api/session') {
        return StationReply(200,
            json: method == 'GET'
                ? {'ok': true, 'nonce': 'abcdefgh'}
                : {'ok': true, 'session': 's1'});
      }
      final text = utf8.decode(body!);
      seen?.add('$call $text');
      final (s, m) = await to.t.serve(
          from, (jsonDecode(text) as Map).cast<String, dynamic>(),
          peer: 'rns:00',
          keyOf: (_) => npub == null
              ? null
              : Uint8List.fromList(HEX.decode(NostrCrypto.decodeNpub(npub))));
      return StationReply(s,
          json: (jsonDecode(jsonEncode(m)) as Map).cast<String, dynamic>());
    },
        visitor: StationVisitor(
            call: from, identityWire: () => null, sign: (w) => w));
  };
}

/// Acts, then waits until the archives are in step.
Doing acting(Machine m) => Doing(m);

class Doing {
  Doing(this.m);
  final Machine m;
  Future<String?> act(Map<String, dynamic> b) async {
    final why = await m.t.act(b);
    await m.t.settled;
    return why;
  }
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
    expect(m.t.mayEnter('X1OTHER'), isFalse,
        reason: 'a phone is only for its owner until they list others');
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

  Map me(Machine m) => m.t.state()['me'] as Map;

  test('on with a password, then log in to this device over Telnet', () async {
    final me = newPerson();
    final m = Machine('${dir.path}/t', 'X3PHONE', person: me);
    final port = await freePort();
    await m.t.act({'action': 'terminal.telnet', 'on': true, 'port': port});
    expect(
        await acting(m)
            .act({'action': 'terminal.me', 'on': true, 'password': '24681357'}),
        isNull);
    expect(jsonEncode(m.vault.kept), isNot(contains('24681357')));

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
    m.keys.enrol(me.call, me.npub,
        await TerminalKeys.sealWithPassword(me.nsec, '24681357',
            derive: fastDerive));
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

  test('access is on with a password alone, for the archives they named',
      () async {
    final p = newPerson();
    final a = Machine('${dir.path}/a', 'X3AAAA');
    final hub = Machine('${dir.path}/h', 'X3N5K5');
    for (final m in [a, hub]) {
      await m.t.configure(ssh: await freePort(), telnet: 0);
    }
    final seen = <String>[];
    var away = false;
    late final Machine phone;
    phone = Machine('${dir.path}/p', 'X3PHNE',
        person: p,
        named: ['X3AAAA'],
        visit: visits(p.call, p.npub, () => [a, hub],
            seen: seen, away: (_) => away));
    expect(
        await acting(phone)
            .act({'action': 'terminal.me', 'on': true, 'password': 'short'}),
        startsWith('the password is 8 to 64'));
    expect(me(phone)['on'], isFalse);

    // Set while the archive is away: waited for, and handed over later.
    away = true;
    expect(
        await acting(phone).act(
            {'action': 'terminal.me', 'on': true, 'password': 'long enough 1'}),
        isNull);
    expect(me(phone)['on'], isTrue);
    expect(me(phone)['ready'], isFalse);
    expect(me(phone)['waiting'], ['X3AAAA']);
    expect(hub.keys.enrolled(p.call), isFalse,
        reason: 'an archive that is only away is not replaced');
    away = false;
    await phone.t.sync();
    expect(me(phone)['ready'], isTrue);
    expect(a.keys.enrolled(p.call), isTrue);
    expect(hub.keys.enrolled(p.call), isFalse);
    expect(hub.keys.elsewhere(p.call).keys, ['X3AAAA'],
        reason: 'xprs.chat knows where, and has no key');
    expect(hub.keys.entry(p.call), isNull);
    expect(seen.join(), isNot(contains(p.nsec)));
    expect(seen.join(), isNot(contains('long enough 1')));
    expect(jsonEncode(phone.vault.kept), isNot(contains(p.nsec)));

    // Another archive named: it gets it, the old one gives it up.
    final b = Machine('${dir.path}/b', 'X3BBBB');
    await b.t.configure(ssh: await freePort(), telnet: 0);
    phone.named = ['X3BBBB'];
    // b is not in reach of the first visits: nothing changes yet.
    await phone.t.sync();
    expect(a.keys.enrolled(p.call), isFalse);
    expect(me(phone)['archives'], isEmpty);
    expect(me(phone)['ready'], isFalse);

    // Off: gone everywhere, and nothing kept to hand out.
    phone.named = ['X3AAAA'];
    await phone.t.sync();
    expect(a.keys.enrolled(p.call), isTrue);
    away = true;
    await acting(phone).act({'action': 'terminal.me', 'on': false});
    expect(phone.vault.kept[p.call]!.containsKey('sealed'), isFalse);
    expect(me(phone)['on'], isFalse);
    expect(me(phone)['archives'], ['X3AAAA'],
        reason: 'listed while it may still hold the key');
    away = false;
    await phone.t.sync();
    expect(a.keys.enrolled(p.call), isFalse);
    expect(me(phone)['archives'], isEmpty);
    expect(hub.keys.elsewhere(p.call), isEmpty);
    for (final m in [a, b, hub]) {
      await m.t.doors.close();
    }
  });

  test('an archive that gave no link is tried again by itself, then no more',
      () async {
    final p = newPerson();
    final hub = Machine('${dir.path}/h', 'X3N5K5');
    await hub.t.configure(ssh: await freePort(), telnet: 0);
    var away = true, tries = 0;
    final phone = Machine('${dir.path}/p', 'X3PHNE',
        person: p,
        visit: visits(p.call, p.npub, () => [hub], away: (_) {
          tries++;
          return away;
        }));
    phone.t.retryFirst = const Duration(milliseconds: 50);
    await acting(phone)
        .act({'action': 'terminal.me', 'on': true, 'password': 'long enough 1'});
    expect(me(phone)['ready'], isFalse);
    away = false;
    for (var i = 0; i < 50 && me(phone)['ready'] != true; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(me(phone)['ready'], isTrue);
    await phone.t.settled;
    final n = tries;
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(tries, n, reason: 'nothing left to wait for');
    await hub.t.doors.close();
  });

  test('nobody named, or none that takes it: the archive behind xprs.chat',
      () async {
    final p = newPerson();
    final hub = Machine('${dir.path}/h', 'X3N5K5');
    await hub.t.configure(ssh: await freePort(), telnet: 0);
    final closed = Machine('${dir.path}/c', 'X3CCCC'); // no doors there
    final phone = Machine('${dir.path}/p', 'X3PHNE',
        person: p,
        named: ['X3CCCC'],
        visit: visits(p.call, p.npub, () => [closed, hub]));
    await acting(phone)
        .act({'action': 'terminal.me', 'on': true, 'password': 'long enough 1'});
    expect(me(phone)['archives'], ['X3N5K5']);
    expect(me(phone)['ready'], isTrue);

    // The same person on another device: it says on, and can turn it off.
    final second = Machine('${dir.path}/q', 'X3QQQQ',
        person: p, visit: visits(p.call, p.npub, () => [hub]));
    await second.t.sync();
    expect(me(second)['on'], isTrue);
    await acting(second).act({'action': 'terminal.me', 'on': false});
    expect(hub.keys.enrolled(p.call), isFalse);
    await hub.t.doors.close();
  });

  test('this device takes the same password while its own door is open',
      () async {
    final p = newPerson();
    final m = Machine('${dir.path}/t', 'X3PHNE', person: p);
    final port = await freePort();
    await m.t.act({'action': 'terminal.ssh', 'on': true, 'port': port});
    await acting(m)
        .act({'action': 'terminal.me', 'on': true, 'password': 'long enough 1'});
    expect(
        (await m.keys.unlock(p.call, 'long enough 1', door: 'ssh')).outcome,
        TerminalUnlock.opened);
    expect(
        (await m.keys.unlock(p.call, 'long enough 1', door: 'telnet')).outcome,
        TerminalUnlock.doorClosed);
    await m.t.act({'action': 'terminal.ssh', 'on': false});
    await m.t.sync();
    expect(m.keys.enrolled(p.call), isFalse);
    await m.t.doors.close();
  });

  group('a login carried to the archive of the person', () {
    late Person p;
    late Machine home, hub, volunteer;
    final asked = <String>[];

    setUp(() async {
      p = newPerson();
      asked.clear();
      home = Machine('${dir.path}/home', 'X3HOME');
      volunteer = Machine('${dir.path}/vol', 'X3VOLU');
      for (final m in [home, volunteer]) {
        await m.t.configure(ssh: await freePort(), telnet: 0);
      }
      hub = Machine('${dir.path}/hub', 'X3N5K5',
          holders: (_) => ['X3VOLU', 'X3HOME'],
          visit: visits('X3N5K5', null, () => [home, volunteer], seen: asked));
      // As on a real server: the door opens from the saved settings first, and
      // the config that says it is for everybody comes after.
      final port = await freePort();
      hub.store
        ..setBool('door.ssh.on', true)
        ..setInt('door.ssh.port', port);
      await hub.t.apply();
      await hub.t.configure(ssh: port, telnet: 0);
      final phone = Machine('${dir.path}/p', 'X3PHNE',
          person: p,
          named: ['X3HOME'],
          visit: visits(p.call, p.npub, () => [home]));
      // The note for xprs.chat does not get through here: it has to find out.
      await acting(phone).act(
          {'action': 'terminal.me', 'on': true, 'password': 'long enough 1'});
      expect(home.keys.enrolled(p.call), isTrue);
    });
    tearDown(() async {
      for (final m in [home, hub, volunteer]) {
        await m.t.doors.close();
      }
    });

    Future<ProcessResult> ssh(String password, String command) async {
      final ask = File('${dir.path}/ask.sh')
        ..writeAsStringSync('#!/bin/sh\necho "$password"\n');
      await Process.run('chmod', ['700', ask.path]);
      return Process.run(
          'ssh',
          [
            '-p', '${hub.t.doors.sshPort}',
            '-o', 'StrictHostKeyChecking=no',
            '-o', 'UserKnownHostsFile=/dev/null',
            '-o', 'PreferredAuthentications=password',
            '-o', 'NumberOfPasswordPrompts=1',
            '-F', '/dev/null',
            '${p.call.toLowerCase()}@127.0.0.1', command,
          ],
          environment: {
            'SSH_ASKPASS': ask.path,
            'SSH_ASKPASS_REQUIRE': 'force',
            'DISPLAY': ':none'
          });
    }

    test('runs there; the station in the middle has no key', () async {
      final r = await ssh('long enough 1', 'whoami');
      expect(r.exitCode, 0, reason: '${r.stderr}');
      expect('${r.stdout}'.toLowerCase(), contains(p.call.toLowerCase()));
      expect(hub.keys.isOpen(p.call), isFalse);
      expect(hub.keys.enrolled(p.call), isFalse);
      expect(home.keys.isOpen(p.call), isFalse, reason: 'closed after it');
      expect(asked.where((a) => a.startsWith('X3VOLU')).join(),
          isNot(contains('long enough')),
          reason: 'a volunteer the person never named sees no password');
    });

    test('the note the person left is enough; one they did not sign is not',
        () async {
      final grant = home.keys.entry(p.call)!.grant!;
      Uint8List? key(String _) =>
          Uint8List.fromList(HEX.decode(NostrCrypto.decodeNpub(p.npub)));
      Future<int> note(String by, Map at) async => (await hub.t
              .serve(by, {'action': 'at', 'at': at}, peer: 'rns:1', keyOf: key))
          .$1;
      expect(await note(p.call, {'X3VOLU': grant}), 400);
      expect(await note(p.call, {'X3HOME': {...grant, 'ts': 5}}), 400);
      expect(await note(p.call, {'X3HOME': grant}), 200);
      asked.clear();
      expect((await ssh('long enough 1', 'whoami')).exitCode, 0);
      expect(asked.join(), isNot(contains('"has"')), reason: 'nobody asked');
      expect(asked.join(), isNot(contains('X3VOLU')));
      // Another station asking this one is told the same.
      final (s, m) = await hub.t.serve(
          'X3OTHR', {'action': 'has', 'callsign': p.call},
          peer: 'rns:1', keyOf: (_) => null);
      expect(s, 200);
      expect((m['at'] as Map).keys, ['X3HOME']);
    });

    test('a wrong password is counted at the archive', () async {
      final r = await ssh('long enough 2', 'whoami');
      expect(r.exitCode, 255);
      expect('${r.stderr}', contains('Permission denied'));
      expect(home.keys.entry(p.call)!.gate.fails, 1);
    });

    test('a grant for one archive is no grant for another', () async {
      volunteer.keys.enrol(
          p.call, p.npub, await TerminalKeys.sealWithPassword(p.nsec, 'x' * 9,
              derive: fastDerive),
          grant: home.keys.entry(p.call)!.grant);
      asked.clear();
      expect((await ssh('long enough 1', 'whoami')).exitCode, 0);
      expect(asked.where((a) => a.startsWith('X3VOLU')).join(),
          isNot(contains('login')));
    });

    test('a session is only for the station that opened it', () async {
      final far = TerminalFar(() => TerminalDoor(
          keys: home.keys, host: () => 'X3HOME', allow: (_) => true));
      final (s, m) = await far.serve('X3N5K5',
          {'action': 'login', 'callsign': p.call, 'password': 'long enough 1'});
      expect(s, 200);
      expect(home.keys.isOpen(p.call), isTrue);
      final id = m['id'];
      expect((await far.serve('X3EVIL', {'action': 'shell', 'id': id})).$1, 404);
      expect((await far.serve('X3N5K5', {'action': 'shell', 'id': id})).$1, 200);
      final first = await far.serve('X3N5K5', {'action': 'read', 'id': id, 'at': 0});
      final again = await far.serve('X3N5K5', {'action': 'read', 'id': id, 'at': 0});
      expect(utf8.decode(base64Decode(first.$2['data'])), contains('Signed in'));
      expect(utf8.decode(base64Decode(again.$2['data'])), contains('Signed in'),
          reason: 'an answer that got lost is given again');
      await far.serve('X3N5K5', {'action': 'end', 'id': id});
      expect(home.keys.isOpen(p.call), isFalse);
      expect(far.length, 0);
    });

    test('a person is not a station: no login carried for them', () async {
      final (s, _) = await home.t.serve('X1ANNA',
          {'action': 'login', 'callsign': p.call, 'password': 'long enough 1'},
          peer: 'rns:1', keyOf: (_) => null);
      expect(s, 403);
      final (h, _) = await home.t.serve(
          'X1ANNA', {'action': 'has', 'callsign': p.call},
          peer: 'rns:1', keyOf: (_) => null);
      expect(h, 403);
    });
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
    await m.t.configure(ssh: m.t.sshPort, telnet: 0);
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
    expect(await ask(good), 200, reason: 'a server is for everybody');
    // A new password says nothing of SSH keys: the ones enrolled stay.
    expect(await ask({...good, 'ssh_keys': [sshLine], 'telnet': true}), 200);
    expect(await ask({...good}..remove('ssh_keys')), 200);
    expect(m.keys.sshKeyKnown(me.call, sshLine), isTrue);
    expect(m.keys.entry(me.call)!.telnet, isTrue);
    await m.t.doors.close();
  });
}
