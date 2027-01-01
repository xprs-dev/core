/*
 * TerminalDoor -- who may come in through SSH, and what they find
 * (app/docs/plan-ssh.md).
 *
 *   ssh x1abcd@host   a callsign: the password is their nsec (TerminalKeys),
 *                     or the password they chose here (TerminalPasswords)
 *   ssh host          anybody else, where newcomers are taken: a new identity
 *                     is made (XprsNewIdentity), its nsec shown once, and they
 *                     are in as that
 *
 * Then the shell (TermShell over XprsHome). Pure: the sockets are
 * DoorListener's. Every host (phone, desktop, server) builds the same door;
 * TerminalDoors (terminal_doors_io.dart) opens it on the port the owner chose.
 */
import 'dart:async';
import 'dart:typed_data';

import '../wapps/text/text_wapp.dart';
import '../people/xprs_new_identity.dart';
import '../people/xprs_persons.dart';
import '../station/ssh/ssh_connection.dart';
import 'door_connection.dart';
import 'term_line.dart';
import 'term_shell.dart';
import 'term_welcome.dart';
import 'xprs_home.dart';
import 'terminal_keys.dart';
import '../log_service.dart';
import 'terminal_notices.dart';
import 'terminal_stats.dart';
import 'terminal_passwords.dart';

class TerminalDoor {
  final TerminalKeys keys;

  /// The passwords people chose here, each locking a copy of their key.
  final TerminalPasswords passwords;

  /// The name this archive goes by in the prompt (its X3).
  final String Function() host;

  /// The owner's say: may this callsign use the terminal here?
  final bool Function(String call) allow;

  /// Makes identities for newcomers; null: this door takes none. Asked at
  /// each login: a door opens from the saved settings before the config of a
  /// server is read.
  final XprsNewIdentity? Function() newcomers;

  /// The name of this place, for the welcome.
  final String Function() place;

  /// Finds the password somebody set in the app ([TerminalLogins.ready]);
  /// null on a host that does not look.
  final Future<int> Function(String user, {bool wait})? findPassword;

  /// Whether that search is still running for [user].
  final bool Function(String user)? searching;

  /// What a person types to come back as [call].
  final String Function(String call) command;

  /// The wapps this station runs in its terminal, for one person.
  final List<TextWappOffer> Function(XprsPerson who) wapps;

  /// What loads and unloads them, for an owner of the station; null for
  /// everybody else.
  final TextWappShelf? Function(String call) shelf;

  TerminalDoor({
    TerminalKeys? keys,
    TerminalPasswords? passwords,
    required this.host,
    required this.allow,
    required this.command,
    this.place = _noPlace,
    this.newcomers = _none,
    this.wapps = _noWapps,
    this.shelf = _noShelf,
    this.findPassword,
    this.searching,
  })  : keys = keys ?? TerminalKeys.instance,
        passwords = passwords ?? TerminalPasswords.instance;

  static List<TextWappOffer> _noWapps(XprsPerson _) => const [];

  static TextWappShelf? _noShelf(String _) => null;

  static XprsNewIdentity? _none() => null;
  static String _noPlace() => '';

  /// How long a wrong key is held back, as sshd does.
  static const Duration refusal = Duration(seconds: 2);

  /// New identities in an hour, from one address and from all: a person needs
  /// one, a program scanning the internet would take any number.
  static const int perPeer = 10, perHour = 200;
  static const int _hourMs = 3600 * 1000;
  static final Map<String, List<int>> _made = {};

  static bool _mayMake(String peer, int now) {
    _made.removeWhere((_, l) {
      l.removeWhere((t) => now - t > _hourMs);
      return l.isEmpty;
    });
    final all = _made.values.fold(0, (n, l) => n + l.length);
    final mine = _made.putIfAbsent(peer, () => []);
    if (all >= perHour || mine.length >= perPeer) return false;
    mine.add(now);
    return true;
  }

  /// For tests.
  static void debugForgetMade() => _made.clear();

  SshDoor ssh() => SshDoor(
        guest: (user) => newcomers() != null && !keys.isCallsign(user),
        isKey: _isKey,
        heldWords: (held, newcomer) {
          final wait = TerminalPasswords.waitWords(held);
          return newcomer
              ? 'Too many failed connections came from your network. New accounts can be made here again in $wait.\r\nWith a key you can log in now: ${command('CALLSIGN')}'
              : 'Too many failed connections came from your network. For $wait only your private key (nsec1...) is accepted here. Passwords work again after that.';
        },
        password: (user, password, peer, say) async {
          final isKey = _isKey(password);
          var key = password;
          var wait = Duration.zero;
          if (!isKey) {
            // The password they chose here or in the app opens the key this
            // station keeps, or finds now.
            final find = keys.isCallsign(user) &&
                    TerminalPasswords.shaped(password)
                ? findPassword
                : null;
            final at = await find?.call(user) ?? 0;
            var r = await passwords.unlock(user, password, peer: peer);
            if (find != null &&
                r.nsec == null &&
                r.wait == Duration.zero &&
                (searching?.call(user) ?? false)) {
              // Said while they wait, to whoever tries whatever name.
              say('Looking for a password set in the XPRS app. This can take a moment, please wait.');
            }
            if (find != null &&
                r.nsec == null &&
                r.wait == Duration.zero &&
                await find(user, wait: true) != at) {
              // It came in meanwhile. Where there was one before, its count
              // of wrong tries goes on and wants its pause.
              if (at != 0) await Future<void>.delayed(refusal);
              r = await passwords.unlock(user, password, peer: peer);
            }
            key = r.nsec ?? '';
            wait = r.wait;
          }
          final call = key.isEmpty ? null : keys.open(key, user);
          if (call != null && allow(call)) {
            return SshPasswordVerdict(true, '', call);
          }
          if (call != null) keys.close(call);
          await Future<void>.delayed(refusal);
          // Said after a refusal, never before the login: the prompt of the
          // client says "password". The same words whether or not this
          // callsign has a password here.
          return SshPasswordVerdict(
              false,
              isKey
                  ? ''
                  : wait > const Duration(seconds: 5)
                      ? 'Too many wrong passwords. Try again in ${TerminalPasswords.waitWords(wait)}, or log in with your private key (nsec1...).'
                      : searching?.call(user) ?? false
                          ? 'Still looking for a password set in the XPRS app. Please try the same password again in a minute.'
                          : 'Type your password, or your private key (nsec1...).');
        },
        // The key lives as long as the connection, whatever the client did
        // with it.
        ended: (user, by, opened) {
          if (opened is String) keys.close(opened);
        },
        session: (s) {
          final call = s.opened;
          if (call is String) {
            _shell(s, call, command: s.command);
          } else {
            unawaited(_newcomer(s));
          }
        },
      );

  static bool _isKey(String typed) =>
      typed.trim().toLowerCase().startsWith('nsec1');

  Future<void> _newcomer(SshSession s) async {
    void say(String t) => s.writeText(t.replaceAll('\n', '\r\n'));
    final maker = newcomers();
    // Without a terminal nobody would read the key, so none is made.
    if (maker == null || s.command != null || s.term.isEmpty) {
      say('To use XPRS open a terminal here. Commands cannot be sent directly.\n');
      // A program that looks around: its place is held back when it goes on.
      s.blame(DoorOffence.program);
      return s.close(1);
    }
    final look = _look(s);
    XprsIdentityKeys? me;
    String? opened;
    late final TermLine wait;
    late final StreamSubscription<Uint8List> sub;
    var busy = false;
    wait = TermLine(
      write: s.writeText,
      prompt: () => look.press(me == null
          ? 'to continue. '
          : 'after you saved the key. '),
      onEnd: s.close,
      onGiveUp: s.close,
      onLine: (_) async {
        if (busy) return;
        busy = true;
        try {
          final k = me;
          if (k == null) {
            // Only now, for somebody who asked for it.
            if (!_mayMake(s.peer, DateTime.now().millisecondsSinceEpoch)) {
              say('\n Too many new identities from here. Try again in an hour.\n');
              return s.close(1);
            }
            me = await maker.make();
            // The key is shown once: from here nothing ends the connection
            // but the person, or half an hour without a key pressed.
            s.seated();
            return say(look.identity(
                me!.callsign, me!.nsec, command(me!.callsign.toLowerCase())));
          }
          opened = keys.open(k.nsec, k.callsign);
          if (opened == null) {
            say('\n This callsign was just taken. Please connect again.\n');
            return s.close(1);
          }
          await maker.claim(k);
          XprsPerson.noteMade(opened!);
          wait.stop();
          // Off the screen, and off what can be scrolled back to.
          s.writeText('\x1b[2J\x1b[3J\x1b[H');
          final sh = _shell(s, opened!, input: false, isNew: true);
          sub.onData(sh.line.feed);
        } finally {
          busy = false;
        }
      },
    );
    sub = s.input.listen(wait.feed, onDone: () {
      final c = opened;
      if (c != null) keys.close(c);
      s.close();
    });
    say(look.newcomer(
        here: {for (final p in XprsPersons.instance.here) p.call}.length));
    wait.start();
  }

  TermWelcome _look(TextSession s) => TermWelcome(
      width: s.cols,
      color: s.term.isNotEmpty && s.term != 'dumb',
      many: s.term.contains('256'),
      station: place());

  TermShell _shell(TextSession s, String user,
      {String? command, bool input = true, bool isNew = false}) {
    var ended = false;
    final me = XprsPerson(user, keys.scalarFor(user)!);
    // An identity made here has no archive yet, and one that names none is
    // found by nobody who was not listening (XPRS.md 12.8.3, step zero).
    if (isNew) unawaited(me.keepAt(host().toUpperCase()));
    final home = XprsHome(me, wapps, shelf: shelf(user), sinceMs: TerminalStats.instance.lastMs(user),
        hasPassword: command == null ? () => passwords.has(user) : null,
        theirs: {
          if (command == null && s is SshSession)
            for (final n in s.own) n: () => s.shown(n),
        });
    // Somebody at a terminal is a visitor; one command from a script is not.
    final visit = command == null ? TerminalStats.instance.enter(user) : null;
    void end([int status = 0]) {
      if (ended) return;
      ended = true;
      visit?.end();
      home.close();
      s.close(status);
    }

    // An account made a moment ago is lost with its key: said once to who leaves
    // without having looked at it here or set a password.
    var warned = false;
    void leave([int status = 0]) {
      if (isNew && !warned && !home.keySeen && !passwords.has(user)) {
        warned = true;
        final h = home.sh;
        return h.line.interject('${h.paint(TermShell.yellow, h.wrap('Did you save your key? Without it nobody can bring this account back.', 0))}\n'
            '  ${h.paint(TermShell.green, 'cat /settings/nsec')}  shows it\n'
            '  ${h.paint(TermShell.green, 'password set')}        lets you come back with a password\n'
            '  ${h.paint(TermShell.green, 'exit')}                leaves now\n');
      }
      end(status);
    }

    final sh = home.sh = TermShell(
      user: user,
      host: host(),
      tree: home,
      out: s.writeText,
      exit: leave,
      entered: home.entered,
    )
      ..width = s.cols
      ..height = s.rows
      ..color = command == null && s.term.isNotEmpty && s.term != 'dumb';
    home.start();
    // Asked on a line of its own, so only with somebody at a terminal.
    if (command == null) {
      sh
        ..own = {'password': (sh, args) => _password(sh, args, user)}
        ..ownHelp = const {
          'password': 'password set lets you log in with a password instead of the key. password remove ends that.',
        };
    }
    s.resized.listen((_) => sh
      ..width = s.cols
      ..height = s.rows);
    if (command != null) {
      // `ssh x1watt@host ls chat`: one command, then out.
      s.input.listen((_) {}); // what is piped in is not read
      unawaited(sh.run(command).then((_) => end(), onError: (Object e) {
        sh.say('error: $e\n');
        end(1);
      }));
      return sh;
    }
    if (input) s.input.listen(sh.line.feed, onDone: end);
    sh.line.pressed = () {
      visit!.touch();
      home.notices.touched();
    };
    sh.say(_look(s).inside(
        name: home.me.nick.isEmpty ? user : home.me.nick,
        back: input,
        board: TerminalStats.instance.billboard(sh, user),
        start: {
          ...home.firstSteps,
          'cd ${TerminalNotices.folder}': 'see what happened to you',
          'cd stats': 'see who was here and who plays best',
          if (isNew) 'cat /settings/nsec': 'see your key again and save it',
          if (!passwords.has(user))
            'password set': 'log in with a password next time',
        }));
    // Last, where it is read: what happened while they were away. Their mail is
    // opened for it, and somebody with a lot of it does not wait for all.
    unawaited(home.notices
        .ready()
        .timeout(noticesWait, onTimeout: () {})
        .then((_) => ended ? null : sh.say(home.notices.summary(sh)))
        .catchError((Object e) => LogService.instance.add('terminal: no notifications: ${e.runtimeType}'))
        .whenComplete(() {
      if (!ended) sh.line.start();
    }));
    return sh;
  }

  static const Duration noticesWait = Duration(seconds: 3);

  /// `password`, `password set`, `password remove`: the person's own, typed
  /// where nobody reads along and never as a word of the command.
  Future<void> _password(TermShell sh, List<String> args, String user) async {
    void tell(String t) => sh.say('${sh.wrap(t, 0)}\n');
    final has = passwords.has(user);
    final back = command(user.toLowerCase());
    switch (args.isEmpty ? '' : args.first.toLowerCase()) {
      case 'set':
        if (args.length > 1) {
          // What was typed after it may be the password: not kept to scroll
          // back to.
          final h = sh.line.history;
          if (h.isNotEmpty && h.last.contains(args[1])) h.removeLast();
          return sh.bad(
              'Type password set alone. You are asked for the password then, and it is not shown.');
        }
        final d = keys.scalarFor(user);
        if (d == null) return sh.bad('Log in again first.');
        tell(
            'A password has ${TerminalPasswords.passwordMin} characters or more, with an uppercase letter, a number and a special character. Four words or more are a password as well. It is not shown while you type.');
        final a = await sh.line.askSecret('New password: ');
        if (a.isEmpty) return tell('Nothing changed.');
        final fault = TerminalPasswords.faultOf(a, user);
        if (fault != null) return sh.bad('$fault Nothing changed.');
        final b = await sh.line.askSecret('Type it again: ');
        if (a != b) return sh.bad('The two are not the same. Nothing changed.');
        tell('Locking your key. This takes a few seconds.');
        final why = await passwords.set(user, d, a);
        if (why != null) return sh.bad(why);
        tell(
            '${has ? 'Your password is changed' : 'Your password is set'}. Next time type the line below and then the password.');
        sh.say('\n   ${sh.paint(TermShell.green, back)}\n\n');
        return tell(
            'This station keeps your key locked under the password. Without the password nobody opens it, so choose one that is hard to guess. Your key (nsec1...) still logs you in. password remove deletes the locked key.');
      case 'remove':
        if (!has) return tell('You have no password here.');
        passwords.remove(user);
        return tell(
            'Your password is removed and this station keeps no copy of your key. Log in with your key (nsec1...).');
      default:
        return tell(has
            ? 'You have a password here. password set changes it. password remove deletes it and the locked key.'
            : 'You have no password here. password set lets you log in with a password instead of the key.');
    }
  }
}
