/// What the terminal does for its person: a program for a file, and the torrents
/// started with the computer.
library;

import 'dart:io';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/terminal/client/torrent_programs_io.dart';
import 'package:xprs_core/src/services/terminal/client/xprs_command.dart';

void main() {
  late Directory at;
  setUp(() => at = Directory.systemTemp.createTempSync('programs'));
  tearDown(() => at.deleteSync(recursive: true));

  Map<String, String> env(List<String> programs, {bool screen = true}) {
    for (final p in programs) {
      File('${at.path}/$p').writeAsStringSync('');
    }
    return {'PATH': at.path, 'HOME': at.path, if (screen) 'DISPLAY': ':0'};
  }

  test('a file goes to the system, a film to a player that is here', () {
    final p = TorrentPrograms(environment: env(['xdg-open', 'vlc']), system: 'linux');
    expect(p.choose('/t/Route.txt').command, ['xdg-open', '/t/Route.txt']);
    expect(p.choose('http://127.0.0.1:4/a', type: 'video/mp4').command, ['vlc', 'http://127.0.0.1:4/a']);
    final none = TorrentPrograms(environment: {'PATH': '/nowhere', 'DISPLAY': ':0'}, system: 'linux');
    expect(none.choose('/t/Route.txt').why, isNotEmpty);
  });

  test('without a screen it says so, and starts nothing', () {
    final p = TorrentPrograms(environment: env(['xdg-open'], screen: false), system: 'linux');
    expect(p.choose('/t/Route.txt').command, isEmpty);
    expect(p.choose('/t/Route.txt').why, contains('no screen'));
  });

  test('in Termux the phone shows it', () {
    final p = TorrentPrograms(
        environment: {'PREFIX': '/data/data/com.termux/files/usr'}, system: 'android');
    expect(p.choose('/t/a.jpg').command, ['termux-open', '/t/a.jpg']);
    expect(p.choose('http://127.0.0.1:4/a', type: 'audio/mpeg').command,
        ['termux-open', '--content-type', 'audio/mpeg', 'http://127.0.0.1:4/a']);
  });

  test('a file that is a program is not started', () {
    final p = TorrentPrograms(environment: env(['xdg-open']), system: 'linux');
    for (final f in ['/t/Holiday.desktop', '/t/setup.SH', '/t/x.AppImage']) {
      expect(p.choose(f).command, isEmpty, reason: f);
    }
  });

  test('a program that fails is said to have failed, one that stays is let be', () async {
    File('${at.path}/xdg-open')
        .writeAsStringSync('#!/bin/sh\ncase "\$1" in /bad) exit 3;; /long) sleep 5;; esac\n');
    await Process.run('chmod', ['755', '${at.path}/xdg-open']);
    final p = TorrentPrograms(
        environment: {'PATH': '${at.path}:${Platform.environment['PATH']}', 'DISPLAY': ':0'}, system: 'linux');
    expect(await p.show('/good'), '');
    expect(await p.show('/bad'), contains('could not show it'));
    expect(await p.show('/long'), '');
  });

  group('with the computer', () {
    final ran = <String>[];
    var linger = false;
    Future<ProcessResult> run(String p, List<String> a) async {
      final line = '$p ${a.join(' ')}';
      ran.add(line);
      if (line == 'loginctl enable-linger') linger = true;
      if (line == 'loginctl disable-linger') linger = false;
      return ProcessResult(0, 0, line.contains('show-user') ? 'Linger=${linger ? 'yes' : 'no'}\n' : '', '');
    }

    setUp(() {
      ran.clear();
      linger = false;
    });

    test('a service of this person, taken out again with everything it brought', () async {
      final s = TorrentStart('${at.path}/k', ['/opt/x y/xprs'],
          environment: {'HOME': at.path, 'USER': 'ana'}, run: run);
      expect(s.isOn, isFalse);
      expect(await s.set(true), contains('start with this computer'));
      expect(s.isOn, isTrue);
      final unit = File('${at.path}/.config/systemd/user/${TorrentStart.unit}').readAsStringSync();
      expect(unit, contains('ExecStart="/opt/x y/xprs" "torrents" "--keeper"\n'));
      expect(unit, contains('RestartPreventExitStatus=3'));
      expect(linger, isTrue);
      await s.set(false);
      expect(s.isOn, isFalse);
      expect(linger, isFalse, reason: 'it was us who asked for it');
    });

    test('an account that ran without a login before goes on doing so', () async {
      linger = true;
      final s = TorrentStart('${at.path}/k', ['xprs'], environment: {'HOME': at.path, 'USER': 'ana'}, run: run);
      await s.set(true);
      await s.set(false);
      expect(ran, isNot(contains('loginctl disable-linger')));
      expect(linger, isTrue);
    });

    test('without systemd the command is said', () async {
      final s = TorrentStart('${at.path}/k', ['/opt/xprs'],
          environment: {'HOME': at.path}, run: (p, a) async => ProcessResult(0, 1, '', ''));
      await expectLater(s.set(true),
          throwsA(isA<StateError>().having((e) => e.message, 'says', contains('/opt/xprs torrents --keeper\n'))));
      expect(s.isOn, isFalse);
    });

    test('in Termux a script of Termux:Boot', () async {
      final s = TorrentStart('${at.path}/k', ['/p/runtime', '/p/xprs.aot'],
          environment: {'HOME': at.path, 'PREFIX': '/data/data/com.termux/files/usr'}, run: Process.run);
      expect(await s.set(true), contains('Termux:Boot'));
      final f = File('${at.path}/.termux/boot/xprs-torrents');
      expect(f.readAsStringSync(), contains("exec '/p/runtime' '/p/xprs.aot' 'torrents' '--keeper'"));
      await s.set(false);
      expect(f.existsSync(), isFalse);
    });
  });

  test('start is understood', () {
    XprsCommandLine p(List<String> a) => XprsCommandLine.parse(['torrents', ...a]);
    expect((p(['start', 'on']).keeper, p(['start', 'on']).line), ('start', 'on'));
    expect((p(['start']).keeper, p(['start']).line), ('start', ''));
    expect(p(['start', 'maybe']).error, isNotEmpty);
    expect(p(['pause', '2']).keeper, 'shell');
  });
}
