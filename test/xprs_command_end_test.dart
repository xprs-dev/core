import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/station/ssh/ssh_connection.dart';
import 'package:xprs_core/src/services/station/ssh/ssh_server_io.dart';

/// Runs the program with its input closed at once, as a script does.
Future<(int, String)> _run(List<String> args, {String hub = ''}) async {
  final p = await Process.start(Platform.resolvedExecutable,
      ['test/support/xprs_command_main.dart', ...args],
      environment: {if (hub.isNotEmpty) 'XPRS_HUB': hub});
  await p.stdin.close();
  unawaited(p.stdout.drain<void>());
  final said = p.stderr.transform(utf8.decoder).join();
  return (await p.exitCode, await said);
}

void main() {
  test('why it failed is said also when the input ended before', () async {
    final hub = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => hub.close(force: true));
    hub.listen((r) async {
      // The answer comes long after the end of the input.
      await Future<void>.delayed(const Duration(milliseconds: 500));
      r.response.statusCode = 503;
      await r.response.close();
    });
    final (code, said) = await _run(['x1abcd@x3zzzz'],
        hub: 'ws://127.0.0.1:${hub.port}/rns');
    expect(code, 255);
    expect(said, startsWith('xprs: '));
    expect(said, isNot(contains('Trying')));
  });

  group('a station that has the password and says nothing', () {
    late Directory dir;
    late SshServer door;
    final got = StreamController<String>.broadcast();
    setUp(() async {
      dir = await Directory.systemTemp.createTemp('xprs_silent_');
      door = await SshServer.withKeyFile(
          SshDoor(
              password: (user, password, _, __) {
                got.add(password);
                return Completer<SshPasswordVerdict>().future;
              },
              session: (_) {}),
          '${dir.path}/host_key');
      await door.listen(0, address: InternetAddress.loopbackIPv4);
    });
    tearDown(() async {
      await door.close();
      await dir.delete(recursive: true);
    });

    /// The program at the point where the station has the password.
    Future<(Process, StringBuffer)> typed({int within = 60000}) async {
      final p = await Process.start(Platform.resolvedExecutable, [
        'test/support/xprs_command_main.dart',
        'x1abcd@127.0.0.1',
        '-p',
        '${door.port}'
      ], environment: {
        'XPRS_TEST_DIR': dir.path,
        'XPRS_TEST_WITHIN': '$within'
      });
      final said = StringBuffer(), all = StringBuffer();
      p.stderr.transform(utf8.decoder).listen(said.write);
      var asked = 0;
      p.stdout.transform(utf8.decoder).listen((t) {
        all.write(t);
        if (asked == 0 && '$all'.contains('(yes/no)')) {
          asked = 1;
          p.stdin.writeln('yes');
        } else if (asked == 1 && '$all'.contains('(nsec) of')) {
          asked = 2;
          p.stdin.writeln('Some-Password1');
        }
      });
      final it = got.stream.first;
      expect(await it, 'Some-Password1');
      return (p, said);
    }

    test('is given up with the reason', () async {
      final (p, said) = await typed(within: 1500);
      expect(await p.exitCode, 255);
      expect('$said', contains('127.0.0.1 did not answer for 1 seconds'));
    });

    test('is left with Ctrl-C', () async {
      final (p, _) = await typed();
      p.kill(ProcessSignal.sigint);
      expect(await p.exitCode.timeout(const Duration(seconds: 10)), 255);
    });
  });

  test('a wrong command line is explained', () async {
    final (code, said) = await _run(['--no-such-option']);
    expect(code, 2);
    expect(said, contains('Usage: xprs'));
  });
}
