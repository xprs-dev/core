import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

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

  test('a wrong command line is explained', () async {
    final (code, said) = await _run(['--no-such-option']);
    expect(code, 2);
    expect(said, contains('Usage: xprs'));
  });
}
