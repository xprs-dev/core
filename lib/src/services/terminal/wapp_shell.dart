/*
 * WappShell -- the terminal of one wapp alone, for a person at their own
 * computer (`xprs torrents`): no station, no login, no other folder. The same
 * shell and the same wapp as on a station (TermShell, WappText); XprsHome is the
 * one with everything in it and somebody logged in.
 */
import 'dart:async';
import 'dart:typed_data';

import '../wapps/text/text_wapp.dart';
import '../wapps/text/wapp_text.dart';
import 'term_shell.dart';

class WappShell implements TermTree, TermFiles {
  WappShell(this._open,
      {required this.name,
      required void Function(String text) out,
      required void Function() exit,
      int cols = 80,
      int rows = 24,
      bool color = false,
      this.leave}) {
    sh = TermShell(user: '', host: '', tree: this, out: out, exit: exit, entered: _entered)
      ..width = cols
      ..height = rows
      ..color = color
      ..byNumber = true
      ..asks = (() => sh.placeName.isEmpty ? name : sh.placeName);
  }

  /// The folder the wapp is in; [cwd] of the shell begins with it.
  final String name;
  final Future<TextWapp> Function() _open;

  /// `cd ..` out of the wapp: back to where this was opened from (a session on a
  /// station). Null: there is nothing outside it.
  final void Function()? leave;

  late final TermShell sh;
  WappText? _text;
  Future<WappText>? _opening;
  bool _closed = false;
  DateTime _lostAt = DateTime(2000);

  Future<WappText> _wapp() => _opening ??= () async {
        final w = await _open();
        final t = _text = WappText(w, sh);
        w.onEnd = (why) => unawaited(_lost());
        if (_closed) t.close();
        return t;
      }();

  /// Its process is gone: opened again, where they were; twice in a minute is
  /// no accident.
  Future<void> _lost() async {
    _text = null;
    _opening = null;
    if (_closed) return;
    final again = DateTime.now().difference(_lostAt) > const Duration(minutes: 1);
    _lostAt = DateTime.now();
    sh.line.interject('${sh.paint(TermShell.yellow, '* $name had a problem${again ? ' and is starting again' : ' again. Type exit and start it anew'}.')}\n');
    if (!again) return;
    try {
      await (await _wapp()).again('');
      await sh.go([name]);
    } catch (e) {
      sh.bad('$name does not start: $e');
    }
  }

  void feed(Uint8List keys) => sh.line.feed(keys);
  void resize(int cols, int rows) => sh
    ..width = cols
    ..height = rows;

  /// A person is there: the first page, then the prompt.
  Future<void> start() async {
    await sh.go([name]);
    if (!_closed) sh.line.start();
  }

  /// One line, as a program is started with it.
  Future<void> once(String line) async {
    await _wapp();
    _text!.meet();
    _quiet = true; // its first page is not what was asked for
    await sh.go([name]);
    _quiet = false;
    sh.wrong = false;
    await sh.line.once(() => sh.run(line));
  }

  bool _quiet = false;

  /// What was asked for did not work: the wapp said so (`cli.bad`), or there is
  /// no such command.
  bool get failed => sh.wrong || (_text?.failed ?? true);

  void close() {
    if (_closed) return;
    _closed = true;
    _text?.close();
  }

  // ---- its folder ----

  Future<List<TermEntry>?> _in(List<String> path) async => (await _wapp()).list(path);

  @override
  Future<List<TermEntry>?> list(List<String> path) async {
    if (path.isEmpty) return [TermEntry(name, dir: true)];
    return path.first == name ? _in(path.sublist(1)) : null;
  }

  @override
  Future<String?> readFile(List<String> path) async =>
      path.length < 2 ? null : (await _wapp()).read(path.sublist(1));

  @override
  Future<String?> writeFile(List<String> path, String value) async =>
      path.length < 2 ? 'No such file' : (await _wapp()).write(path.sublist(1), value);

  @override
  Future<List<String>> choices(List<String> path) async =>
      path.length < 2 ? const [] : (await _wapp()).choices(path.sublist(1));

  /// They were in the first folder of the wapp a moment ago.
  bool _atTop = false;

  Future<void> _entered(TermShell sh) async {
    if (sh.cwd.isEmpty) {
      sh.cwd = [name];
      if (_atTop) {
        // Up from there is out of the wapp.
        final out = leave;
        if (out != null) return out();
        return sh.tell('This is the first folder. Type exit to leave.');
      }
    }
    _atTop = sh.cwd.length == 1;
    final w = await _wapp();
    sh
      ..extra = w.commands
      ..extraHelp = w.help
      ..options = w.options
      ..bare = w.bare
      ..talk = null
      ..posts = null
      ..placeName = '';
    if (!_quiet) await w.entered(sh.cwd.sublist(1));
    sh
      ..placeName = w.placeName
      ..posts = w.posts
      ..talk = w.talk;
  }
}
