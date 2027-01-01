/// The SSH door with the real client: a callsign with its key, a newcomer who
/// is given one, and who gets nothing.
@TestOn('linux')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/platform/key_value_store.dart';
import 'package:xprs_core/src/services/bridges/terminal/xprs_terminal.dart';
import 'package:xprs_core/src/services/people/xprs_new_identity.dart';
import 'package:xprs_core/src/services/station/ssh/ssh_client.dart';
import 'package:xprs_core/src/services/station/ssh/ssh_client_io.dart';
import 'package:xprs_core/src/services/station/ssh/ssh_server_io.dart';
import 'package:xprs_core/src/services/terminal/door_connection.dart';
import 'package:xprs_core/src/services/terminal/terminal_door.dart';
import 'package:xprs_core/src/services/terminal/terminal_doors_io.dart';
import 'package:xprs_core/src/services/terminal/terminal_keys.dart';
import 'package:xprs_core/src/services/terminal/terminal_logins_io.dart';
import 'package:xprs_core/src/services/terminal/terminal_passwords.dart';
import 'package:xprs_core/src/services/wapps/text/text_wapp.dart';
import 'package:xprs_core/src/services/xprs/xprs_callsign_free.dart';

Future<int> freePort() async {
  final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final p = s.port;
  await s.close();
  return p;
}

void main() {
  final hasSsh = File('/usr/bin/ssh').existsSync();
  late Directory dir;
  late XprsTerminal t;
  late TerminalKeys keys;
  late List<String> entered;
  late ({String callsign, String npub, String nsec}) me;

  setUp(() async {
    TerminalLogins.patience = const Duration(milliseconds: 50);
    TerminalDoor.debugForgetMade();
    TerminalPasswords.instance
      ..logN = 6
      ..debugForget();
    dir = await Directory.systemTemp.createTemp('xprs_door_');
    File('${dir.path}/ask.sh')
        .writeAsStringSync('#!/bin/sh\nprintf "%s\\n" "\$XPRS_TEST_PW"\n');
    await Process.run('chmod', ['700', '${dir.path}/ask.sh']);
    final k = NostrKeyGenerator.generateKeyPair(
        callsignLength: NostrCrypto.kDefaultCallsignLength);
    me = (callsign: k.callsign, npub: k.npub, nsec: k.nsec);
    keys = TerminalKeys(holderOf: (_) => null);
    entered = [];
    t = XprsTerminal(
        doors: TerminalDoors.forTest('${dir.path}/t'),
        keys: keys,
        settings: MemoryKeyValueStore(),
        person: () => 'X1WATT',
        device: () => 'X3N5K5',
        admits: (_) => true,
        owners: () => ['X1WATT'],
        newcomers: XprsNewIdentity(
            check: (_, __) async => XprsCallsignVerdict.free,
            enter: (w) async => entered.add(w)));
  });
  tearDown(() async {
    await t.doors.close();
    await dir.delete(recursive: true);
  });

  List<String> args(String user) => [
        '-F', '/dev/null', '-p', '${t.doors.sshPort}', //
        '-o', 'PreferredAuthentications=password',
        '-o', 'NumberOfPasswordPrompts=1',
        '-o', 'StrictHostKeyChecking=no', '-o', 'UserKnownHostsFile=/dev/null',
        // The hint after a refusal is a banner, which ERROR would hide.
        '-o', 'LogLevel=INFO',
        '$user@127.0.0.1',
      ];
  Map<String, String> env(String pw) => {
        ...Platform.environment,
        'TERM': 'xterm',
        'SSH_ASKPASS': '${dir.path}/ask.sh',
        'SSH_ASKPASS_REQUIRE': 'force',
        'DISPLAY': ':0',
        'XPRS_TEST_PW': pw,
      };
  Future<ProcessResult> ssh(String user, String pw, String cmd) =>
      Process.run('timeout', ['30', 'ssh', ...args(user), cmd],
          environment: env(pw));

  /// Nothing under [dir] holds [secret], as it is typed or in hex.
  void nowhere(String nsec) {
    for (final f in dir.listSync(recursive: true)) {
      if (f is! File) continue;
      final b = latin1.decode(f.readAsBytesSync());
      expect(b, isNot(contains(nsec)), reason: f.path);
      expect(b, isNot(contains(NostrCrypto.decodeNsec(nsec))), reason: f.path);
    }
  }

  test('a callsign logs in with its key; the key is gone with the line and '
      'was never written', () async {
    await t.configure(ssh: await freePort());
    final r = await ssh(me.callsign.toLowerCase(), me.nsec, 'whoami');
    expect(r.exitCode, 0, reason: '${r.stderr}');
    expect('${r.stdout}'.trim().toUpperCase(), me.callsign);
    for (var i = 0; i < 50 && keys.isOpen(me.callsign); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(keys.isOpen(me.callsign), isFalse);
    nowhere(me.nsec);
    expect(entered, isEmpty);
  }, skip: !hasSsh);

  test('a wapp that the program at the other end shows itself', () async {
    await t.configure(ssh: await freePort());
    var able = true, shows = 0;
    final text = StringBuffer();
    Future<SshClient> come({required bool brings}) async {
      final c = await SshClientIo.connect('127.0.0.1', t.doors.sshPort,
          user: me.callsign.toLowerCase(),
          term: 'xterm',
          ask: SshClientAsk(
            hostKey: (_, _) async => true,
            password: (_, again) async => again ? null : me.nsec,
            say: (_) {},
            own: {
              if (brings)
                'torrents': () async {
                  shows++;
                  return able;
                },
            },
          ));
      c.output.listen((b) => text.write(utf8.decode(b, allowMalformed: true)));
      await c.shellOpen;
      return c;
    }

    // Without the colours; what was read is taken.
    Future<String> until(Pattern what) async {
      String now() => '$text'.replaceAll(RegExp(r'\x1b\[[0-9;?]*[A-Za-z]'), '');
      for (var i = 0; i < 500 && !now().contains(what); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      final s = now();
      expect(s, contains(what));
      text.clear();
      return s;
    }

    final top = RegExp(r':/\$ $'), inside = RegExp(r':/torrents');
    var c = await come(brings: true);
    expect(await until(top), contains('cd torrents'));
    c.write(utf8.encode('ls\r'));
    expect(await until(top), contains('opens on your own computer'));
    c.write(utf8.encode('cd torrents\r'));
    final back = await until(top);
    expect(shows, 1);
    expect(back, isNot(contains(inside)), reason: 'they are at the top again');
    c.write(utf8.encode('cd torrents/X6ABCD\r'));
    expect(await until(top), contains('No such folder'));
    expect(shows, 1, reason: 'what is in it is not for this station to say');
    able = false;
    c.write(utf8.encode('cd torrents\r'));
    expect(await until(top), contains('could not be opened on your own computer'));
    c.write(utf8.encode('cd torrents\r'));
    expect(await until(top), contains('No such folder'), reason: 'this station has none');
    c.leave();
    await c.done;
    text.clear();

    c = await come(brings: false);
    await until(top);
    c.write(utf8.encode('cd torrents\r'));
    expect(await until(top), contains('No such folder'));
    expect(shows, 2);
    c.leave();
    await c.done;
  });

  test('a password is refused, and what it should be is said', () async {
    await t.configure(ssh: await freePort());
    final r = await ssh(me.callsign.toLowerCase(), 'hunter2', 'whoami');
    expect(r.exitCode, 255);
    expect('${r.stderr}', contains('or your private key (nsec1...)'));
    expect('${r.stderr}', contains('Permission denied (password).'));
  }, skip: !hasSsh);

  test('a password they chose logs them in; the key on disk is locked', () async {
    await t.configure(ssh: await freePort());
    final p = TerminalPasswords.instance;
    final call = me.callsign;
    expect(
        await p.set(call, BigInt.parse(NostrCrypto.decodeNsec(me.nsec), radix: 16),
            'Harbour#42x'),
        isNull);
    final r = await ssh(call.toLowerCase(), 'Harbour#42x', 'whoami');
    expect('${r.stdout}'.trim(), call.toLowerCase(), reason: '${r.stderr}');
    expect(keys.isOpen(call), isFalse, reason: 'gone with the line');
    nowhere(me.nsec);
    // One command has nobody to ask, so it sets no password.
    final c = await ssh(call.toLowerCase(), 'Harbour#42x', 'password set');
    expect('${c.stdout}', contains('Unknown command'));
    // Wrong, and for a callsign with none: the same words.
    final w = await ssh(call.toLowerCase(), 'Harbour#42y', 'whoami');
    final n = await ssh('x1none', 'Harbour#42y', 'whoami');
    for (final x in [w, n]) {
      expect(x.exitCode, 255);
      expect('${x.stderr}', contains('Type your password, or your private key'));
    }
    // The key still logs in while the password is held back.
    expect((await ssh(call.toLowerCase(), me.nsec, 'whoami')).exitCode, 0);
    p.remove(call);
    expect((await ssh(call.toLowerCase(), 'Harbour#42x', 'whoami')).exitCode, 255);
  }, skip: !hasSsh);

  test('a newcomer gets an identity, sees its key once, and is in', () async {
    // As on a real server: the door opens from the saved settings first, and
    // the config that says it is for everybody comes after.
    final port = await freePort();
    await t.act({'action': 'terminal.ssh', 'on': true, 'port': port});
    await t.configure(ssh: port, publicSsh: 22);
    final p = await Process.start('timeout', ['30', 'ssh', '-tt', ...args('brito')],
        environment: env('never asked'));
    final out = StringBuffer();
    p.stdout.listen((b) => out.write(utf8.decode(b, allowMalformed: true)));
    String words() => out.toString().replaceAll(RegExp(r'\x1b\[[0-9;]*m'), '');
    Future<void> until(String s) async {
      for (var i = 0; i < 200 && !words().contains(s); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(words(), contains(s));
    }

    await until('Press Enter to continue.');
    expect(out.toString(), contains('Welcome to XPRS!'));
    expect(out.toString(), isNot(contains('nsec1')), reason: 'nothing before they ask');
    expect(words().toLowerCase(), isNot(matches(r'x1[a-z0-9]{4}')),
        reason: 'an example callsign reads as the one they were given');
    p.stdin.add([13]);
    await until('Press Enter after you saved the key.');
    final first = words();
    final nsec = RegExp(r'nsec1[a-z0-9]{58}').firstMatch(first)![0]!;
    final call = RegExp(r'X1[A-Z0-9]{4}').firstMatch(first)![0]!;
    expect(NostrKeyGenerator.deriveCallsign(
        NostrKeyGenerator.derivePublicKey(nsec)!), call);
    expect(first, contains('It is also in the folder settings'));
    expect(first.replaceAll('/', ''), isNot(matches('[a-z],|\'')), reason: 'plain sentences');
    expect(first, contains('ssh ${call.toLowerCase()}@xprs.chat'));
    expect(entered, isEmpty, reason: 'not in the directory before they are in');
    expect(keys.isOpen(call), isFalse);

    out.clear();
    p.stdin.add([13]);
    await until('You are now inside the platform as $call.');
    expect(out.toString(), contains('\x1b[3J'), reason: 'off the scrollback');
    expect(out.toString(), isNot(contains(nsec)));
    expect(entered.single, contains('f:$call'));
    expect(entered.single, isNot(contains(nsec)));
    expect(keys.isOpen(call), isTrue);
    // The key is there to be saved, and who leaves without it is told once.
    await until('see your key again and save it');
    p.stdin.add('ls settings\r'.codeUnits);
    await until('not set. Type');
    expect(out.toString(), isNot(contains(nsec)));
    p.stdin.add('exit\r'.codeUnits);
    await until('Did you save your key?');
    p.stdin.add('cat /settings/nsec\r'.codeUnits);
    await until(nsec);
    p.stdin.add('exit\r'.codeUnits);
    expect(await p.exitCode, 0);
    for (var i = 0; i < 50 && keys.isOpen(call); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(keys.isOpen(call), isFalse);
    nowhere(nsec);

    // And back with it.
    final r = await ssh(call.toLowerCase(), nsec, 'whoami');
    expect('${r.stdout}'.trim().toUpperCase(), call);
  }, skip: !hasSsh);

  test('wapps named after the door opened are there at the next login', () async {
    final port = await freePort();
    await t.act({'action': 'terminal.ssh', 'on': true, 'port': port});
    await t.configure(ssh: port);
    XprsTerminal.wapps = (_) => [
          TextWappOffer('talk', 'words', () async => throw StateError('not opened here'))
        ];
    addTearDown(() => XprsTerminal.wapps = (_) => const []);
    final r = await ssh(me.callsign, me.nsec, 'ls');
    expect('${r.stdout}', contains('talk/'));
  }, skip: !hasSsh);

  test('a program that runs a command gets no identity', () async {
    await t.configure(ssh: await freePort());
    final r = await ssh('root', 'x', 'uname -a');
    expect(r.exitCode, 1);
    expect('${r.stdout}', contains('open a terminal'));
    expect('${r.stdout}', isNot(contains('nsec1')));
    expect(entered, isEmpty);
  }, skip: !hasSsh);

  test('a program that sends command after command on one connection is '
      'sent away', () async {
    await t.configure(ssh: await freePort());
    // One connection kept open, and each command a session of its own on it:
    // what was seen at the live door on 2027-01-01.
    final sock = '${dir.path}/m';
    final keep = await Process.start('timeout',
        ['30', 'ssh', '-M', '-S', sock, '-N', ...args('root')],
        environment: env('x'));
    addTearDown(keep.kill);
    for (var i = 0; i < 100 && !File(sock).existsSync(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    Future<ProcessResult> over(String cmd) => Process.run(
        'timeout', ['20', 'ssh', '-S', sock, ...args('root'), cmd],
        environment: env('x'));
    var gone = false;
    unawaited(keep.exitCode.then((_) => gone = true));
    final first = await over('uname -a');
    expect('${first.stdout}', contains('open a terminal'));
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(gone, isFalse, reason: 'one command is a slip, not an attack');
    // The next one ends the connection, not only the session. (The client
    // then connects anew by itself, which is another connection.)
    await over('cat /etc/passwd');
    expect(await keep.exitCode.timeout(const Duration(seconds: 10)), 255);
    expect(entered, isEmpty);
  }, skip: !hasSsh);

  test('a newcomer whose client asks for a second session beside the terminal '
      'stays, and gets a key', () async {
    await t.configure(ssh: await freePort());
    final sock = '${dir.path}/m';
    final screen = StringBuffer();
    final welcome = Completer<void>(), key = Completer<void>();
    final p = await Process.start('timeout',
        ['40', 'ssh', '-tt', '-M', '-S', sock, ...args('root')],
        environment: env('x'));
    addTearDown(p.kill);
    p.stdout.transform(latin1.decoder).listen((x) {
      screen.write(x);
      if (!welcome.isCompleted && '$screen'.contains('to continue')) {
        welcome.complete();
      }
      if (!key.isCompleted && '$screen'.contains('nsec1')) key.complete();
    });
    await welcome.future.timeout(const Duration(seconds: 20));
    // As a client that lists files beside the terminal does.
    final beside = await Process.run(
        'timeout',
        ['20', 'ssh', '-S', sock, '-o', 'ControlMaster=no', ...args('root'), 'ls'],
        environment: env('x'));
    expect('${beside.stderr}', contains('refused'));
    p.stdin.write('\r');
    await key.future.timeout(const Duration(seconds: 20));
  }, skip: !hasSsh);

  group('a place that is held back', () {
    late SshServer server;
    late DoorSeats seats;
    late int asked;

    setUp(() async {
      asked = 0;
      final door = TerminalDoor(
          keys: keys,
          passwords: TerminalPasswords()..logN = 6,
          host: () => 'X3N5K5',
          allow: (_) => true,
          command: (c) => 'ssh $c@xprs.chat',
          newcomers: () => XprsNewIdentity(
              check: (_, __) async => XprsCallsignVerdict.free,
              enter: (w) async => entered.add(w)),
          findPassword: (_, {bool wait = false}) async {
            asked++;
            return 0;
          });
      server = await SshServer.withKeyFile(door.ssh(), '${dir.path}/hk');
      seats = server.seats;
      // A minute and a half: read as "2 min" however long the test takes.
      for (var i = 0; i < 6; i++) {
        seats.penalties.note('9.9.9.9', DoorOffence.fault,
            DateTime.now().millisecondsSinceEpoch);
      }
    });

    /// Somebody there, who types [typed] one after the other.
    Future<({String said, String loggedInBy, String why, int questions})> come(
        String user, List<String> typed) async {
      final said = StringBuffer();
      var questions = 0;
      late final SshClient c;
      final seat = seats.take('9.9.9.9', '9.9.9.9',
          send: (b) => c.feed(b),
          // What was written last still goes out, as through the listener.
          hangUp: () => Timer(const Duration(milliseconds: 200), c.lost))!;
      c = SshClient(
          user: user,
          send: seat.feed,
          hangUp: seat.lost,
          ask: SshClientAsk(
              hostKey: (_, __) async => true,
              password: (_, __) async =>
                  questions < typed.length ? typed[questions++] : null,
              say: said.write));
      seat.start();
      c.start();
      var why = '';
      try {
        await c.shellOpen.timeout(const Duration(seconds: 20));
      } on TimeoutException {
        rethrow;
      } catch (_) {
        // No shell: the reason is told when the connection is over.
        why = (await c.done.timeout(const Duration(seconds: 20))).why;
      }
      final by = c.loggedInBy;
      c.leave();
      return (said: '$said', loggedInBy: by, why: why, questions: questions);
    }

    test('lets in who has the key', () async {
      final r = await come(me.callsign.toLowerCase(), [me.nsec]);
      expect(r.loggedInBy, 'password');
      expect(r.said, contains('only your private key'));
    });

    test('lets in who types a password first and then the key', () async {
      final r = await come(
          me.callsign.toLowerCase(), ['Some-pass-77!', me.nsec]);
      expect(r.loggedInBy, 'password');
      expect(r.questions, 2);
    });

    test('looks at no password, whatever is typed', () async {
      final r = await come(me.callsign.toLowerCase(),
          [for (var i = 0; i < 9; i++) 'Some-pass-7$i!']);
      expect(r.loggedInBy, isEmpty);
      expect(r.questions, lessThanOrEqualTo(4));
      expect(asked, 0);
    });

    test('makes no identity, and says when and how to go on', () async {
      final r = await come('root', const []);
      expect(r.loggedInBy, isEmpty);
      expect(r.said, contains('New accounts can be made here again in 2 min'));
      expect(r.said, contains('ssh CALLSIGN@xprs.chat'));
      expect(r.why, contains('try again later'));
      expect(entered, isEmpty);
    });
  });

  test('keys an agent offers first do not use up the tries for the key that '
      'counts', () async {
    await t.configure(ssh: await freePort());
    final ids = <String>[];
    for (var i = 0; i < 12; i++) {
      final f = '${dir.path}/id$i';
      final r = await Process.run(
          'ssh-keygen', ['-q', '-t', 'ed25519', '-N', '', '-f', f]);
      expect(r.exitCode, 0, reason: '${r.stderr}');
      ids.addAll(['-i', f]);
    }
    final r = await Process.run(
        'timeout',
        [
          '30', 'ssh', ...ids, '-o', 'IdentitiesOnly=yes', //
          '-o', 'PreferredAuthentications=publickey,password',
          ...args(me.callsign.toLowerCase()), 'whoami'
        ],
        environment: env(me.nsec));
    expect(r.exitCode, 0, reason: '${r.stderr}');
    expect('${r.stdout}'.trim().toUpperCase(), me.callsign);
  }, skip: !hasSsh);

  test('on a phone: only its owner and who they list, and nobody new',
      () async {
    final port = await freePort();
    await t.act({'action': 'terminal.ssh', 'on': true, 'port': port});
    expect((await ssh('brito', 'x', 'ls')).exitCode, 255);
    expect((await ssh(me.callsign, me.nsec, 'ls')).exitCode, 255);
    await t.act({'action': 'terminal.allow', 'callsigns': me.callsign});
    expect((await ssh(me.callsign, me.nsec, 'ls')).exitCode, 0);
  }, skip: !hasSsh);

  test('the owner opens SSH, moves the port, closes it', () async {
    expect(t.state()['ssh'], {
      'on': false, 'port': 2222, 'open': 0, 'error': '', 'fingerprint': '' //
    });
    final a = await freePort(), b = await freePort();
    expect(await t.act({'action': 'terminal.ssh', 'port': 22}),
        'a port from 1024 to 65535');
    expect(await t.act({'action': 'terminal.ssh', 'on': true, 'port': '$a'}),
        isNull);
    expect(t.doors.sshPort, a);
    final fp = t.doors.sshFingerprint;
    await t.act({'action': 'terminal.ssh', 'port': b});
    expect(t.doors.sshPort, b);
    expect(t.doors.sshFingerprint, fp, reason: 'the host key stays');
    expect(await t.act({'action': 'terminal.allow', 'callsigns': 'X1!!, x'}),
        'not a callsign');
    await t.act({'action': 'terminal.ssh', 'on': false});
    expect(t.doors.sshPort, 0);
  });

  test('a port in use is said, and opens once it is free', () async {
    final busy = await ServerSocket.bind(InternetAddress.anyIPv6, 0);
    final port = busy.port;
    final why =
        await t.act({'action': 'terminal.ssh', 'on': true, 'port': port});
    expect(why, isNotEmpty);
    expect((t.state()['ssh'] as Map)['error'], why);
    await busy.close();
    await t.apply();
    expect(t.doors.sshPort, port);
    expect((t.state()['ssh'] as Map)['error'], '');
  });

  test('keys locked under a password, from before, are deleted', () async {
    final d = Directory('${dir.path}/t')..createSync();
    for (final n in ['keys.zx', 'pepper']) {
      File('${d.path}/$n').writeAsStringSync('x');
    }
    await t.apply();
    expect(d.listSync(), isEmpty);
  });
}
