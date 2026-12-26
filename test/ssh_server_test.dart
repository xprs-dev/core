@TestOn('linux')
library;

import 'dart:io';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/station/ssh/ssh_connection.dart';
import 'package:xprs_core/src/services/station/ssh/ssh_server_io.dart';

/// The real OpenSSH client against our server, on loopback.
void main() {
  final hasSsh = File('/usr/bin/ssh').existsSync() &&
      File('/usr/bin/ssh-keygen').existsSync();
  late Directory dir;
  late SshServer server;
  final allowed = <String>{};
  final sessions = <SshSession>[];

  setUpAll(() async {
    if (!hasSsh) return;
    dir = await Directory.systemTemp.createTemp('xprs_ssh_');
    for (final t in ['ed25519', 'rsa']) {
      final r = await Process.run('ssh-keygen', [
        '-q', '-t', t, if (t == 'rsa') ...['-b', '3072'], '-N', '', //
        '-f', '${dir.path}/id_$t'
      ]);
      expect(r.exitCode, 0, reason: r.stderr.toString());
    }
    await Process.run('ssh-keygen',
        ['-q', '-t', 'ed25519', '-N', '', '-f', '${dir.path}/id_other']);
    for (final t in ['ed25519', 'rsa']) {
      final line = File('${dir.path}/id_$t.pub').readAsStringSync().trim();
      final p = line.split(' ');
      allowed.add('${p[0]} ${p[1]}');
    }
    final askpass = File('${dir.path}/askpass.sh')
      ..writeAsStringSync('#!/bin/sh\necho "\$XPRS_TEST_PIN"\n');
    await Process.run('chmod', ['700', askpass.path]);
    server = await SshServer.withKeyFile(
        SshDoor(
          keyAllowed: (user, line) async =>
              user == 'X1TEST' && allowed.contains(line),
          password: (user, password, _, _) async => password == '12345678'
              ? const SshPasswordVerdict(true)
              : const SshPasswordVerdict(false, 'Try again later.'),
          banner: 'XPRS test door',
          session: (s) {
            sessions.add(s);
            if (s.command != null) {
              // A reply bigger than one packet, to cross the window.
              s.writeText('hello ${s.user} by ${s.loggedInBy}: ${s.command}\n');
              if (s.command == 'big') s.writeText('${'x' * 100000}\n');
              s.close(s.command == 'fail' ? 3 : 0);
              return;
            }
            s.input.listen((b) {
              s.write(b);
              if (b.contains(4)) s.close(0); // Ctrl-D
            });
          },
        ),
        '${dir.path}/host_key');
    await server.listen(0, address: InternetAddress.loopbackIPv4);
  });

  tearDownAll(() async {
    if (!hasSsh) return;
    await server.close();
    await dir.delete(recursive: true);
  });

  Future<ProcessResult> ssh(List<String> args,
          {Map<String, String>? env, String user = 'X1TEST'}) {
    // The last word is the command; the rest are options before the host.
    final cmd = args.last;
    final opts = args.sublist(0, args.length - 1);
    return
      Process.run('timeout', [
        '30',
        'ssh',
        '-p', '${server.port}', //
        // OpenSSH keeps the first value of an option: the test's own first.
        ...opts,
        '-o', 'StrictHostKeyChecking=no',
        '-o', 'UserKnownHostsFile=/dev/null',
        '-o', 'LogLevel=ERROR',
        '-o', 'IdentitiesOnly=yes',
        '$user@127.0.0.1',
        cmd,
      ], environment: env);
  }

  List<String> key(String t) =>
      ['-i', '${dir.path}/id_$t', '-o', 'BatchMode=yes'];

  test('an ed25519 key logs in and runs a command', () async {
    final r = await ssh([...key('ed25519'), 'whoami']);
    expect(r.exitCode, 0, reason: r.stderr.toString());
    expect(r.stdout, 'hello X1TEST by key: whoami\n');
  }, skip: !hasSsh);

  test('an RSA key logs in (rsa-sha2, server-sig-algs)', () async {
    final r = await ssh([...key('rsa'), 'whoami']);
    expect(r.exitCode, 0, reason: r.stderr.toString());
    expect(r.stdout, contains('by key'));
  }, skip: !hasSsh);

  test('the exit status and a long answer cross whole', () async {
    final f = await ssh([...key('ed25519'), 'fail']);
    expect(f.exitCode, 3);
    final b = await ssh([...key('ed25519'), 'big']);
    expect(b.exitCode, 0);
    expect((b.stdout as String).length, greaterThan(100000));
  }, skip: !hasSsh);

  test('aes128-gcm works too', () async {
    final r = await ssh(
        [...key('ed25519'), '-c', 'aes128-gcm@openssh.com', 'whoami']);
    expect(r.exitCode, 0, reason: r.stderr.toString());
  }, skip: !hasSsh);

  test('a key nobody enrolled is refused', () async {
    final r = await ssh([...key('other'), 'whoami']);
    expect(r.exitCode, 255);
    final u = await ssh([...key('ed25519'), 'whoami'], user: 'X1OTHER');
    expect(u.exitCode, 255);
  }, skip: !hasSsh);

  List<String> pinArgs() => [
        '-o', 'PubkeyAuthentication=no', //
        '-o', 'PreferredAuthentications=password',
        '-o', 'NumberOfPasswordPrompts=1',
      ];
  Map<String, String> pinEnv(String pin) => {
        ...Platform.environment,
        'SSH_ASKPASS': '${dir.path}/askpass.sh',
        'SSH_ASKPASS_REQUIRE': 'force',
        'DISPLAY': ':0',
        'XPRS_TEST_PIN': pin,
      };

  test('the password logs in', () async {
    final r = await ssh([...pinArgs(), 'whoami'], env: pinEnv('12345678'));
    expect(r.exitCode, 0, reason: r.stderr.toString());
    expect(r.stdout, 'hello X1TEST by password: whoami\n');
  }, skip: !hasSsh);

  test('a wrong password is refused in the words of ssh, and ours beside them', () async {
    final r = await ssh([...pinArgs(), '-o', 'LogLevel=INFO', 'whoami'],
        env: pinEnv('00000000'));
    expect(r.exitCode, 255);
    expect(r.stderr, allOf(contains('Try again later.'),
        contains('Permission denied (publickey,password).')));
  }, skip: !hasSsh);

  test('the client sees the host key whose fingerprint we print', () async {
    final r = await ssh([...key('ed25519'), '-v', 'whoami']);
    expect(r.stderr, contains('ssh-ed25519 ${server.fingerprint}'));
    expect(server.fingerprint, startsWith('SHA256:'));
  }, skip: !hasSsh);

  test('a shell echoes what is typed and ends on Ctrl-D', () async {
    final p = await Process.start('timeout', [
      '30', 'ssh', '-tt', '-p', '${server.port}', //
      '-o', 'StrictHostKeyChecking=no', '-o', 'UserKnownHostsFile=/dev/null',
      '-o', 'LogLevel=ERROR', '-o', 'IdentitiesOnly=yes',
      ...key('ed25519'), 'X1TEST@127.0.0.1'
      // A CI machine has no terminal type of its own to send.
    ], environment: {'TERM': 'xterm'});
    final out = StringBuffer();
    p.stdout.listen((b) => out.write(String.fromCharCodes(b)));
    p.stdin.add('abc'.codeUnits);
    await Future<void>.delayed(const Duration(seconds: 1));
    p.stdin.add([4]);
    expect(await p.exitCode, 0);
    expect(out.toString(), contains('abc'));
    expect(sessions.last.command, isNull);
    expect(sessions.last.term, isNotEmpty);
  }, skip: !hasSsh);
}
