/*
 * XprsHome -- what somebody finds in the XPRS terminal (app/docs/plan-ssh.md,
 * D4): one folder for each wapp this station runs as text (WappText), and
 * their settings.
 *
 *   /<wapp>            its rooms, lists and options, as WappText shows them
 *   /settings/name     how others see them (XPRS.md 6.3.2)
 *   /settings/about    a line about them
 *
 * Nothing here knows what a chat is: every folder but the settings is a wapp,
 * the one the app runs on its screen, and a host without an engine for wapps
 * shows only the settings.
 */
import 'dart:async';

import '../wapps/text/text_wapp.dart';
import '../wapps/text/wapp_text.dart';
import '../people/xprs_persons.dart';
import '../xprs/xprs_profiles.dart';
import '../xprs/xprs_vocab.dart' show xprsNickValue;
import 'term_line.dart';
import 'term_shell.dart';

class XprsHome implements TermTree, TermFiles {
  XprsHome(this.me, List<TextWappOffer> Function(XprsPerson who) wapps)
      : _offers = {for (final o in wapps(me)) o.name: o} {
    me.onNotice = (why) => sh.line.interject('${sh.paint(TermShell.red, '* ${sh.wrap(TermShell.safe(why), 2)}')}\n');
  }

  /// They are in: [sh] is set, what is said to them reaches them from now on.
  void start() {
    XprsPersons.instance.enter(me);
    // In no wapp yet, so no wapp tells them.
    me.onMail = (from) {
      final n = XprsProfiles.instance.nickFor(from) ?? '';
      sh.line.interject('${sh.paint(TermShell.magenta, '*')} '
          '${sh.rich(sh.wrap(TermShell.safe('${n.isEmpty ? from : '$n ($from)'} wrote to you. Type message $from to read it.'), 2))}\n');
    };
    sh
      ..extra = _anywhere()
      ..extraHelp = {for (final o in _offers.values.toList().reversed) ...o.commands}
      ..options = _completeAnywhere;
    unawaited(me.announce());
  }

  final XprsPerson me;
  final Map<String, TextWappOffer> _offers;
  final Map<String, Future<WappText>> _open = {};
  final Map<String, WappText> _ready = {};
  late final TermShell sh;
  bool _closed = false;

  /// What somebody new can type: into each wapp, and what it does from here.
  Map<String, String> get firstSteps => {
        for (final o in _offers.values) 'cd ${o.name}': o.enter,
        for (final o in _offers.values) ...o.start,
      };

  /// The wapp [name], started the first time somebody goes in.
  Future<WappText?> _wapp(String name) async {
    final o = _offers[name];
    if (o == null || _closed) return null;
    try {
      return await (_open[name] ??= () async {
        final w = await o.open();
        final t = WappText(w, sh,
            nameOf: (c) => XprsProfiles.instance.nickFor(c) ?? '',
            pace: () => me.wait,
            compose: me.compose);
        if (_closed) t.close();
        w.onEnd = (why) => unawaited(_lost(name));
        return _ready[name] = t;
      }());
    } catch (_) {
      _open.remove(name);
      rethrow;
    }
  }

  final Map<String, DateTime> _lostAt = {};

  /// The wapp [name] is gone under them: opened again, where they were. Twice
  /// within a minute it is left closed; `cd` opens it.
  Future<void> _lost(String name) async {
    _open.remove(name);
    final was = _ready.remove(name)?.openId ?? '';
    if (_closed) return;
    final before = _lostAt[name], now = DateTime.now();
    _lostAt[name] = now;
    void tell(String s) =>
        sh.line.interject('${sh.paint(TermShell.yellow, '* ${sh.wrap(s, 2)}')}\n');
    final here = sh.cwd.firstOrNull == name;
    if (!here) return;
    if (before != null && now.difference(before) < const Duration(minutes: 1)) {
      tell('$name had a problem again and was closed. Type cd /$name to open it.');
      return sh.go(const []);
    }
    tell('$name had a problem and is starting again.');
    try {
      final w = await _wapp(name);
      if (_closed || w == null) return;
      await w.again(was);
      // The room they were in, where it is still known.
      final at = List.of(sh.cwd);
      await sh.go(await list(at) == null ? [name] : at);
      tell('$name works again. Please check that your last message is there.');
    } catch (_) {
      tell('$name does not start. Please try again later.');
      await sh.go(const []);
    }
  }

  void close() {
    _closed = true;
    XprsPersons.instance.leave(me);
    for (final w in _ready.values) {
      w.close();
    }
  }

  // ---- folders ----

  static const _settings = {'name': true, 'about': true, 'callsign': false, 'key': false};

  @override
  Future<List<TermEntry>?> list(List<String> path) async {
    if (path.isEmpty) {
      return [
        for (final o in _offers.values)
          TermEntry(o.name, dir: true, type: 'app', info: o.info),
        const TermEntry('settings',
            dir: true, type: 'folder', info: 'your name and account'),
      ];
    }
    if (path.first == 'settings') {
      return path.length > 1
          ? null
          : [
              for (final e in _settings.entries)
                TermEntry(e.key,
                    type: e.value ? 'text' : 'fixed',
                    editable: e.value,
                    info: _value(e.key))
            ];
    }
    return (await _wapp(path.first))?.list(path.sublist(1));
  }

  String _value(String name) => TermShell.safe(switch (name) {
        'name' => me.nick,
        'about' => me.about,
        'callsign' => me.call,
        _ => me.npub,
      });

  @override
  Future<String?> readFile(List<String> path) async => path.length < 2
      ? null
      : path.first == 'settings'
          ? (path.length == 2 && _settings.containsKey(path[1]) ? _value(path[1]) : null)
          : (await _wapp(path.first))?.read(path.sublist(1));

  @override
  Future<String?> writeFile(List<String> path, String value) async {
    if (path.first != 'settings') {
      final w = await _wapp(path.first);
      return w == null ? 'No such file' : w.write(path.sublist(1), value);
    }
    if (path[1] == 'name') {
      final n = xprsNickValue(value);
      if (n.isEmpty) return 'please use only letters and numbers';
      return await me.setProfile(nick: n) ? null : 'please try again in a moment';
    }
    if (path[1] == 'about') {
      if (value.runes.length > 160) return 'up to 160 characters';
      return await me.setProfile(about: value) ? null : 'please try again in a moment';
    }
    return 'this cannot be changed';
  }

  @override
  Future<List<String>> choices(List<String> path) async =>
      path.length < 2 || path.first == 'settings'
          ? const []
          : (await _wapp(path.first))?.choices(path.sublist(1)) ?? const [];

  /// The wapps' commands in a folder that is no wapp's, `groups` or `message
  /// CALLSIGN hello` as the first thing typed: the wapp is started for it when need be.
  Map<String, TermCommand> _anywhere() => {
        // Two may have the same word (`find`): the first keeps it here.
        for (final o in _offers.values.toList().reversed)
          for (final c in [...o.commands.keys, ...o.short.keys])
            c: (sh, args) async => (await _wapp(o.name))?.commands[c]?.call(sh, args)
      };

  Future<TermCompletion?> _completeAnywhere(String command, String args) async {
    for (final o in _offers.values) {
      if (o.commands.containsKey(command) || o.short.containsKey(command)) {
        return (await _wapp(o.name))?.options(command, args);
      }
    }
    return null;
  }

  Future<void> entered(TermShell sh) async {
    final at = sh.cwd.firstOrNull;
    for (final e in _ready.entries.toList()) {
      if (e.key != at) await e.value.entered(null);
    }
    final w = _ready[at];
    // What can be done here is the wapp's to say.
    sh
      ..extra = {..._anywhere(), ...?w?.commands}
      ..extraHelp = w?.help ?? {for (final o in _offers.values.toList().reversed) ...o.commands}
      ..everywhereHelp = {
        if (w != null)
          for (final o in _offers.values)
            for (final c in o.global)
              if (!w.help.containsKey(c)) c: o.commands[c] ?? ''
      }
      ..options = w == null
          ? _completeAnywhere
          : (c, a) => w.commands.containsKey(c) ? w.options(c, a) : _completeAnywhere(c, a);
    sh
      ..talk = null
      ..posts = null
      ..bare = w?.bare ?? const [];
    await w?.entered(sh.cwd.sublist(1));
    sh.posts = w?.posts;
    sh.talk = w?.talk?.also({for (final o in _offers.values) ...o.forms});
  }
}
