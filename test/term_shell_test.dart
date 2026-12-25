import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/terminal/term_line.dart';
import 'package:xprs_core/src/services/terminal/term_shell.dart';

class MapTree implements TermTree {
  final Map<String, List<TermEntry>> dirs;
  MapTree(this.dirs);
  @override
  Future<List<TermEntry>?> list(List<String> path) async =>
      dirs['/${path.join('/')}'];
}

final tree = MapTree({
  '/': const [
    TermEntry('chat', dir: true),
    TermEntry('blog', dir: true),
    TermEntry('bots', dir: true),
    TermEntry('.hidden', dir: true),
  ],
  '/.hidden': const [],
  '/blog': const [],
  '/bots': const [],
  '/chat': const [
    TermEntry('radio-club', dir: true, info: 'X5NPUE 12 members'),
    TermEntry('radio-net', dir: true),
    TermEntry('family', dir: true),
    TermEntry('Big Room', dir: true),
    TermEntry('notes.txt'),
  ],
  '/chat/radio-club': const [TermEntry('Repeaters', dir: true)],
  '/chat/radio-club/Repeaters': const [],
  '/chat/radio-net': const [],
  '/chat/family': const [],
  '/chat/Big Room': const [],
});

void main() {
  test('a folded line keeps the spaces it begins with', () {
    expect(TermShell.wrapTo(r'     /\  / ^^ \', 0, 40), r'     /\  / ^^ \');
    expect(TermShell.wrapTo('  1. Strike', 0, 40), '  1. Strike');
    expect(TermShell.wrapTo('one two three four five six seven', 0, 20), 'one two three four\nfive six seven');
    expect(TermShell.wrapTo('  1. one two three four five six seven', 0, 22), '  1. one two three\nfour five six seven');
    expect(TermShell.wrapTo('', 0, 40), '');
  });

  late TermShell sh;
  late StringBuffer out;
  var ended = false;

  setUp(() {
    out = StringBuffer();
    ended = false;
    sh = TermShell(
        user: 'X1WATT',
        host: 'X3N5K5',
        tree: tree,
        out: out.write,
        exit: () => ended = true);
  });

  String plain() => out
      .toString()
      .replaceAll(RegExp(r'\x1b\[[0-9;]*[A-Za-z]'), '')
      .replaceAll('\r', '');

  Future<String> run(String cmd) async {
    out.clear();
    await sh.run(cmd);
    return plain();
  }

  Future<void> type(String s) async {
    sh.line.feed(Uint8List.fromList(utf8.encode(s)));
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
  }

  test('a line in colors: each character its own, folded like any other', () {
    sh.color = true;
    expect(sh.inked('ab c', '0909000a'), '\x1b[38;5;9mab\x1b[0m \x1b[38;5;10mc\x1b[0m');
    sh.width = 20;
    final long = List.filled(9, 'word').join(' ');
    final o = sh.inked(long, '0b' * long.length);
    expect(o.replaceAll(RegExp(r'\x1b\[[0-9;]*m'), ''), sh.wrap(long, 0));
    expect(o.split('\n').every((l) => l.startsWith('\x1b[38;5;11m') && l.endsWith('\x1b[0m')), isTrue);
    // Ink that does not fit, or is none, colors nothing.
    expect(sh.inked('ab', '09'), 'ab');
    expect(sh.inked('ab', '1b[H'), 'ab');
    sh.color = false;
    expect(sh.inked('ab', '0909'), 'ab');
  });

  test('the prompt names who, where and the folder', () async {
    expect(sh.prompt(), r'x1watt@x3n5k5:/$ ');
    await run('cd chat');
    expect(sh.prompt(), r'x1watt@x3n5k5:/chat$ ');
  });

  test('cd in, cd .., cd /, cd -, and a folder that is not there', () async {
    await run('cd chat/radio-club');
    expect(sh.path, '/chat/radio-club');
    await run('cd ..');
    expect(sh.path, '/chat');
    await run('cd /');
    expect(sh.path, '/');
    await run('cd -');
    expect(sh.path, '/chat');
    expect(await run('cd nowhere'), 'cd: nowhere: No such folder\n');
    expect(await run('cd notes.txt'), contains('No such folder'));
    await run('cd "Big Room"');
    expect(sh.path, '/chat/Big Room');
    await run(r'cd ../Big\ Room/..');
    expect(sh.path, '/chat');
    await run('cd');
    expect(sh.path, '/');
  });

  test('ls lists, hides dot names unless -a, and patterns filter', () async {
    expect(await run('ls'), isNot(contains('.hidden')));
    expect(await run('ls -a'), contains('.hidden/'));
    await run('cd chat');
    final all = await run('ls');
    expect(all, contains('radio-club/'));
    expect(all, contains('notes.txt'));
    final radio = await run('ls radio*');
    expect(radio, contains('radio-club/'));
    expect(radio, contains('radio-net/'));
    expect(radio, isNot(contains('family')));
    expect(await run('ls *.txt'), 'notes.txt\n');
    expect(await run('ls ?amily'), contains('family/'));
    expect(await run('ls [f]*'), contains('family/'));
    expect(await run('ls [!fr]*'), contains("'Big Room'/"));
    expect(await run('ls zz*'), contains("cannot access 'zz*'"));
  });

  test('ls of one folder shows its inside, ls -l shows the line', () async {
    expect(await run('ls chat/radio-club'), 'Repeaters/\n');
    final l = await run('ls -l /chat');
    expect(l.split('\n').first, startsWith('radio-club/'));
    expect(l, contains('radio-club/  X5NPUE 12 members'));
    expect(await run('ls -x'), contains('invalid option'));
  });

  test('unknown commands, pwd, whoami, exit', () async {
    expect(await run('frob'), 'frob: Unknown command. Type help to see all commands.\n');
    await run('cd chat');
    expect(await run('pwd'), '/chat\n');
    expect(await run('whoami'), 'x1watt\n');
    await run('exit');
    expect(ended, isTrue);
  });

  test('a line that is a command by its form alone', () async {
    final got = <String>[];
    sh.extra = {'choose': (sh, _) async => got.add(sh.rest)};
    await sh.run('2');
    expect(out.toString(), contains('Unknown command'));
    sh.bare = [(RegExp(r'^[0-9]{1,2}$'), 'choose')];
    await sh.run(' 12 ');
    await sh.run('123');
    await sh.run('2 apples');
    expect(got, ['12']);
    // A command of that name still wins, and so does one typed in full.
    await sh.run('choose 3');
    expect(got, ['12', '3']);
  });

  test('Tab completes commands, folders and escaped names', () async {
    var c = await sh.completeAt('l', 1);
    expect(c!.options, ['logout', 'ls']);
    c = await sh.completeAt('cd ch', 5);
    expect(c!.options, ['chat/']);
    expect(c.start, 3);
    c = await sh.completeAt('ls chat/ra', 10);
    expect(c!.options, ['chat/radio-club/', 'chat/radio-net/']);
    await run('cd chat');
    c = await sh.completeAt('cd B', 4);
    expect(c!.options, ["'Big Room'/"]);
    // cd offers folders only, ls offers files too.
    c = await sh.completeAt('cd n', 4);
    expect(c!.options, isEmpty);
    c = await sh.completeAt('ls n', 4);
    expect(c!.options, ['notes.txt']);
  });

  test('typing: Tab fills a single match, Enter runs, the prompt follows',
      () async {
    sh.line.start();
    await type('cd ch\t');
    expect(sh.line.line, 'cd chat/');
    await type('\r');
    expect(sh.path, '/chat');
    await type('cd ra\t');
    expect(sh.line.line, 'cd radio-');
    out.clear();
    await type('\t\t'); // twice: the choices are shown
    expect(plain(), contains('radio-club/'));
    expect(plain(), contains('radio-net/'));
  });

  test('the arrows walk the history and edit the line', () async {
    sh.line.start();
    await type('pwd\r');
    await type('whoami\r');
    await type('\x1b[A');
    expect(sh.line.line, 'whoami');
    await type('\x1b[A');
    expect(sh.line.line, 'pwd');
    await type('\x1b[B\x1b[B');
    expect(sh.line.line, '');
    await type('lx\x1b[Ds'); // left, insert
    expect(sh.line.line, 'lsx');
    await type('\x05\x7f'); // end, backspace
    expect(sh.line.line, 'ls');
    await type('\x03'); // Ctrl-C drops it
    expect(sh.line.line, '');
    expect(sh.line.history, ['pwd', 'whoami']);
  });

  test('Ctrl-D on an empty line ends; CR LF counts once', () async {
    sh.line.start();
    await type('pwd\r\n');
    expect(sh.line.history, ['pwd']);
    await type('\x04');
    expect(ended, isTrue);
  });

  test('keys typed while a command runs are taken up after it', () async {
    sh.line.start();
    await type('cd chat\rpwd\rls ra\t');
    for (var i = 0; i < 10; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(plain(), contains('/chat\n'));
    expect(sh.line.line, 'ls radio-');
  });

  test('a secret is asked without showing or keeping it', () async {
    String? got;
    final s2 = TermShell(
        user: 'X1WATT',
        host: 'X3N5K5',
        tree: tree,
        out: out.write,
        exit: () {},
        extra: {'pin': (sh, _) async => got = await sh.line.askSecret('PIN: ')});
    s2.line.start();
    s2.line.feed(Uint8List.fromList('pin\r12345678\rpwd\r'.codeUnits));
    for (var i = 0; i < 20; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(got, '12345678');
    expect(plain(), contains('PIN: '));
    expect(plain(), isNot(contains('1234')));
    expect(s2.line.history, ['pin', 'pwd']);
  });

  test('Tab after a character outside the basic plane', () async {
    sh.line.start();
    await type('ls \u{1F600} ch\t');
    expect(sh.line.line, 'ls \u{1F600} chat/');
  });

  test('words: quotes and backslashes as in sh', () {
    expect(TermShell.words(r'''ls "a b" 'c d' e\ f g'''),
        ['ls', 'a b', 'c d', 'e f', 'g']);
    for (final n in ['plain', 'Big Room', "Anna's", 'a "b"', "it's \\ \"x\"", 'x*']) {
      expect(TermShell.words(TermShell.quote(n)), [n], reason: TermShell.quote(n));
    }
    expect(TermShell.quote('Big Room'), "'Big Room'");
    expect(TermShell.quote("Anna's room"), '"Anna\'s room"');
  });

  test('Tab writes a name with spaces in quotes, also half typed ones', () async {
    final names = _Names({
      '': ['Global chat', 'Global news', 'Regional chat', "Anna's room"],
      'Regional chat': ['Two words'],
    });
    final o = StringBuffer();
    final t = TermShell(user: 'X1AAAA', host: 'X3', tree: names, out: o.write, exit: () {});
    t.line.start();
    Future<String> tab(String typed) async {
      t.line.feed(Uint8List.fromList('\x15$typed\t'.codeUnits));
      for (var i = 0; i < 10; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      return t.line.line;
    }

    expect(await tab('cd reg'), "cd 'Regional chat'/");
    expect(await tab("cd 'Reg"), "cd 'Regional chat'/");
    expect(await tab('cd "Regional c'), "cd 'Regional chat'/");
    expect(await tab(r'cd Regional\ c'), "cd 'Regional chat'/");
    expect(await tab("cd 'Regional chat'/t"), "cd 'Regional chat'/'Two words'/");
    expect(await tab('cd an'), 'cd "Anna\'s room"/');
    expect(await tab('cd glo'), "cd 'Global ", reason: 'as far as they agree');
    expect(await tab("cd 'Global n"), "cd 'Global news'/");
    o.clear();
    await t.run('ls');
    expect('$o', allOf(contains("'Global chat'/"), contains('"Anna\'s room"/')));
    await t.run("cd 'Regional chat'/'Two words'/");
    expect(t.path, '/Regional chat/Two words');
  });

  test('a line longer than a phone is wide is drawn once, and edited in place',
      () async {
    // A small terminal: what is on it after everything the editor wrote.
    const w = 20;
    final rows = <List<String>>[List.filled(w, ' ')];
    var y = 0, x = 0;
    void put(String s) {
      for (final m in RegExp(r'\x1b\[(\d*)([A-Z])|([\s\S])').allMatches(s)) {
        final n = int.tryParse(m[1] ?? '') ?? 1;
        void line() {
          y++;
          if (y == rows.length) rows.add(List.filled(w, ' '));
        }

        switch (m[2]) {
          case 'A':
            y -= n;
          case 'B':
            y += n;
          case 'C':
            x += n;
          case 'D':
            x -= n;
          case 'K':
            for (var i = x; i < w; i++) {
              rows[y][i] = ' ';
            }
          case 'J':
            for (var i = x; i < w; i++) {
              rows[y][i] = ' ';
            }
            rows.removeRange(y + 1, rows.length);
          case null:
            if (m[3] == '\r') {
              x = 0;
            } else if (m[3] == '\n') {
              line();
            } else {
              if (x == w) {
                x = 0;
                line();
              }
              rows[y][x++] = m[3]!;
            }
        }
      }
    }

    String screen() => rows.map((r) => r.join().trimRight()).join('\n').trimRight();
    final said = <String>[];
    late final TermLine l;
    l = TermLine(
        write: put,
        prompt: () => 'room> ',
        onEnd: () {},
        width: () => w,
        onLine: (t) async {
          said.add(t);
          l.unwrite();
          put('ok\r\n');
        });
    l.start();
    void keys(String s) => l.feed(Uint8List.fromList(utf8.encode(s)));
    keys('abcdefghijklmn'); // fills the first row exactly
    expect(screen(), 'room> abcdefghijklmn');
    keys('opqrstuvwxyz0123456789');
    expect(screen(), 'room> abcdefghijklmn\nopqrstuvwxyz01234567\n89');
    l.interject('news\n');
    expect(screen(), 'news\nroom> abcdefghijklmn\nopqrstuvwxyz01234567\n89');
    keys('\x01'); // to the start, and one more there
    keys('X');
    expect(screen(), 'news\nroom> Xabcdefghijklm\nnopqrstuvwxyz0123456\n789');
    keys('\x7f\x05\x7f\x7f\x7f'); // take it out again, and three at the end
    expect(screen(), 'news\nroom> abcdefghijklmn\nopqrstuvwxyz0123456');
    keys('\r');
    await Future<void>.delayed(Duration.zero);
    expect(said, ['abcdefghijklmnopqrstuvwxyz0123456']);
    expect(screen(), 'news\nok\nroom>');
  });

  test('one key answers without Enter, and 0 leaves', () async {
    final screen = StringBuffer();
    var now = 1000;
    final got = <String?>[];
    late final TermLine l;
    l = TermLine(
        write: screen.write,
        prompt: () => '> ',
        onEnd: () => got.add('ended'),
        onLine: (t) async {
          if (t != 'play') return got.add('line $t');
          for (String? k = ''; k != null;) {
            got.add(k = await l.askKey('key? ', '123s'));
          }
        })
      ..nowMs = () => now;
    Future<void> keys(String s) async {
      l.feed(Uint8List.fromList(utf8.encode(s)));
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
    }

    l.start();
    await keys('play\r1'); // typed ahead of the question: not an answer
    expect(got, isEmpty);
    await keys('2'); // too soon to have been read
    expect(got, isEmpty);
    now += TermLine.keyRestMs;
    await keys('1');
    expect(got, ['1']);
    await keys('1'); // the second tap of a double tap
    expect(got, ['1']);
    now += TermLine.keyRestMs;
    await keys('\r 9x\t\x1b[A\x1b[C'); // Enter by habit, no such key, arrows
    expect(got, ['1']);
    l.interject('news\n'); // what others say stands above the question
    expect(screen.toString(), endsWith('news\r\n\rkey? \x1b[K'));
    await keys('S');
    expect(got, ['1', 's']);
    now += TermLine.keyRestMs;
    await keys('0');
    expect(got, ['1', 's', null]);
    await keys('ls\r'); // the command line is back
    expect(got.last, 'line ls');
    await keys('play\r');
    await keys('\x03'); // Ctrl-C leaves at once
    expect(got.last, isNull);
    await keys('play\r');
    await keys('\x04');
    expect(got.last, isNull);
    expect(l.history, ['play', 'ls', 'play']);
  });

  test('columns lay out across the width', () {
    final s = TermLine.columns(['a', 'bb', 'ccc', 'dddd'], 40);
    expect(s.split('\r\n').where((l) => l.isNotEmpty).length, 1);
  });
}

class _Names implements TermTree {
  _Names(this.of);
  final Map<String, List<String>> of;
  @override
  Future<List<TermEntry>?> list(List<String> path) async {
    if (path.isNotEmpty && !(of[path.sublist(0, path.length - 1).join('/')] ?? const []).contains(path.last)) return null;
    return [for (final n in of[path.join('/')] ?? const <String>[]) TermEntry(n, dir: true)];
  }
}
