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
  const TermEntry(this.name,
      {this.dir = false, this.info = '', this.time, this.news = false});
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
      this.complete});
  final String prompt;

  /// Commands that need no `/`, each with the form of what follows it.
  final Map<String, RegExp> bare;
  final Future<void> Function(String words) say;

  /// `ls` without a folder: what was said here. False: not this `ls`.
  final Future<bool> Function(List<String> args) list;

  /// Tab inside words.
  final Future<TermCompletion?> Function(String words)? complete;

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

  /// Told after `cd` into a folder: a chat room shows what was said in it.
  Future<void> Function(TermShell sh)? entered;

  /// The line being run without its first word, exactly as typed: what
  /// `say it is 5 o'clock` says.
  String rest = '';

  /// One line of help for each of [extra].
  Map<String, String> extraHelp;
  int width = 80;

  /// Colors, for a person at a terminal; a program reading the answer of one
  /// command gets plain text.
  bool color = false;

  /// What [args], typed after one of [extra], may become, for Tab: its options
  /// are whole arguments, not words.
  Future<TermCompletion?> Function(String command, String args)? options;

  static const blue = '1;34', bold = '1', dim = '2', yellow = '1;33';

  String paint(String style, String s) =>
      color && s.isNotEmpty ? '\x1b[${style}m$s\x1b[0m' : s;

  /// [text] after [used] columns, broken at spaces to fit the terminal, its
  /// next lines under its first.
  String wrap(String text, int used) {
    final room = width - used;
    if (room < 20) return text;
    final out = <String>[];
    for (final line in text.split('\n')) {
      var at = StringBuffer();
      var n = 0;
      for (final w in line.split(' ')) {
        final l = w.runes.length;
        if (n > 0 && n + 1 + l > room) {
          out.add('$at');
          at = StringBuffer();
          n = 0;
        }
        if (n > 0) {
          at.write(' ');
          n++;
        }
        at.write(w);
        n += l;
      }
      out.add('$at');
    }
    return out.join('\n${' ' * used}');
  }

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
    );
  }

  static const builtins = [
    'cat', 'cd', 'clear', 'exit', 'help', 'history', 'logout', 'ls', 'pwd', 'set', 'whoami'
  ];

  String get path => '/${cwd.join('/')}';

  String prompt() => talk != null ? '${talk!.prompt}> ' : '${user.toLowerCase()}@${host.toLowerCase()}:$path\$ ';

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
    if (p.isEmpty || !hasPattern(p.last)) return [p];
    final parent = p.sublist(0, p.length - 1);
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

  bool _isCommand(String word) => builtins.contains(word) || extra.containsKey(word);

  Future<void> run(String text) async {
    final t = talk;
    if (t != null && text.trim().isNotEmpty) {
      var l = text.trim();
      final word = l.split(RegExp(r'\s')).first;
      if (l.startsWith('/') && !l.startsWith('//')) {
        // Never said by mistake: a command nobody knows is told, not posted.
        if (!_isCommand(word.substring(1))) {
          return say('$word: no such command (/help lists them, // writes a line that begins with /)\n');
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
          say('${'${i + 1}'.padLeft(5)}  ${h[i]}\n');
        }
        return;
      case 'help':
        return _help();
      case 'exit':
      case 'logout':
        return exit();
    }
    final x = extra[cmd];
    if (x != null) return x(this, args);
    say('$cmd: command not found (try help)\n');
  }

  void _help() {
    void part(String title, Map<String, String> of) {
      if (of.isEmpty) return;
      say('${paint(bold, title)}\n');
      for (final e in of.entries) {
        final slash = talk != null &&
            !talk!.bare.containsKey(e.key) &&
            !TermTalk.shell.containsKey(e.key);
        say('  ${'${slash ? '/' : ''}${e.key}'.padRight(9)}${wrap(e.value, 11)}\n');
      }
    }

    part('Moving around: every feature is a folder', const {
      'ls': 'what is here; ls -l says more, ls *radio* only some',
      'cd': 'cd chat goes in, cd .. back, cd / to the top, cd - to the last one',
    });
    if (talk != null) {
      say('${paint(bold, 'This is a room')}\n'
          '  ${wrap('What you write is said here when you press Enter. New messages appear by themselves.', 2)}\n'
          '  ${wrap('ls shows the last ones, ls -100 a hundred, ls *radio* those with that word. cd .. leaves.', 2)}\n'
          '  ${wrap('Other commands begin with a slash: /help. ${talk!.bare.keys.join(', ')} work without it when a time follows.', 2)}\n');
    }
    part(talk == null ? 'Here' : 'Commands here', extraHelp);
    part('Settings', const {
      'cat': 'cat /settings/name: what it says',
      'set': 'set /settings/name Anna: change it',
    });
    part('And', const {
      'clear': 'an empty screen',
      'history': 'what you typed',
      'whoami': 'your callsign; pwd says where you are',
      'exit': 'leave (or Ctrl-D)',
    });
    say('Tab completes names, options and commands; the up key brings back what you typed.\n');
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
        return say('cd: ${args.first}: ${m.isEmpty ? 'No such folder' : 'too many matches'}\n');
      }
      return _go(m.first, args.first);
    }
    return _go(target, args.isEmpty ? '/' : args.first);
  }

  /// Go to [path], as `cd` does: for a command that opens something.
  Future<void> go(List<String> path) => _go(path, '/${path.join('/')}');

  Future<void> _go(List<String> target, String asTyped) async {
    target = await _asNamed(target);
    if (await tree.list(target) == null) {
      return say('cd: $asTyped: No such folder\n');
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
    if (args.isEmpty) return say('cat: which file?\n');
    for (final a in args) {
      final v = t is TermFiles ? await (t as TermFiles).readFile(await _asNamed(resolve(a))) : null;
      say(v == null ? 'cat: $a: No such file\n' : '$v\n');
    }
  }

  /// `set name Max Mustermann`; without a value it is asked for.
  Future<void> _set(List<String> args) async {
    final t = tree;
    if (args.isEmpty) return say('set: which file? For example: set name Max\n');
    final path = await _asNamed(resolve(args.first));
    final was = t is TermFiles ? await (t as TermFiles).readFile(path) : null;
    if (was == null) return say('set: ${args.first}: No such file\n');
    var v = args.length > 1 ? args.sublist(1).join(' ') : null;
    if (v == null) {
      if (was.isNotEmpty) say('Now: $was\n');
      v = await line.askLine('${path.last}: ');
      if (v == null) return say('Not changed.\n');
    }
    final why = await (t as TermFiles).writeFile(path, v.trim());
    say(why == null ? 'Saved.\n' : 'Not saved: $why\n');
  }

  Future<void> _ls(List<String> args) async {
    if (await talk?.list(args) ?? false) return;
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
            return say("ls: invalid option -- '$f'\n");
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
        say("ls: cannot access '$n': No such file or folder\n");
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
          say("ls: cannot access '$n': No such file or folder\n");
        } else {
          files.add(e);
        }
      }
    }
    if (files.isNotEmpty) _show(files, long);
    for (final (name, inside) in dirs) {
      if (dirs.length + (files.isEmpty ? 0 : 1) > 1) say('\n$name:\n');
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

  void _show(List<TermEntry> entries, bool long) {
    final sorted = List.of(entries)
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    if (long) {
      // Columns that line up, and no date column where nothing has a date.
      final dated = sorted.any((e) => e.time != null);
      String name(TermEntry e) => '${quote(e.name)}${e.dir ? '/' : ''}';
      final w = sorted.fold(0, (m, e) {
        final n = name(e).runes.length;
        return n > m ? n : m;
      });
      for (final e in sorted) {
        final t = !dated
            ? ''
            : '${e.time == null ? ''.padRight(16) : _when(e.time!)}  ';
        final pad = e.info.isEmpty
            ? ''
            : '${' ' * (w - name(e).runes.length)}  ${e.info}';
        say('${e.dir ? 'd' : '-'} $t${_painted(e, name(e))}$pad\n');
      }
      return;
    }
    final by = {
      for (final e in sorted) '${quote(e.name)}${e.dir ? '/' : ''}': e
    };
    out(TermLine.columns(by.keys.toList(), width,
        paint: (n) => _painted(by[n]!, n)));
  }

  String _painted(TermEntry e, String name) =>
      paint(e.news ? yellow : e.dir ? blue : '0', name);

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
            ? [for (final c in {...builtins, ...extra.keys}) '/$c']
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
      final all = [...builtins, ...extra.keys]..sort();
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
