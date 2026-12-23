@TestOn('linux')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/station/ssh/ssh_server_io.dart';
import 'package:xprs_core/src/services/terminal/term_shell.dart';
import 'package:xprs_core/src/services/terminal/terminal_door.dart';
import 'package:xprs_core/src/services/terminal/terminal_keys.dart';

Future<Uint8List> fastDerive(String pin, Uint8List salt) async {
  final out = Uint8List(32);
  final b = utf8.encode(pin);
  for (var i = 0; i < 32; i++) {
    out[i] = (b[i % b.length] ^ salt[i % salt.length] ^ i) & 0xff;
  }
  return out;
}

class Rooms implements TermTree {
  @override
  Future<List<TermEntry>?> list(List<String> p) async => switch (p.join('/')) {
        '' => const [TermEntry('chat', dir: true)],
        'chat' => const [
            TermEntry('radio-club', dir: true),
            TermEntry('family', dir: true)
          ],
        'chat/radio-club' || 'chat/family' => const [],
        _ => null,
      };
}

Future<void> until(bool Function() ok) async {
  for (var i = 0; i < 100 && !ok(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  expect(ok(), isTrue);
}

/// SSH into the shell through the whole door: the password or an enrolled key,
/// the owner list, the prompt and the folders.
/// What a password may hold: spaces (one at the end), quotes, symbols.
const secret = r"Two words, 1 'quote' & a $ ~ ";

void main() {
  final hasSsh = File('/usr/bin/ssh').existsSync();
  late Directory dir;
  late SshServer server;
  late TerminalKeys keys;
  late String call;
  final store = <String, Map<String, dynamic>>{};
  var allow = <String>{};

  setUpAll(() async {
    if (!hasSsh) return;
    dir = await Directory.systemTemp.createTemp('xprs_door_');
    await Process.run(
        'ssh-keygen', ['-q', '-t', 'ed25519', '-N', '', '-f', '${dir.path}/id']);
    final pubLine = File('${dir.path}/id.pub').readAsStringSync().trim();
    final k = NostrKeyGenerator.generateKeyPair(
        callsignLength: NostrCrypto.kDefaultCallsignLength);
    call = NostrKeyGenerator.deriveMobileCallsign(k.npub,
        length: NostrCrypto.kDefaultCallsignLength);
    keys = TerminalKeys.forTest()
      ..read = ((c) => store[c])
      ..write = ((c, e) => e == null ? store.remove(c) : store[c] = e)
      ..pepper = (() => Uint8List.fromList(List.generate(32, (i) => i * 3)))
      ..derive = fastDerive;
    keys.enrol(call, k.npub,
        await TerminalKeys.sealWithPassword(k.nsec, secret, derive: fastDerive),
        sshKeys: [pubLine]);
    File('${dir.path}/askpass.sh')
        .writeAsStringSync('#!/bin/sh\nprintf "%s\\n" "\$XPRS_TEST_PIN"\n');
    await Process.run('chmod', ['700', '${dir.path}/askpass.sh']);
    final door = TerminalDoor(
        keys: keys,
        host: () => 'X3N5K5',
        allow: (c) => allow.isEmpty || allow.contains(c),
        treeFor: (_) => Rooms());
    server = await SshServer.withKeyFile(door.ssh(), '${dir.path}/host');
    await server.listen(0, address: InternetAddress.loopbackIPv4);
  });

  tearDownAll(() async {
    if (!hasSsh) return;
    await server.close();
    await dir.delete(recursive: true);
  });

  Future<ProcessResult> ssh(String cmd, {String? pin, String? user}) =>
      Process.run('timeout', [
        '30', 'ssh', '-p', '${server.port}', //
        if (pin == null) ...['-i', '${dir.path}/id', '-o', 'BatchMode=yes'],
        if (pin != null) ...[
          '-o', 'PubkeyAuthentication=no',
          '-o', 'PreferredAuthentications=password',
          '-o', 'NumberOfPasswordPrompts=1',
        ],
        '-o', 'StrictHostKeyChecking=no', '-o', 'UserKnownHostsFile=/dev/null',
        '-o', 'LogLevel=ERROR', '-o', 'IdentitiesOnly=yes',
        '${(user ?? call).toLowerCase()}@127.0.0.1', cmd,
      ], environment: {
        ...Platform.environment,
        if (pin != null) ...{
          'SSH_ASKPASS': '${dir.path}/askpass.sh',
          'SSH_ASKPASS_REQUIRE': 'force',
          'DISPLAY': ':0',
          'XPRS_TEST_PIN': pin,
        }
      });

  test('an enrolled key runs ls; the login name is the callsign, any case',
      () async {
    final r = await ssh('ls chat');
    expect(r.exitCode, 0, reason: r.stderr.toString());
    expect(r.stdout, contains('radio-club/'));
    expect(r.stdout, contains('family/'));
    expect(keys.isOpen(call), isFalse, reason: 'a key alone opens nothing');
  }, skip: !hasSsh);

  test('the password opens the key for the session and closes it after', () async {
    final r = await ssh('pwd', pin: secret);
    expect(r.exitCode, 0, reason: r.stderr.toString());
    expect(r.stdout, contains('/'));
    expect(keys.isOpen(call), isFalse);
  }, skip: !hasSsh);

  test('a login that never opens a shell closes the key with the connection',
      () async {
    // -N: no session at all, only the login.
    final p = await Process.start('ssh', [
      '-N', '-p', '${server.port}', //
      '-o', 'PubkeyAuthentication=no',
      '-o', 'PreferredAuthentications=password',
      '-o', 'StrictHostKeyChecking=no', '-o', 'UserKnownHostsFile=/dev/null',
      '-o', 'LogLevel=ERROR', '$call@127.0.0.1',
    ], environment: {
      ...Platform.environment,
      'SSH_ASKPASS': '${dir.path}/askpass.sh',
      'SSH_ASKPASS_REQUIRE': 'force',
      'DISPLAY': ':0',
      'XPRS_TEST_PIN': secret,
    });
    await until(() => keys.isOpen(call));
    p.kill();
    await p.exitCode;
    await until(() => !keys.isOpen(call));
  }, skip: !hasSsh);

  test('a wrong password reads as it does with any sshd, and the owner list keeps others out', () async {
    // After the earlier success the count is clear; one wrong password.
    final r = await ssh('pwd', pin: '00000000');
    expect(r.exitCode, 255);
    // Nothing but the line ssh prints itself.
    expect((r.stderr as String).trim(),
        '${call.toLowerCase()}@127.0.0.1: '
        'Permission denied (publickey,password).');
    // The refusal took as long as the next try has to wait.
    final again = await ssh('pwd', pin: secret);
    expect(again.exitCode, 0, reason: again.stderr.toString());
    allow = {'X1SOMEONE'};
    final k = await ssh('pwd');
    expect(k.exitCode, 255);
    allow = {};
  }, skip: !hasSsh);
}
