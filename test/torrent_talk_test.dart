// The `xprs` command and the program that keeps the torrents: what they say to
// each other, when that program may end, and the words that are for it.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/terminal/client/torrent_keeper_io.dart';
import 'package:xprs_core/src/services/terminal/client/torrent_talk.dart';
import 'package:xprs_core/src/services/terminal/client/xprs_command.dart';
import 'package:xprs_core/src/services/terminal/term_shell.dart';
import 'package:xprs_core/src/util/typed_path.dart';

void main() {
  test('a line is one thing said, however it arrives', () async {
    final all = utf8.encode('${keeperSays({'say': 'Größe\nzwei'})}nonsense\n[1]\n${keeperSays({'exit': 0})}');
    final got = await keeperLines(Stream.fromIterable([
      for (var i = 0; i < all.length; i += 3) all.sublist(i, i + 3 > all.length ? all.length : i + 3)
    ])).toList();
    expect(got, [
      {'say': 'Größe\nzwei'},
      {'exit': 0}
    ]);
  });

  test('it may end when nothing is left to do', () {
    expect((commands: 0, loading: 0, kept: 0, reading: 0, gives: false).none, isTrue);
    expect((commands: 1, loading: 0, kept: 0, reading: 0, gives: false).none, isFalse);
    expect((commands: 0, loading: 1, kept: 0, reading: 0, gives: false).none, isFalse);
    expect((commands: 0, loading: 0, kept: 1, reading: 0, gives: false).none, isFalse);
    expect((commands: 0, loading: 0, kept: 0, reading: 1, gives: false).none, isFalse);
    // Room for the torrents of others: it stays on for them.
    expect((commands: 0, loading: 0, kept: 0, reading: 0, gives: true).none, isFalse);
    expect((commands: 1, loading: 0, kept: 0, reading: 0, gives: false).goesOn, isFalse);
  });

  test('a folder as somebody types it', () {
    String at(String s) => typedPath(s, home: '/home/ana', cwd: '/home/ana/Desk');
    expect(at('~'), '/home/ana');
    expect(at('~/Films'), '/home/ana/Films');
    expect(at('Films/New '), '/home/ana/Desk/Films/New');
    expect(at('../Films/./a//b/'), '/home/ana/Films/a/b');
    expect(at('/mnt/disk'), '/mnt/disk');
    expect(at('/../..'), '/');
    expect(keeperFolderFor('/home/ana'), '/home/ana/XPRS/Torrents');
    expect(keeperFolderFor('/data/h', termux: true), '/data/h/XPRS/Torrents');
    expect(keeperFolderFor('/data/h', termux: true, shared: true),
        '/data/h/storage/shared/XPRS/Torrents');
  });

  test('the words for it', () {
    XprsCommandLine p(String s) => XprsCommandLine.parse(s.split(' '));
    expect(p('torrents stop').keeper, 'stop');
    expect(p('torrents --keeper').keeper, 'keeper');
    expect(p('torrents').keeper, 'shell');
    expect(p('torrents').line, '');
    expect(p('torrents pause 2').line, 'pause 2');
    expect(XprsCommandLine.parse(['torrents', 'folder', 'My Films']).line, "folder 'My Films'");
    expect(TermShell.words(XprsCommandLine.parse(['torrents', 'get', "Ana's walk", r'a\b']).line),
        ['get', "Ana's walk", r'a\b']);
    expect(p('x1abcd').target?.user, 'X1ABCD');
    expect(p('get X6ABCD').torrent?.verb, 'get');
  });

  test('a folder that may not hold a socket: it says so and ends', () async {
    // The address of a socket is a short one: this stands for a system that
    // refuses it, as Android does in some folders.
    final top = Directory.systemTemp.createTempSync('keeper');
    addTearDown(() => top.deleteSync(recursive: true));
    final home = Directory('${top.path}/${'a' * 120}')..createSync();
    final said = <String>[];
    expect(await XprsTorrentKeeper(home.path).run(said.add), 1);
    expect(said.single, startsWith('no '));
    expect(said.single.length, greaterThan(4));
    expect(File(XprsTorrentKeeper.lockOf(home.path)).readAsStringSync(), contains('ends'));
  }, testOn: 'linux');

  test('one has the torrents: the second sees that they are taken', () async {
    final home = Directory.systemTemp.createTempSync('keeper');
    addTearDown(() => home.deleteSync(recursive: true));
    // Another process has the lock (within one process it is always free).
    final hold = File('${home.path}/hold.py')
      ..writeAsStringSync('import fcntl,sys\n'
          'f=open(sys.argv[1],"a+")\nfcntl.lockf(f,fcntl.LOCK_EX)\n'
          'f.write("1 up\\n");f.flush()\nprint("held",flush=True)\nsys.stdin.read()\n');
    final p = await Process.start(
        'python3', [hold.path, XprsTorrentKeeper.lockOf(home.path)]);
    addTearDown(p.kill);
    await p.stdout.first;
    final said = <String>[];
    expect(await XprsTorrentKeeper(home.path).run(said.add), 3);
    expect(said, ['taken']);
    expect(FileSystemEntity.typeSync(XprsTorrentKeeper.socketOf(home.path)),
        FileSystemEntityType.notFound);
  }, testOn: 'linux');
}
