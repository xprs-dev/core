// The terminal of one wapp alone (`xprs torrents`): its folders, numbers, an
// answer that takes its time, and a line given with the program.
import 'dart:async';
import 'dart:convert';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/terminal/wapp_shell.dart';
import 'package:xprs_core/src/services/wapps/geoui/geoui_ast.dart';
import 'package:xprs_core/src/services/wapps/text/text_wapp.dart';

/// Two folders; `get` answers when [ready] is done, `bad` says it did not work.
class _Two implements TextWapp {
  final got = <String>[];
  final stopped = <String>[];
  Completer<void> ready = Completer<void>();
  bool closed = false;

  @override
  String get name => 'torrents';
  @override
  String get title => 'Torrents';
  @override
  List<GeoUiBlock> get screens => const [];
  @override
  List<GeoUiBlock> get commands => [
        const GeoUiBlock(keyword: 'command', name: 'torrents', decls: {
          'folders': GeoUiBool(true),
          'pages': GeoUiBool(true),
        }),
        const GeoUiBlock(keyword: 'command', name: 'get', decls: {'tip': GeoUiString('get 2 loads it.')}),
        const GeoUiBlock(keyword: 'command', name: 'bad', decls: {'tip': GeoUiString('fails.')}),
      ];
  @override
  String words(String label) => label;
  @override
  void Function(Map<String, dynamic> msg)? onMessage;
  @override
  void Function(String why)? onEnd;

  @override
  Future<void> send(Map<String, dynamic> c, {void Function(Map<String, dynamic> msg)? onMessage}) async {
    final to = onMessage ?? this.onMessage!;
    final args = '${c['args'] ?? ''}';
    switch (c['command']) {
      case 'cli.open':
        to({'type': 'cli.print', 'text': args.isEmpty ? 'first page' : 'page of $args'});
      case 'cli.ls':
        to(switch (args) {
          '' => {
              'type': 'cli.ls',
              'rows': [
                {'name': 'Harbour', 'dir': true},
                {'name': '2026', 'dir': true},
              ]
            },
          '1' || 'Harbour' => {
              'type': 'cli.ls',
              'rows': [
                {'name': 'Route.txt'}
              ]
            },
          _ => {'type': 'cli.ls', 'none': true},
        });
      case 'cli.run' when c['cli'] == 'get':
        got.add(args);
        to({'type': 'cli.wait', 'text': 'Looking for it'});
        unawaited(ready.future.then((_) {
          this.onMessage!({'type': 'cli.print', 'text': 'loaded $args'});
          this.onMessage!({'type': 'cli.over'});
        }));
      case 'cli.run' when c['cli'] == 'bad':
        to({'type': 'cli.bad', 'text': 'It did not work.'});
      case 'cli.stop':
        stopped.add('stop');
    }
  }

  @override
  void close() => closed = true;
}

void main() {
  late _Two w;
  late StringBuffer out;
  late WappShell s;
  var left = false;

  void type(String t) => s.feed(utf8.encode(t));
  Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 60));
  String said() => '$out'.replaceAll(RegExp('\x1b\\[[0-9;?]*[A-Za-z]'), '');

  setUp(() {
    w = _Two();
    out = StringBuffer();
    left = false;
    s = WappShell(() async => w, name: 'torrents', out: out.write, exit: () => left = true);
    addTearDown(s.close);
  });

  test('the first page and a prompt of its own, nothing of a station', () async {
    await s.start();
    await settle();
    expect(said(), contains('first page'));
    expect(said(), endsWith('torrents> '));
    out.clear();
    type('help\r');
    await settle();
    expect(said(), contains('get 2 loads it.'));
    for (final word in ['whoami', '/settings', 'connection', 'Every feature']) {
      expect(said(), isNot(contains(word)), reason: word);
    }
    type('exit\r');
    await settle();
    expect(left, isTrue);
  });

  test('an answer that takes its time holds the prompt, what is typed waits for it', () async {
    await s.start();
    await settle();
    out.clear();
    type('get 2\r');
    await settle();
    expect(said(), contains('Looking for it'));
    expect(said(), isNot(contains('loaded')));
    type('bad\r');
    await settle();
    expect(said(), isNot(contains('did not work')));
    w.ready.complete();
    await settle();
    expect(said(), stringContainsInOrder(['loaded 2', 'It did not work.']));
  });

  test('Ctrl-C ends the waiting, and the wapp is told', () async {
    await s.start();
    await settle();
    type('get 2\r');
    await settle();
    expect(w.stopped, isEmpty);
    type('\x03');
    await settle();
    expect(w.stopped, ['stop']);
    out.clear();
    type('bad\r');
    await settle();
    expect(said(), contains('It did not work.'));
  });

  test('up from the first folder stays there, or leaves to where it was opened', () async {
    await s.start();
    await settle();
    out.clear();
    type('cd ..\r');
    await settle();
    expect(said(), contains('This is the first folder.'));
    expect(s.sh.cwd, ['torrents']);
    var back = 0;
    final from = WappShell(() async => _Two(),
        name: 'torrents', out: (_) {}, exit: () {}, leave: () => back++);
    addTearDown(from.close);
    await from.start();
    await settle();
    from.feed(utf8.encode('cd ..\r'));
    await settle();
    expect(back, 1);
  });

  test('cd to the top from inside shows the list, and is no way out', () async {
    await s.start();
    await settle();
    type('cd Harbour\r');
    await settle();
    expect(s.sh.cwd, ['torrents', 'Harbour']);
    out.clear();
    type('cd /\r');
    await settle();
    expect(s.sh.cwd, ['torrents']);
    expect(said(), contains('first page'));
    expect(said(), isNot(contains('This is the first folder.')));
  });

  test('a number is the line of the list, never the beginning of a name', () async {
    await s.start();
    await settle();
    out.clear();
    type('cd 20\r');
    await settle();
    expect(said(), contains('No such folder'));
    expect(s.sh.cwd, ['torrents']);
    type('cd har\r');
    await settle();
    expect(s.sh.cwd, ['torrents', 'Harbour']);
  });

  test('one line given with the program: its answer alone, and whether it worked', () async {
    w.ready.complete();
    await s.once('get 2');
    expect(said(), contains('loaded 2'));
    expect(said(), isNot(contains('first page')));
    expect(said(), isNot(contains('torrents>')));
    expect(s.failed, isFalse);
    await s.once('bad');
    expect(s.failed, isTrue);
    await s.once('get 3');
    expect(s.failed, isFalse);
    await s.once('dance');
    expect(s.failed, isTrue, reason: 'no such command');
    expect(w.got, ['2', '3']);
  });
}
