/*
 * XprsHome -- what somebody finds in the XPRS terminal (app/docs/plan-ssh.md,
 * D4): one folder for each wapp this station runs as text (WappText), and
 * their settings.
 *
 *   /<wapp>            its rooms, lists and options, as WappText shows them
 *   /settings/name     how others see them (XPRS.md 6.3.2)
 *   /settings/about    a line about them
 *   /settings/nsec     their private key, to save it
 *   /settings/listed   whether they are named in the statistics
 *   /users             the people of the network, each a folder (xprs_users.dart)
 *   /stats             who comes here and who wins (terminal_stats.dart)
 *   /settings/wapps    which wapps run here, for an owner of the station
 *
 * A wapp's commands work in its own folder and nowhere else (the owner,
 * 2026-12-26): no wapp adds a word to the whole terminal.
 *
 * Nothing here knows what a chat is: every folder but the settings is a wapp,
 * the one the app runs on its screen, and a host without an engine for wapps
 * shows only the settings.
 */
import 'dart:async';

import 'package:reticulum/reticulum.dart' show NostrCrypto;

import '../wapps/text/text_wapp.dart';
import '../wapps/text/wapp_text.dart';
import '../people/xprs_persons.dart';
import '../xprs/xprs_profiles.dart';
import '../xprs/xprs_vocab.dart' show xprsNickValue;
import 'term_shell.dart';
import 'terminal_notices.dart';
import 'terminal_stats.dart';
import 'xprs_users.dart';

class XprsHome implements TermTree, TermFiles {
  XprsHome(this.me, this._wapps,
      {this.shelf, int sinceMs = 0, this.hasPassword, this.only, Map<String, Future<bool> Function()> theirs = const {}})
      : notices = TerminalNotices(me, sinceMs: sinceMs),
        _theirs = {...theirs} {
    _look();
    me.onNotice = (why) => sh.line.interject('${sh.paint(TermShell.red, '* ${sh.wrap(TermShell.safe(why), 2)}')}\n');
  }

  /// They are in: [sh] is set, what is said to them reaches them from now on.
  void start() {
    XprsPersons.instance.enter(me);
    // In no wapp yet, so no wapp tells them.
    me.onMail = (from) {
      if (from.contains('@')) {
        final at = _letters;
        sh.line.interject('${sh.paint(TermShell.magenta, '*')} '
            '${sh.rich(sh.wrap(TermShell.safe('New e-mail from $from.${at == null ? '' : ' Type cd /$at to read it.'}'), 2))}\n');
        return;
      }
      final n = XprsProfiles.instance.nickFor(from) ?? '';
      sh.line.interject('${sh.paint(TermShell.magenta, '*')} '
          '${sh.rich(sh.wrap(TermShell.safe('${n.isEmpty ? from : '$n ($from)'} wrote to you.${_mail == null ? '' : ' Type cd /$_mail to read it.'}'), 2))}\n');
    };
    sh.elsewhere = _elsewhere;
    me.onArchive = (archive, n) => sh.line.interject('${sh.paint(TermShell.cyan, '*')} '
        '${sh.wrap('$n ${n == 1 ? 'message' : 'messages'} of yours came from the archive $archive.', 2)}\n');
    unawaited(me.begin().then((_) async {
      await notices.ready();
      if (_closed) return;
      if (notices.late() case final n when n > 0) {
        sh.line.interject('${sh.paint(TermShell.magenta, '*')} '
            '${sh.wrap('$n more ${n == 1 ? 'notification' : 'notifications'} from your archives. Type cd /${TerminalNotices.folder} to see ${n == 1 ? 'it' : 'them'}.', 2)}\n');
      }
      if (me.archives.declared) return;
      sh.line.interject('${sh.paint(TermShell.yellow, '*')} '
          '${sh.wrap('No archive was found for your account. What you write here is kept on this station.', 2)}\n');
    }));
  }

  final XprsPerson me;

  /// Wapps that the program at the other end shows itself, on their own
  /// computer, each with what asks it to: true when they are back from there.
  /// Their folder here is only the way to it.
  final Map<String, Future<bool> Function()> _theirs;

  /// Whether they log in with a password too; null where there are none.
  final bool Function()? hasPassword;

  /// They looked at their private key, to keep it.
  bool keySeen = false;

  /// What happened to them. Not read for somebody who came for one wapp
  /// alone ([only]): what was seen is locked with their key.
  final TerminalNotices notices;
  final List<TextWappOffer> Function(XprsPerson who) _wapps;

  /// The one wapp this home holds, for somebody who came for it alone (a
  /// visitor playing from their own device, station_text.dart): no other
  /// folder, no settings, and [start] is not called. Null: everything.
  final String? only;

  /// Loads and unloads the wapps of this station; null for somebody who does
  /// not own it.
  final TextWappShelf? shelf;

  Map<String, TextWappOffer> _offers = const {};

  /// The wapps as they are now: one may have been loaded or unloaded since the
  /// login. One that is gone is closed, and its folder with it.
  void _look() {
    _offers = {
      for (final o in _wapps(me))
        if (only == null || o.name == only) o.name: o,
      if (only == null)
        XprsUsers.folder:
            TextWappOffer(XprsUsers.folder, XprsUsers.info, () async => XprsUsers(me), enter: 'read what people write'),
    };
    for (final n in _theirs.keys) {
      final o = _offers[n];
      _offers[n] = TextWappOffer(n, 'opens on your own computer', () => throw StateError(n),
          enter: 'open it on your own computer', commands: o?.commands ?? const {}, short: o?.short ?? const {});
    }
    for (final n in _open.keys.toList()) {
      if (_offers.containsKey(n)) continue;
      _open.remove(n);
      _ready.remove(n)?.close();
      if (sh.cwd.firstOrNull != n) continue;
      sh.talk = null; // nothing is said into a wapp that is closed
      sh.line.interject('${sh.paint(TermShell.yellow, '* $n was unloaded from this station.')}\n');
      unawaited(Future(() => sh.go(const [])));
    }
  }

  /// The wapp letters are read in: the one that writes to a callsign.
  String? get _mail => _offers.values
      .where((o) => o.commands.containsKey('message'))
      .firstOrNull
      ?.name;

  /// The wapp e-mail is read in: the one that asked for it in its permissions.
  String? get _letters => _offers.values.where((o) => o.email).firstOrNull?.name;

  /// The wapp short public posts are read in: the one that publishes them.
  String? get _posts => _offers.values.where((o) => o.commands.containsKey('post')).firstOrNull?.name;

  /// Where the command [word] works, when it is a wapp's: said to somebody who
  /// types it in another folder.
  String? _elsewhere(String word) => _offers.values
      .where((o) => o.commands.containsKey(word) || o.short.containsKey(word))
      .firstOrNull
      ?.name;
  final Map<String, Future<WappText>> _open = {};
  final Map<String, WappText> _ready = {};
  late final TermShell sh;
  bool _closed = false;

  /// What somebody new can type: into each wapp.
  Map<String, String> get firstSteps =>
      {for (final o in _offers.values) 'cd ${o.name}': o.enter};

  /// The wapp [name], started the first time somebody goes in.
  Future<WappText?> _wapp(String name) async {
    final o = _offers[name];
    if (o == null || _closed || _theirs.containsKey(name)) return null;
    try {
      return await (_open[name] ??= () async {
        final w = await o.open();
        final t = WappText(w, sh,
            nameOf: (c) => XprsProfiles.instance.nickFor(c) ?? '',
            pace: () => me.wait,
            compose: me.compose,
            newIn: only == null ? notices.newFrom : null,
            onRoom: only != null
                ? null
                : (room, {required inside}) async {
                    if (inside) await me.readWith(room);
                    notices.opened(room);
                  });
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

  static const _settings = {
    'name': true, 'about': true, 'callsign': false, 'key': false, 'nsec': false, 'listed': true, //
  };

  /// [path] where it really is: a wapp may show a folder of the terminal in its own.
  List<String> _real(List<String> path) {
    final to = path.length < 2 ? null : _ready[path[0]]?.links[path[1]];
    return to == null ? path : [...to, ...path.sublist(2)];
  }

  @override
  Future<List<TermEntry>?> list(List<String> path) async {
    _look();
    path = _real(path);
    if (path.isEmpty) {
      return [
        for (final o in _offers.values)
          TermEntry(o.name,
              dir: true, type: o.name == XprsUsers.folder ? 'folder' : 'app', info: o.info),
        if (only == null) ...[
        TermEntry(TerminalNotices.folder,
            dir: true,
            type: 'folder',
            news: notices.fresh > 0,
            info: notices.fresh > 0 ? '${notices.fresh} new' : 'what happened to you'),
        const TermEntry('stats',
            dir: true, type: 'folder', info: 'who was here, who plays best'),
        const TermEntry('settings',
            dir: true, type: 'folder', info: 'your name and account'),
        ],
      ];
    }
    if (only != null && path.first != only) return null;
    if (_theirs.containsKey(path.first)) return path.length > 1 ? null : const [];
    if (path.first == TerminalNotices.folder) {
      if (path.length > 1) return null;
      await notices.ready();
      return notices.entries();
    }
    if (path.first == 'stats') {
      return path.length > 1
          ? null
          : [
              for (final e in TerminalStats.files.entries)
                TermEntry(e.key, type: 'list', info: '${e.value}. Type cat ${e.key}')
            ];
    }
    if (path.first == 'settings') {
      if (path.length == 2 && path[1] == 'wapps' && shelf != null) {
        return [
          for (final w in shelf!.all)
            TermEntry(w.name,
                type: 'on/off', editable: true, info: '${w.on ? 'on' : 'off'}  ${w.info}')
        ];
      }
      return path.length > 1
          ? null
          : [
              for (final e in _settings.entries)
                TermEntry(e.key,
                    type: e.key == 'listed' ? 'on/off' : e.value ? 'text' : 'fixed',
                    editable: e.value,
                    whole: e.key == 'nsec',
                    // Not shown by a look at the folder: somebody may see the screen.
                    info: e.key == 'nsec'
                        ? 'your private key. Type cat nsec to see it and save it'
                        : e.key == 'listed'
                            ? '${_value('listed')}  show my name in the statistics'
                            : _value(e.key)),
              if (hasPassword != null)
                TermEntry('password', type: 'fixed', info: _password, whole: true),
              if (shelf != null)
                const TermEntry('wapps',
                    dir: true, type: 'folder', info: 'load and unload the wapps of this station'),
            ];
    }
    return (await _wapp(path.first))?.list(path.sublist(1));
  }

  String get _password => hasPassword!()
      ? 'set. Type password set to change it'
      : 'not set. Type password set to log in with one';

  String _value(String name) => TermShell.safe(switch (name) {
        'name' => me.nick,
        'about' => me.about,
        'listed' => TerminalStats.instance.listed(me.call) ? 'on' : 'off',
        'callsign' => me.call,
        'nsec' => NostrCrypto.encodeNsec(me.key.toRadixString(16).padLeft(64, '0')),
        _ => me.npub,
      });

  ({String name, bool on, String info})? _shelved(List<String> path) =>
      path.length == 3 && path[0] == 'settings' && path[1] == 'wapps'
          ? shelf?.all.where((w) => w.name == path[2]).firstOrNull
          : null;

  @override
  Future<String?> readFile(List<String> path) => _readFile(_real(path));

  Future<String?> _readFile(List<String> path) async {
    if (path.length == 2 && path[0] == 'settings' && path[1] == 'nsec') keySeen = true;
    return _fileAt(path);
  }

  Future<String?> _fileAt(List<String> path) async => path.length < 2 ||
          (only != null && path.first != only)
      ? null
      : path.first == TerminalNotices.folder
          ? (path.length == 2 ? notices.read(path[1], sh, chat: _mail, mail: _letters, posts: _posts) : null)
      : path.first == 'stats'
          ? (path.length == 2 ? TerminalStats.instance.read(path[1], sh, me.call)?.trimRight() : null)
      : path.first == 'settings'
          ? _shelved(path) != null
              ? (_shelved(path)!.on ? 'on' : 'off')
              : path.length != 2
                  ? null
                  : path[1] == 'password' && hasPassword != null
                      ? _password
                      : _settings.containsKey(path[1])
                          ? _value(path[1])
                          : null
          : (await _wapp(path.first))?.read(path.sublist(1));

  @override
  Future<String?> writeFile(List<String> path, String value) async {
    if (only != null && path.first != only) return 'No such file';
    if (path.first == 'stats' || path.first == TerminalNotices.folder) return 'this is only for reading';
    if (path.first != 'settings') {
      final w = await _wapp(path.first);
      return w == null ? 'No such file' : w.write(path.sublist(1), value);
    }
    if (_shelved(path) case final w?) {
      final on = value.toLowerCase() == 'on';
      if (!on && value.toLowerCase() != 'off') return 'please use on or off';
      return shelf!.turn(w.name, on);
    }
    // Never as a word of a command: it would stand on the screen.
    if (path[1] == 'password') return 'please type password set. It is asked for then and not shown';
    if (path[1] == 'listed') {
      final on = value.toLowerCase() == 'on';
      if (!on && value.toLowerCase() != 'off') return 'please use on or off';
      TerminalStats.instance.setListed(me.call, on);
      return null;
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
      only != null && path.firstOrNull != only
      ? const []
      : path.length < 2 || path.first == 'settings' || path.first == 'stats' || path.first == TerminalNotices.folder
          ? (_shelved(path) == null && !(path.length == 2 && path[1] == 'listed')
              ? const []
              : const ['on', 'off'])
          : (await _wapp(path.first))?.choices(path.sublist(1)) ?? const [];

  Future<void> entered(TermShell sh) async {
    final cwd = _real(sh.cwd);
    final at = cwd.firstOrNull;
    for (final e in _ready.entries.toList()) {
      if (e.key != at) await e.value.entered(null);
    }
    if (_theirs[at] case final show?) {
      final back = await show();
      if (_closed) return;
      if (back) return sh.go(const []);
      // The one of this station instead, where it has one.
      _theirs.remove(at);
      _look();
      sh.say('$at could not be opened on your own computer.\n');
      return sh.go(_offers.containsKey(at) ? [at!] : const []);
    }
    final w = _ready[at];
    // What can be done here is the wapp's to say.
    sh
      ..extra = {...?w?.commands}
      ..extraHelp = w?.help ?? const {}
      ..options = w?.options;
    sh
      ..talk = null
      ..posts = null
      ..bare = w?.bare ?? const [];
    if (at == 'stats' && cwd.length == 1) {
      sh.say(TerminalStats.instance.overview(sh, me.call));
    }
    final bell = cwd.length == 1 && at == TerminalNotices.folder;
    if (bell) notices.list(sh, const []);
    await w?.entered(cwd.sublist(1));
    sh.placeName = w?.placeName ?? '';
    sh.posts = bell ? (args) async => notices.list(sh, args) : w?.posts;
    sh.talk = w?.talk?.also({for (final o in _offers.values) ...o.forms});
  }
}
