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
import 'term_shell.dart';

class XprsHome implements TermTree, TermFiles {
  XprsHome(this.me, List<TextWappOffer> Function(XprsPerson who) wapps)
      : _offers = {for (final o in wapps(me)) o.name: o} {
    me.onNotice = (why) => sh.line.interject('* ${TermShell.safe(why)}\n');
  }

  /// They are in: [sh] is set, what is said to them reaches them from now on.
  void start() {
    XprsPersons.instance.enter(me);
    unawaited(me.announce());
  }

  final XprsPerson me;
  final Map<String, TextWappOffer> _offers;
  final Map<String, Future<WappText>> _open = {};
  final Map<String, WappText> _ready = {};
  late final TermShell sh;
  bool _closed = false;

  String get welcome => _offers.isEmpty
      ? 'Type help for the commands, Tab to complete.\n'
      : 'ls shows what is here, cd ${_offers.keys.first} goes in, cd settings sets your name.\n'
          'help lists the commands, Tab completes names.\n';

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
        return _ready[name] = t;
      }());
    } catch (_) {
      _open.remove(name);
      rethrow;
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

  static const _settings = {
    'name': 'how others see you',
    'about': 'a line about you',
    'callsign': 'yours, it does not change',
    'key': 'your public key, for anybody',
  };

  @override
  Future<List<TermEntry>?> list(List<String> path) async {
    if (path.isEmpty) {
      return [
        for (final o in _offers.values) TermEntry(o.name, dir: true, info: o.info),
        const TermEntry('settings', dir: true, info: 'your name and account'),
      ];
    }
    if (path.first == 'settings') {
      return path.length > 1
          ? null
          : [for (final e in _settings.entries) TermEntry(e.key, info: '${_value(e.key)}  (${e.value})')];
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
      if (n.isEmpty) return 'letters and numbers, please';
      return await me.setProfile(nick: n) ? null : 'try again in a moment';
    }
    if (path[1] == 'about') {
      if (value.runes.length > 160) return 'up to 160 characters';
      return await me.setProfile(about: value) ? null : 'try again in a moment';
    }
    return 'it cannot be changed';
  }

  @override
  Future<List<String>> choices(List<String> path) async =>
      path.length < 2 || path.first == 'settings'
          ? const []
          : (await _wapp(path.first))?.choices(path.sublist(1)) ?? const [];

  Future<void> entered(TermShell sh) async {
    final at = sh.cwd.firstOrNull;
    for (final e in _ready.entries.toList()) {
      if (e.key != at) await e.value.entered(null);
    }
    final w = _ready[at];
    // What can be done here is the wapp's to say.
    sh
      ..extra = w?.commands ?? const {}
      ..extraHelp = w?.help ?? const {}
      ..options = w?.options;
    sh.talk = null;
    await w?.entered(sh.cwd.sublist(1));
    sh.talk = w?.talk;
  }
}
