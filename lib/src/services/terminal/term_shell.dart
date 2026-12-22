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
  const TermEntry(this.name, {this.dir = false, this.info = '', this.time});
}

/// What the folders hold. A path is its names from the root; the root is
/// the empty list.
abstract class TermTree {
  /// The entries of the folder at [path]; null when it is not a folder.
  Future<List<TermEntry>?> list(List<String> path);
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
  final Map<String, TermCommand> extra;

  /// One line of help for each of [extra].
  final Map<String, String> extraHelp;
  int width = 80;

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
    'cd', 'clear', 'exit', 'help', 'history', 'logout', 'ls', 'pwd', 'whoami'
  ];

  String get path => '/${cwd.join('/')}';

  String prompt() => '${user.toLowerCase()}@${host.toLowerCase()}:$path\$ ';

  void say(String s) => out(s.replaceAll('\n', '\r\n'));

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

  /// [name] written so that [words] gives it back (spaces escaped).
  static String escape(String name) =>
      name.replaceAllMapped(RegExp(r'''([ \\'"*?\[\]])'''), (m) => '\\${m[1]}');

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

  Future<void> run(String text) async {
    final w = words(text.trim());
    if (w.isEmpty) return;
    final cmd = w.first;
    final args = w.sublist(1);
    switch (cmd) {
      case 'cd':
        return _cd(args);
      case 'ls':
        return _ls(args);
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
    say('Every feature is a folder. Commands:\n'
        '  ls [-l] [-a] [pattern...]   list (patterns: * ? [abc])\n'
        '  cd <folder>                 go in; cd .. back; cd / to the top; cd - before\n'
        '  pwd, whoami, history, clear, exit\n');
    for (final k in extra.keys.toList()..sort()) {
      say('  ${k.padRight(28)}${extraHelp[k] ?? ''}\n');
    }
    say('Tab completes; up and down walk the history.\n');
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

  Future<void> _go(List<String> target, String asTyped) async {
    if (await tree.list(target) == null) {
      return say('cd: $asTyped: No such folder\n');
    }
    _previous = cwd;
    cwd = target;
  }

  Future<void> _ls(List<String> args) async {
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
      String name(TermEntry e) => e.dir ? '${e.name}/' : e.name;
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
        say('${e.dir ? 'd' : '-'} $t${name(e)}$pad\n');
      }
      return;
    }
    out(TermLine.columns(
        [for (final e in sorted) e.dir ? '${e.name}/' : e.name], width));
  }

  static String _when(DateTime t) {
    String two(int v) => v.toString().padLeft(2, '0');
    final l = t.toLocal();
    return '${l.year}-${two(l.month)}-${two(l.day)} ${two(l.hour)}:${two(l.minute)}';
  }

  // ---- Tab ----

  Future<TermCompletion?> completeAt(String text, int cursor) async {
    final before = text.substring(0, cursor);
    // The word under the cursor starts after the last unescaped space.
    var start = 0;
    for (var i = 0; i < before.length; i++) {
      if (before[i] == '\\') {
        i++;
      } else if (before[i] == ' ') {
        start = i + 1;
      }
    }
    final typed = words(before.substring(start)).join();
    final first = words(before.substring(0, start)).isEmpty;
    if (first) {
      final all = [...builtins, ...extra.keys]..sort();
      return TermCompletion(
          start, [for (final c in all) if (c.startsWith(typed)) c]);
    }
    final slash = typed.lastIndexOf('/');
    final folder = slash < 0 ? '' : typed.substring(0, slash + 1);
    final stem = slash < 0 ? typed : typed.substring(slash + 1);
    final entries = await tree.list(resolve(folder.isEmpty ? '.' : folder));
    if (entries == null) return null;
    final dirsOnly = words(before).firstOrNull == 'cd';
    final opts = [
      for (final e in entries)
        if (e.name.startsWith(stem) &&
            (!dirsOnly || e.dir) &&
            (stem.startsWith('.') || !e.name.startsWith('.')))
          '${escape(folder)}${escape(e.name)}${e.dir ? '/' : ''}'
    ]..sort();
    return TermCompletion(start, opts);
  }
}
