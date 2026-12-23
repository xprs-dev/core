/*
 * TerminalDoor -- who may come in through SSH, and what they find
 * (app/docs/plan-ssh.md).
 *
 *   ssh x1abcd@host   a callsign: the password is their nsec (TerminalKeys)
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

class TerminalDoor {
  final TerminalKeys keys;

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

  /// What a person types to come back as [call].
  final String Function(String call) command;

  /// The wapps this station runs in its terminal, for one person.
  final List<TextWappOffer> Function(XprsPerson who) wapps;

  TerminalDoor({
    TerminalKeys? keys,
    required this.host,
    required this.allow,
    required this.command,
    this.place = _noPlace,
    this.newcomers = _none,
    this.wapps = _noWapps,
  }) : keys = keys ?? TerminalKeys.instance;

  static List<TextWappOffer> _noWapps(XprsPerson _) => const [];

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
        password: (user, password) async {
          final call = keys.open(password, user);
          if (call != null && allow(call)) {
            return SshPasswordVerdict(true, '', call);
          }
          if (call != null) keys.close(call);
          await Future<void>.delayed(refusal);
          // Said after a refusal, never before the login: the prompt of the
          // client says "password", and here that is the key.
          return SshPasswordVerdict(
              false,
              password.trim().toLowerCase().startsWith('nsec1')
                  ? ''
                  : 'The password is your private key: nsec1...');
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

  Future<void> _newcomer(SshSession s) async {
    void say(String t) => s.writeText(t.replaceAll('\n', '\r\n'));
    final maker = newcomers();
    // Without a terminal nobody would read the key, so none is made.
    if (maker == null || s.command != null || s.term.isEmpty) {
      say('To use XPRS open a terminal here. Commands cannot be sent directly.\n');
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
            return say(look.identity(
                me!.callsign, me!.nsec, command(me!.callsign.toLowerCase())));
          }
          opened = keys.open(k.nsec, k.callsign);
          if (opened == null) {
            say('\n This callsign was just taken. Please connect again.\n');
            return s.close(1);
          }
          await maker.claim(k);
          wait.stop();
          // Off the screen, and off what can be scrolled back to.
          s.writeText('\x1b[2J\x1b[3J\x1b[H');
          final sh = _shell(s, opened!, input: false);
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
      {String? command, bool input = true}) {
    var ended = false;
    final home = XprsHome(XprsPerson(user, keys.scalarFor(user)!), wapps);
    void end([int status = 0]) {
      if (ended) return;
      ended = true;
      home.close();
      s.close(status);
    }

    final sh = home.sh = TermShell(
      user: user,
      host: host(),
      tree: home,
      out: s.writeText,
      exit: end,
      entered: home.entered,
    )
      ..width = s.cols
      ..color = command == null && s.term.isNotEmpty && s.term != 'dumb';
    home.start();
    s.resized.listen((_) => sh.width = s.cols);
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
    sh.say(_look(s).inside(
        name: home.me.nick.isEmpty ? user : home.me.nick,
        back: input,
        start: home.firstSteps));
    sh.line.start();
    return sh;
  }
}
