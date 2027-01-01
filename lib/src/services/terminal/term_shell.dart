/*
 * TermShell -- the XPRS terminal as a Linux-like shell (app/docs/plan-ssh.md,
 * D4). Every feature is a folder: `cd chat`, `ls`, `ls *radio*`, `cd ..`,
 * with Tab completion and history from TermLine, and a prompt such as
 * `x1watt@x3n5k5:/chat$ `.
 *
 * What is in each folder comes from a [TermTree]; this file knows paths,
 * words, patterns and commands, and nothing of XPRS.
 */
import 'dart:async';

import 'term_line.dart';

/// One name in a folder.
class TermEntry {
  final String name;
  final bool dir;

  /// One short line for `ls -l` (who, how many, what it is).
  final String info;
  final DateTime? time;

  /// Something new is in it.
  final bool news;

  /// What kind of thing it is, in one word (`room`, `text`, `on/off`).
  final String type;

  /// It does something: its name is a command.
  final bool runs;

  /// It is a file that `set` changes.
  final bool editable;

  /// [info] is what somebody came to read: shown whole, however long.
  final bool whole;
  const TermEntry(this.name,
      {this.dir = false,
      this.info = '',
      this.time,
      this.news = false,
      this.type = '',
      this.runs = false,
      this.editable = false,
      this.whole = false});
}

/// What the folders hold. A path is its names from the root; the root is
/// the empty list.
abstract class TermTree {
  /// The entries of the folder at [path]; null when it is not a folder.
  Future<List<TermEntry>?> list(List<String> path);
}

/// Folders with files in them: settings, one value each.
abstract class TermFiles {
  /// What the file at [path] says; null when it is no file.
  Future<String?> readFile(List<String> path);

  /// Put [value] in it. Null when done, else why not.
  Future<String?> writeFile(List<String> path, String value);

  /// What it may say, when that is a choice; empty: anything.
  Future<List<String>> choices(List<String> path);
}

/// A place to talk in (a chat room). What is written goes to the others; a line
/// is a command when it begins with `/`, or when it is one of [bare] in the
/// form that word has as a command (`cd ..`, `like 13:23:59`), so that
/// "like that idea" is said and not obeyed.
class TermTalk {
  const TermTalk(
      {required this.prompt,
      required this.bare,
      required this.say,
      required this.list,
      this.timed = const {},
      this.complete});
  final String prompt;

  /// Those of [bare] that a time must follow, for the help.
  final Set<String> timed;

  /// Commands that need no `/`, each with the form of what follows it.
  final Map<String, RegExp> bare;
  final Future<void> Function(String words) say;

  /// `ls` without a folder: what was said here. False: not this `ls`.
  final Future<bool> Function(List<String> args) list;

  /// Tab inside words.
  final Future<TermCompletion?> Function(String words)? complete;

  /// This place, where [more] are commands too.
  TermTalk also(Map<String, RegExp> more) => TermTalk(
      prompt: prompt, say: say, list: list, timed: timed, complete: complete,
      bare: {...more, ...bare});

  /// Words alone, or with nothing but switches, are what the shell does.
  static final RegExp alone = RegExp(r'^$');
  static final Map<String, RegExp> shell = {
    'ls': RegExp(r'''^(-\S+(\s+|$))*(\S*|'[^']*'\S*|"[^"]*"\S*)$'''),
    'cd': RegExp(r'''^(\S*|'[^']*'\S*|"[^"]*"\S*)$'''),
    for (final w in const ['clear', 'exit', 'help', 'logout']) w: alone,
  };
}

/// A command the host adds (`read`, `say`, ...): run with its words, in the
/// folder the person is in.
typedef TermCommand = Future<void> Function(TermShell sh, List<String> args);

class TermShell {
  final String user;
  final String host;
  final TermTree tree;
  final void Function(String text) out;
  final void Function() exit;
  /// The commands of where the person is, beside the shell's own.
  Map<String, TermCommand> extra;

  /// A place where people talk: a line is words for the others, not a command,
  /// unless it has the shape of one. Null anywhere else.
  TermTalk? talk;

  /// Where `ls` lists what was said, but nothing is said by just writing: a page
  /// of posts, published with a command. Otherwise a folder like any other.
  Future<bool> Function(List<String> args)? posts;

  /// Told after `cd` into a folder: a chat room shows what was said in it.
  Future<void> Function(TermShell sh)? entered;

  /// The line being run without its first word, exactly as typed: what
  /// `say it is 5 o'clock` says.
  String rest = '';

  /// In the folder of a wapp: the forms of a whole line that make it one of the
  /// wapp's commands though it begins with no command (`"bare"`, wapps.md 6.1).
  List<(RegExp, String)> bare = const [];

  /// The commands of the host itself, in every folder (`password`), with
  /// one line of help for each.
  Map<String, TermCommand> own = const {};
  Map<String, String> ownHelp = const {};

  /// One line of help for each of [extra].
  Map<String, String> extraHelp;

  /// The folder a word is a command in, when it is one of another folder:
  /// they are told, and nothing is done here.
  String? Function(String word)? elsewhere;
  int width = 80;
  int height = 24;

  /// Colors, for a person at a terminal; a program reading the answer of one
  /// command gets plain text.
  bool color = false;

  /// What [args], typed after one of [extra], may become, for Tab: its options
  /// are whole arguments, not words.
  Future<TermCompletion?> Function(String command, String args)? options;

  static const blue = '1;34', bold = '1', dim = '2', yellow = '1;33',
      green = '1;32', cyan = '1;36', magenta = '1;35', red = '1;31';

  String paint(String style, String s) =>
      color && s.isNotEmpty ? '\x1b[${style}m$s\x1b[0m' : s;

  /// [text], broken at spaces to fit, each character in one of the 256 colors:
  /// [ink] has two hex digits for each (`00`: no color). A line whose ink is
  /// not as long as it is, or not hex, stays plain.
  String inked(String text, String ink) {
    final lines = wrapTo(text, 0, width);
    final chars = lines.runes.toList();
    if (!color || ink.length != chars.length * 2 || !_hex.hasMatch(ink)) return lines;
    final o = StringBuffer();
    var now = '00';
    for (var i = 0; i < chars.length; i++) {
      final c = chars[i] == 10 ? '00' : ink.substring(2 * i, 2 * i + 2);
      if (c != now) o.write(c == '00' ? '\x1b[0m' : '\x1b[38;5;${int.parse(c, radix: 16)}m');
      now = c;
      o.writeCharCode(chars[i]);
    }
    if (now != '00') o.write('\x1b[0m');
    return '$o';
  }

  static final RegExp _hex = RegExp(r'^[0-9a-f]+$');

  static final RegExp _marks = RegExp(r'(https?://[^\s]+)'
      r'|((?:\d{4}-\d\d-\d\d )?\b\d\d:\d\d(?::\d\d)?\b|\b\d{4}-\d\d-\d\d\b)'
      r'|((?<![\w#&])#[A-Za-z0-9][A-Za-z0-9_-]+)'
      r'|((?<!\w)@[A-Za-z0-9][A-Za-z0-9-]+)'
      r'|(\bX[1-6][A-Z0-9]{2,5}\b)');

  /// [text] with what one looks for in it standing out: links, times, groups,
  /// people. For words that have no color yet.
  String rich(String text) => !color
      ? text
      : text.replaceAllMapped(
          _marks,
          (m) => paint(
              m[1] != null
                  ? '4;36'
                  : m[2] != null
                      ? '33'
                      : m[3] != null
                          ? blue
                          : m[4] != null
                              ? yellow
                              : '36',
              m[0]!));

  /// An answer that something went wrong, one that it went well, and one that
  /// only tells.
  /// The shell said so of the last line: no such command, no such folder.
  bool wrong = false;

  /// What did not work was said by whoever was asked (a wapp): the shell does
  /// not say it once more in its own words.
  bool told = false;
  void bad(String s) {
    wrong = true;
    say('${paint(red, wrap(s, 0))}\n');
  }

  void good(String s) => say('${paint(green, wrap(s, 0))}\n');
  void tell(String s) => say('${rich(wrap(s, 0))}\n');

  /// What Tab lists, in the colors of `ls`.
  String _option(String o) => o.endsWith('/')
      ? paint(blue, o)
      : RegExp(r'^\d').hasMatch(o)
          ? paint('33', o)
          : o.startsWith('#')
              ? paint(blue, o)
              : _isCommand(o.startsWith('/') ? o.substring(1) : o)
                  ? paint(green, o)
                  : paint(bold, o);

  /// [text] after [used] columns, broken at spaces to fit the terminal, its
  /// next lines under its first.
  String wrap(String text, int used) => wrapTo(text, used, width);

  /// The same for a terminal of [width]; [first] is where the first line begins
  /// when that is further on.
  static String wrapTo(String text, int used, int width, {int? first}) {
    final room = width - used;
    if (room < 20) return text;
    final out = <String>[];
    var gone = (first ?? used) - used;
    for (final line in text.split('\n')) {
      var at = StringBuffer();
      var n = 0;
      // A line keeps the spaces it begins with: a drawing, a numbered choice.
      final lead = line.length - line.trimLeft().length;
      final keeps = lead > 0 && lead < line.length && lead < room - gone;
      if (keeps) {
        at.write(' ' * lead);
        n = lead;
      }
      var begun = false;
      for (final w in (keeps ? line.substring(lead) : line).split(' ')) {
        final l = w.runes.length;
        if (begun && n + 1 + l > room - gone) {
          gone = 0;
          out.add('$at');
          at = StringBuffer();
          n = 0;
          begun = false;
        }
        if (begun) {
          at.write(' ');
          n++;
        }
        at.write(w);
        n += l;
        begun = true;
      }
      out.add('$at');
    }
    return out.join('\n${' ' * used}');
  }

  /// Takes a page a wapp drew for a screen with pictures and buttons (the value
  /// of a `$type:"scene"` field), from whoever is there with such a screen.
  /// Null: a terminal, where a wapp writes lines.
  void Function(Map<String, dynamic> scene)? scene;

  List<String> cwd = [];
  List<String> _previous = [];
  late final TermLine line;

  TermShell({
    required this.user,
    required this.host,
    required this.tree,
    required this.out,
    required this.exit,
    this.extra = const {},
    this.extraHelp = const {},
    this.entered,
  }) {
    line = TermLine(
      write: out,
      onLine: run,
      onEnd: exit,
      prompt: prompt,
      complete: completeAt,
      width: () => width,
    )..paint = _option;
  }

  static const builtins = [
    'cat', 'cd', 'clear', 'exit', 'help', 'history', 'logout', 'ls', 'pwd', 'set', 'whoami'
  ];

  String get path => '/${cwd.join('/')}';

  /// What the prompt calls the folder they are in, when its name in the path is
  /// only a number (an e-mail: its title). `cd` and `pwd` go by the path.
  String placeName = '';

  String get _place => placeName.isEmpty || cwd.isEmpty
      ? path
      : '/${[...cwd.take(cwd.length - 1), placeName].join('/')}';

  /// Another prompt than user, station and path: a shell of one wapp on the
  /// computer of the person has none of them.
  String Function()? asks;

  /// Is a number typed where a name goes the number of a line in the list shown
  /// last, and never the beginning of a name (`cd 20`, beside a folder "2026")?
  bool byNumber = false;

  String prompt() => asks != null && talk == null
      ? '${paint(blue, asks!())}${paint(bold, '>')} '
      : talk != null
      ? '${paint(yellow, talk!.prompt)}${paint(cyan, '>')} '
      : '${paint(green, user.toLowerCase())}${paint(dim, '@${host.toLowerCase()}')}:'
          '${paint(blue, _place)}${paint(bold, '\$')} ';

  void say(String s) => out(s.replaceAll('\n', '\r\n'));

  /// Words somebody else wrote, made safe for a terminal: without control
  /// characters nobody can move the cursor, set a title or fake a prompt, and
  /// without direction marks nobody can turn a line around.
  static String safe(String s) => s.replaceAll(
      RegExp('[\\x00-\\x08\\x0b-\\x1f\\x7f-\\x9f\\u200e\\u200f'
          '\\u202a-\\u202e\\u2066-\\u2069]'),
      '');

  // ---- words ----

  /// A command line split into words: quotes and backslashes as in sh.
  static List<String> words(String s) {
    final out = <String>[];
    final w = StringBuffer();
    var inWord = false;
    String? q;
    for (var i = 0; i < s.length; i++) {
      final c = s[i];
      if (q != null) {
        if (c == q) {
          q = null;
        } else if (c == '\\' && q == '"' && i + 1 < s.length) {
          w.write(s[++i]);
        } else {
          w.write(c);
        }
        continue;
      }
      if (c == '\\' && i + 1 < s.length) {
        w.write(s[++i]);
        inWord = true;
      } else if (c == '"' || c == "'") {
        q = c;
        inWord = true;
      } else if (c == ' ' || c == '\t') {
        if (inWord) out.add(w.toString());
        w.clear();
        inWord = false;
      } else {
        w.write(c);
        inWord = true;
      }
    }
    if (inWord) out.add(w.toString());
    return out;
  }

  /// [name] written so that [words] gives it back, as `ls` and Tab write it
  /// on Linux: as it is, or in quotes when it has spaces or signs in it.
  static String quote(String name) =>
      RegExp(r'''^[^\s'"\\*?\[\]]+$''').hasMatch(name)
          ? name
          : name.contains("'")
              ? '"${name.replaceAllMapped(RegExp(r'["\\]'), (m) => '\\${m[0]}')}"'
              : "'$name'";

  // ---- paths and patterns ----

  /// [p] resolved against the current folder: `/`, `..`, `.`, `~`.
  List<String> resolve(String p) {
    final parts = p.startsWith('/') || p == '~' || p.startsWith('~/')
        ? <String>[]
        : List.of(cwd);
    final rest = p.startsWith('~') ? p.substring(1) : p;
    for (final seg in rest.split('/')) {
      if (seg.isEmpty || seg == '.') continue;
      if (seg == '..') {
        if (parts.isNotEmpty) parts.removeLast();
      } else {
        parts.add(seg);
      }
    }
    return parts;
  }

  static bool hasPattern(String s) => RegExp(r'[*?\[]').hasMatch(s);

  /// A shell pattern (`*`, `?`, `[abc]`, `[a-z]`, `[!x]`) as a RegExp.
  static RegExp pattern(String glob) {
    final b = StringBuffer('^');
    for (var i = 0; i < glob.length; i++) {
      final c = glob[i];
      if (c == '*') {
        b.write('.*');
      } else if (c == '?') {
        b.write('.');
      } else if (c == '[') {
        final end = glob.indexOf(']', i + 2);
        if (end < 0) {
          b.write(r'\[');
          continue;
        }
        var set = glob.substring(i + 1, end);
        final not = set.startsWith('!') || set.startsWith('^');
        if (not) set = set.substring(1);
        b.write('[${not ? '^' : ''}${set.replaceAll('\\', r'\\').replaceAll(']', r'\]')}]');
        i = end;
      } else {
        b.write(RegExp.escape(c));
      }
    }
    b.write(r'$');
    return RegExp(b.toString());
  }

  /// What [arg] names: one path, or every path its pattern matches (a
  /// pattern only in the last part, as most people use one).
  Future<List<List<String>>> expand(String arg) async {
    final p = resolve(arg);
    if (p.isEmpty || !hasPattern(p.last)) return [await _asNamed(p)];
    final parent = await _asNamed(p.sublist(0, p.length - 1));
    final entries = await tree.list(parent) ?? const [];
    final re = pattern(p.last);
    final showHidden = p.last.startsWith('.');
    return [
      for (final e in entries)
        if (re.hasMatch(e.name) && (showHidden || !e.name.startsWith('.')))
          [...parent, e.name]
    ];
  }

  // ---- running ----

  bool _isCommand(String word) =>
      builtins.contains(word) || extra.containsKey(word) || own.containsKey(word);

  Future<void> run(String text) async {
    final t = talk;
    if (t != null && text.trim().isNotEmpty) {
      var l = text.trim();
      final word = l.split(RegExp(r'\s')).first;
      if (l.startsWith('/') && !l.startsWith('//')) {
        // Never said by mistake: a command nobody knows is told, not posted.
        if (!_isCommand(word.substring(1))) {
          if (_otherFolder(word.substring(1))) return;
          return bad('$word: Unknown command. Type /help to see all commands. Type // to write a line that begins with /');
        }
        l = l.substring(1);
      } else {
        final after = l.substring(word.length).trim();
        final form = t.bare[word] ?? TermTalk.shell[word];
        if (form == null || !form.hasMatch(after)) {
          return t.say(l.startsWith('//') ? l.substring(1) : l);
        }
      }
      text = l;
    }
    final w = words(text.trim());
    if (w.isEmpty) return;
    final sp = text.trim().indexOf(RegExp(r'\s'));
    rest = sp < 0 ? '' : text.trim().substring(sp).trim();
    final cmd = w.first;
    final args = w.sublist(1);
    switch (cmd) {
      case 'cd':
        return _cd(args);
      case 'ls':
        return _ls(args);
      case 'cat':
        return _cat(args);
      case 'set':
        return _set(args);
      case 'pwd':
        return say('$path\n');
      case 'whoami':
        return say('${user.toLowerCase()}\n');
      case 'clear':
        return out('\x1b[H\x1b[2J');
      case 'history':
        final h = line.history;
        for (var i = 0; i < h.length; i++) {
          say('${paint(dim, '${i + 1}'.padLeft(5))}  ${rich(h[i])}\n');
        }
        return;
      case 'help':
        return _help();
      case 'exit':
      case 'logout':
        return exit();
    }
    final x = extra[cmd] ?? own[cmd];
    if (x != null) return x(this, args);
    // A line that is a command by its form alone: `2` picks a choice in a game.
    for (final (form, name) in bare) {
      final c = extra[name];
      if (c == null || !form.hasMatch(text.trim())) continue;
      rest = text.trim();
      return c(this, w);
    }
    if (_otherFolder(cmd)) return;
    bad('$cmd: Unknown command. Type help to see all commands.');
  }

  /// A command of another folder: where it works, not what it would do.
  bool _otherFolder(String word) {
    final f = elsewhere?.call(word);
    if (f == null) return false;
    bad('$word works in the folder $f. Type cd /$f first.');
    return true;
  }

  /// The examples in a line of help: `like 13:23:59` in green and yellow.
  String _example(String command, String text) => !color
      ? text
      : rich(text).replaceAllMapped(
          RegExp('(^|[ ;,(])(/?${RegExp.escape(command)})(?=[ .,;:)\n]|\$)'),
          (m) => '${m[1]}${paint(green, m[2]!)}');

  void _help() {
    void part(String title, Map<String, String> of) {
      if (of.isEmpty) return;
      say('${paint(cyan, title)}\n');
      for (final e in of.entries) {
        final slash = talk != null &&
            !talk!.bare.containsKey(e.key) &&
            !TermTalk.shell.containsKey(e.key);
        say('  ${paint(green, '${slash ? '/' : ''}${e.key}'.padRight(11))}${_example(e.key, wrap(e.value, 13))}\n');
      }
    }

    part(asks == null ? 'Moving around. Every feature is a folder.' : 'Moving around', {
      'ls': 'shows what is here. ls *radio* shows only matching names.',
      'cd': '${asks == null ? 'cd chat opens a folder' : 'cd 2 opens number 2 of the list, a name does too'}. '
          'cd .. goes back. cd / goes to the top. cd - returns to the last folder.',
    });
    if (talk != null) {
      say('${paint(cyan, 'This is a room')}\n');
      for (final t in [
        'Write your message and press Enter to send it. New messages appear by themselves.',
        'ls shows the latest messages. ls -100 shows one hundred. ls *radio* shows those with that word. cd .. leaves the room.',
        'Other commands begin with a slash. Type /help to see them. These also work without the slash when a time follows: ${talk!.timed.join(' ')}',
      ]) {
        var l = wrap(t, 2);
        for (final c in ['ls', 'cd', '/help', ...talk!.bare.keys]) {
          l = _example(c, l);
        }
        say('  $l\n');
      }
    }
    part(talk == null ? 'Here' : 'Commands here', extraHelp);
    if (asks == null) {
      part('Settings', const {
        'cat': 'cat /settings/name shows the value.',
        'set': 'set /settings/name NewName changes the value.',
      });
    }
    part('Your account', ownHelp);
    part('Other commands', {
      'clear': 'clears the screen.',
      'history': 'shows what you typed before.',
      if (asks == null) 'whoami': 'shows your callsign.',
      'pwd': 'shows where you are.',
      'exit': asks == null
          ? 'closes the connection. Ctrl-D does the same.'
          : 'leaves. Ctrl-D does the same.',
    });
    say('${paint(yellow, 'Tab')} ${wrap('completes names and commands.', 4)}\n'
        '${paint(yellow, 'Up')} ${wrap('brings back what you typed.', 3)}\n');
  }

  Future<void> _cd(List<String> args) async {
    final target = args.isEmpty
        ? <String>[]
        : args.first == '-'
            ? List.of(_previous)
            : resolve(args.first);
    if (args.isNotEmpty && hasPattern(args.first)) {
      final m = await expand(args.first);
      if (m.length != 1) {
        return bad('cd: ${args.first}: ${m.isEmpty ? 'No such folder' : 'too many matches'}');
      }
      return _go(m.first, args.first);
    }
    return _go(target, args.isEmpty ? '/' : args.first);
  }

  /// Go to [path], as `cd` does: for a command that opens something.
  Future<void> go(List<String> path) => _go(path, '/${path.join('/')}');

  Future<void> _go(List<String> target, String asTyped) async {
    told = false;
    target = await _asNamed(target);
    if (await tree.list(target) == null) {
      if (told) return;
      return bad('cd: $asTyped: No such folder');
    }
    _previous = cwd;
    cwd = target;
    await entered?.call(this);
  }

  /// [path] with the names as the folders write them, in any case and as far
  /// as they are typed: `cd global` is `Global_chat` when no other folder
  /// begins like that.
  Future<List<String>> _asNamed(List<String> path) async {
    final out = <String>[];
    for (final n in path) {
      final names = [for (final e in await tree.list(out) ?? const <TermEntry>[]) e.name];
      if (byNumber && RegExp(r'^\d+$').hasMatch(n)) {
        out.add(n);
        continue;
      }
      final low = n.toLowerCase();
      final same = [for (final e in names) if (e.toLowerCase() == low) e];
      final begins = [for (final e in names) if (e.toLowerCase().startsWith(low)) e];
      out.add(names.contains(n)
          ? n
          : same.length == 1
              ? same.single
              : begins.length == 1 && low.length > 1
                  ? begins.single
                  : n);
    }
    return out;
  }

  Future<void> _cat(List<String> args) async {
    final t = tree;
    if (args.isEmpty) return bad('cat: Please name a file.');
    for (final a in args) {
      final v = t is TermFiles ? await (t as TermFiles).readFile(await _asNamed(resolve(a))) : null;
      v == null ? bad('cat: $a: No such file') : say('${v.isEmpty ? paint(dim, '(empty)') : v}\n');
    }
  }

  /// `set name Max Mustermann`; without a value it is asked for.
  Future<void> _set(List<String> args) async {
    final t = tree;
    if (args.isEmpty) return bad('set: Please name a setting. Example: set name NewName');
    final path = await _asNamed(resolve(args.first));
    final was = t is TermFiles ? await (t as TermFiles).readFile(path) : null;
    if (was == null) return bad('set: ${args.first}: No such file');
    var v = args.length > 1 ? args.sublist(1).join(' ') : null;
    if (v == null) {
      if (was.isNotEmpty) say('${paint(dim, 'Now:')} $was\n');
      v = await line.askLine(paint(yellow, '${path.last}: '));
      if (v == null) return tell('Not changed.');
    }
    final why = await (t as TermFiles).writeFile(path, v.trim());
    why == null ? good('Saved.') : bad('Not saved: $why');
  }

  Future<void> _ls(List<String> args) async {
    if (await (talk?.list ?? posts)?.call(args) ?? false) return;
    var long = false, all = false;
    final names = <String>[];
    for (final a in args) {
      if (a.startsWith('-') && a.length > 1) {
        for (final f in a.substring(1).split('')) {
          if (f == 'l') {
            long = true;
          } else if (f == 'a') {
            all = true;
          } else {
            return bad("ls: invalid option -- '$f'");
          }
        }
      } else {
        names.add(a);
      }
    }
    if (names.isEmpty) names.add('.');
    final files = <TermEntry>[];
    final dirs = <(String, List<TermEntry>)>[];
    for (final n in names) {
      final hits = await expand(n);
      if (hits.isEmpty) {
        bad("ls: cannot access '$n': No such file or folder");
        continue;
      }
      for (final p in hits) {
        final inside = await tree.list(p);
        // A pattern filters names: what it matched is listed, not the
        // inside of each match (the useful reading for rooms and posts).
        if (inside != null && !hasPattern(n)) {
          dirs.add((p.isEmpty ? '/' : p.last, inside));
          continue;
        }
        final e = await _entryAt(p);
        if (e == null) {
          bad("ls: cannot access '$n': No such file or folder");
        } else {
          files.add(e);
        }
      }
    }
    if (files.isNotEmpty) _show(files, long);
    for (final (name, inside) in dirs) {
      if (dirs.length + (files.isEmpty ? 0 : 1) > 1) say('\n${paint(blue, '$name:')}\n');
      _show([
        for (final e in inside)
          if (all || !e.name.startsWith('.')) e
      ], long);
    }
  }

  Future<TermEntry?> _entryAt(List<String> p) async {
    if (p.isEmpty) return const TermEntry('/', dir: true);
    final parent = await tree.list(p.sublist(0, p.length - 1));
    for (final e in parent ?? const <TermEntry>[]) {
      if (e.name == p.last) return e;
    }
    return null;
  }

  /// One thing a line, in the order of the folder: its name in the color of
  /// what it is, its type, and what it says. Cut to the width; `ls -l` shows
  /// it whole, and the dates.
  void show(List<TermEntry> entries) => _show(entries, false);

  void _show(List<TermEntry> entries, bool long) {
    if (entries.isEmpty) return say(paint(dim, 'Nothing here.\n'));
    String name(TermEntry e) => '${quote(e.name)}${e.dir ? '/' : ''}';
    int widest(Iterable<String> of) =>
        of.fold(0, (m, s) => s.runes.length > m ? s.runes.length : m);
    // One long name must not push the rest of every line off the screen: it
    // has a line of its own, and what it is stands under it.
    final cap = width * 2 ~/ 5 < 20 ? 20 : width * 2 ~/ 5;
    final w = widest(entries.map(name).where((n) => n.runes.length <= cap));
    final t = widest(entries.map((e) => e.type));
    final dated = long && entries.any((e) => e.time != null);
    for (final e in entries) {
      var n = name(e);
      if (n.runes.length > cap && (t > 0 || e.info.isNotEmpty)) {
        say('${paint(_style(e), n)}\n');
        n = '';
      }
      final lead = '${n.padRight(w)}${t == 0 ? '' : '  ${e.type.padRight(t)}'}'
          '${dated ? '  ${e.time == null ? ' ' * 16 : _when(e.time!)}' : ''}';
      final info = e.info.isEmpty && !e.dir && !e.runs && e.type.isNotEmpty ? '(empty)' : e.info;
      final room = width - lead.length - 2;
      // Beside a wide name on a narrow screen: under it.
      final under = e.whole && room < 24 && info.runes.length > room;
      final shown = under
          ? wrap(info, 2)
          : long || e.whole
          ? wrap(info, lead.length + 2)
          : info.runes.length <= room
              ? info
              : room < 4
                  ? ''
                  : '${String.fromCharCodes(info.runes.take(room - 1))}…';
      say('${paint(_style(e), n)}${paint('36', lead.substring(n.length))}'
          '${under ? '\n' : ''}${shown.isEmpty ? '' : '  ${info == '(empty)' ? paint(dim, shown) : info.startsWith('on  ') ? '${paint(green, 'on')}${shown.substring(2)}' : info.startsWith('off  ') ? '${paint(red, 'off')}${shown.substring(3)}' : rich(shown)}'}\n');
    }
    final files = entries.where((e) => e.editable);
    if (files.isNotEmpty) {
      final f = files.first;
      final value = switch (f.type) { 'on/off' => 'on', 'number' => '5', _ => '<${f.type}>' };
      say('${paint(dim, 'To change one:')} ${paint(green, 'set')} ${paint(bold, quote(f.name))} ${paint(yellow, value)}\n');
    }
  }

  /// Blue goes in, green does something, white can be changed, dim cannot;
  /// yellow has news.
  static String _style(TermEntry e) => e.news
      ? yellow
      : e.dir
          ? blue
          : e.runs
              ? green
              : e.editable || e.type.isEmpty
                  ? bold
                  : dim;

  static String _when(DateTime t) {
    String two(int v) => v.toString().padLeft(2, '0');
    final l = t.toLocal();
    return '${l.year}-${two(l.month)}-${two(l.day)} ${two(l.hour)}:${two(l.minute)}';
  }

  // ---- Tab ----

  Future<TermCompletion?> completeAt(String text, int cursor) async {
    final before = text.substring(0, cursor);
    // The word under the cursor starts after the last space that is neither
    // escaped nor in quotes.
    var start = 0;
    String? q;
    for (var i = 0; i < before.length; i++) {
      final c = before[i];
      if (c == '\\' && q != "'") {
        i++;
      } else if (q != null) {
        if (c == q) q = null;
      } else if (c == "'" || c == '"') {
        q = c;
      } else if (c == ' ') {
        start = i + 1;
      }
    }
    final typed = words(before.substring(start)).join();
    final first = words(before.substring(0, start)).isEmpty;
    final t = talk;
    if (t != null) {
      final word = before.trimLeft().split(RegExp(r'\s')).first;
      final slash = word.startsWith('/');
      if (first) {
        final of = slash
            ? [for (final c in {...builtins, ...extra.keys, ...own.keys}) '/$c']
            : [...t.bare.keys, ...TermTalk.shell.keys];
        if (typed.isEmpty) return null;
        final hits = [for (final c in of) if (c.startsWith(typed)) c]..sort();
        return hits.isEmpty ? t.complete?.call(before) : TermCompletion(start, hits);
      }
      if (!slash && !t.bare.containsKey(word) && word != 'cd' && word != 'ls') {
        return t.complete?.call(before);
      }
      if (slash) {
        final c = await completeCommand(before.replaceFirst('/', ''), start - 1);
        return c == null ? null : TermCompletion(c.start + 1, c.options, labels: c.labels);
      }
    }
    if (first) {
      final all = {...builtins, ...extra.keys, ...own.keys}.toList()..sort();
      return TermCompletion(
          start, [for (final c in all) if (c.startsWith(typed)) c]);
    }
    return completeCommand(before, start);
  }

  /// Tab after a command: [before] the line so far, whose last word begins at
  /// [start].
  Future<TermCompletion?> completeCommand(String before, int start) async {
    final typed = words(before.substring(start)).join();
    final had = words(before.substring(0, start));
    if (extra.containsKey(had.first)) {
      final at = before.indexOf(' ', before.indexOf(had.first));
      final from = at + (before.length - at - before.substring(at).trimLeft().length);
      final c = await options?.call(had.first, before.substring(from));
      return c == null ? null : TermCompletion(from, c.options, labels: c.labels);
    }
    final given = had.first == 'set' && had.length == 2 && tree is TermFiles
        ? await (tree as TermFiles).choices(await _asNamed(resolve(had[1])))
        : null;
    if (given != null) {
      final low = typed.toLowerCase();
      return TermCompletion(start, [
        for (final o in given)
          if (o.toLowerCase().startsWith(low)) quote(o)
      ]..sort());
    }
    final slash = typed.lastIndexOf('/');
    final folder = slash < 0 ? '' : typed.substring(0, slash + 1);
    final stem = slash < 0 ? typed : typed.substring(slash + 1);
    final entries =
        await tree.list(await _asNamed(resolve(folder.isEmpty ? '.' : folder)));
    if (entries == null) return null;
    final dirsOnly = words(before).firstOrNull == 'cd';
    // Names are matched in any case, as `cd` takes them.
    final low = stem.toLowerCase();
    final hits = [
      for (final e in entries)
        if (e.name.toLowerCase().startsWith(low) &&
            (!dirsOnly || e.dir) &&
            (stem.startsWith('.') || !e.name.startsWith('.')))
          e
    ];
    // The folders before it, each quoted for itself: 'Big room'/General/
    final lead = [
      for (final f in folder.split('/')) f.isEmpty ? '' : quote(f)
    ].join('/');
    // Names that share a beginning are quoted alike, so that what they share
    // can be filled in: 'Global
    final all = hits.any((e) => quote(e.name) != e.name) &&
        !hits.any((e) => e.name.contains("'"));
    final opts = [
      for (final e in hits)
        '$lead${all ? "'${e.name}'" : quote(e.name)}${e.dir ? '/' : ''}'
    ]..sort();
    return TermCompletion(start, opts);
  }
}
