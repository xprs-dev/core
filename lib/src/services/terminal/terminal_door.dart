/*
 * TerminalDoor -- who may come in through SSH or Telnet, and what they find:
 * the PIN or an enrolled key (TerminalKeys), the owner list of allowed
 * callsigns, and the shell (TermShell over XprsTermTree).
 *
 * Pure: the sockets are DoorListener's. Every host (phone, desktop, server)
 * builds the same door; TerminalDoors (terminal_doors_io.dart) opens it on
 * the ports the owner chose.
 */
import 'dart:async';
import 'dart:typed_data';

import '../station/ssh/ssh_connection.dart';
import '../station/telnet/telnet_connection.dart';
import 'door_connection.dart';
import 'term_line.dart';
import 'term_shell.dart';
import 'term_tree.dart';
import 'terminal_keys.dart';

class TerminalDoor {
  final TerminalKeys keys;

  /// The name this archive goes by in the prompt (its X3).
  final String Function() host;

  /// The owner's say: may this callsign use the terminal here?
  final bool Function(String call) allow;

  /// The folders for [user]; the core tree by default.
  final TermTree Function(String user) treeFor;

  TerminalDoor({
    TerminalKeys? keys,
    required this.host,
    required this.allow,
    TermTree Function(String user)? treeFor,
  })  : keys = keys ?? TerminalKeys.instance,
        treeFor = treeFor ?? ((u) => XprsTermTree(u));

  /// PIN tries on one Telnet connection.
  static const int telnetTries = 3;

  bool allowed(String user) {
    final u = TerminalKeys.norm(user);
    return u.isNotEmpty && allow(u) && keys.enrolled(u);
  }

  /// The words for a PIN that did not open the key.
  static String why(TerminalUnlockResult r) {
    switch (r.outcome) {
      case TerminalUnlock.opened:
        return '';
      case TerminalUnlock.wrong:
      case TerminalUnlock.unknown:
        return 'Wrong PIN.';
      case TerminalUnlock.malformed:
        return 'The PIN is ${TerminalKeys.pinLength} digits.';
      case TerminalUnlock.doorClosed:
        return 'This account does not allow login over Telnet. Use SSH.';
      case TerminalUnlock.wait:
        final w = r.wait;
        final say = w.inHours >= 1
            ? '${w.inHours} h ${w.inMinutes % 60} min'
            : w.inMinutes >= 1
                ? '${w.inMinutes} min'
                : '${w.inSeconds.clamp(1, 59)} s';
        return 'Too many tries. Wait $say.';
    }
  }

  /// Somebody not enrolled or not allowed is told what a wrong PIN is told.
  Future<TerminalUnlockResult> _try(String user, String pin, String door) =>
      allowed(user)
          ? keys.unlock(user, pin, door: door)
          : Future.value(const TerminalUnlockResult(TerminalUnlock.wrong));

  // ---- SSH ----

  SshDoor ssh() => SshDoor(
        banner: 'XPRS on ${host()}\r\n',
        keyAllowed: (user, line) async =>
            allowed(user) && keys.sshKeyKnown(user, line),
        pin: (user, pin) async {
          final r = await _try(user, pin, 'ssh');
          return SshPinVerdict(r.ok, why(r));
        },
        // The key a PIN opened lives as long as the connection, whatever
        // the client did with it.
        ended: (user, by) {
          if (by == 'pin') keys.close(user);
        },
        session: (s) => _shell(s, TerminalKeys.norm(s.user),
            unlocked: s.loggedInBy == 'pin', door: 'ssh', command: s.command),
      );

  // ---- Telnet ----

  /// Login and PIN over a Telnet line, then the same shell.
  void telnet(TelnetConnection c) {
    c.writeText('XPRS on ${host()}\r\n'
        'Telnet is not encrypted: anybody on the way can read your PIN.\r\n'
        'Use SSH for anything private.\r\n\r\n');
    var tries = 0;
    var gone = false;
    String? opened;
    late final TermLine login;
    late final StreamSubscription<Uint8List> sub;
    login = TermLine(
      write: c.writeText,
      prompt: () => 'login: ',
      onEnd: c.close,
      onLine: (name) async {
        final user = TerminalKeys.norm(name);
        if (user.isEmpty) return;
        final pin = await login.askSecret('PIN: ');
        final r = await _try(user, pin.trim(), 'telnet');
        if (!r.ok) {
          c.writeText('${why(r)}\r\n');
          if (++tries >= telnetTries) c.close();
          return;
        }
        if (gone) return keys.close(user); // left while it was checked
        opened = user;
        c.loggedIn = true;
        final typed = login.stop();
        final sh =
            _shell(c, user, unlocked: true, door: 'telnet', input: false);
        sub.onData(sh.line.feed);
        if (typed.isNotEmpty) sh.line.feed(typed);
      },
    );
    sub = c.input.listen(login.feed, onDone: () {
      gone = true;
      final u = opened;
      if (u != null) keys.close(u);
    });
    login.start();
  }

  // ---- the shell ----

  TermShell _shell(TextSession s, String user,
      {required bool unlocked,
      required String door,
      String? command,
      bool input = true}) {
    // A key this shell opened itself (the `unlock` command) is its own to
    // close; the one the login opened belongs to the connection.
    var open = unlocked, mine = false, ended = false;
    void end([int status = 0]) {
      if (ended) return;
      ended = true;
      if (mine) keys.close(user);
      s.close(status);
    }

    final sh = TermShell(
      user: user,
      host: host(),
      tree: treeFor(user),
      out: s.writeText,
      exit: end,
      extra: {
        'unlock': (sh, _) async {
          if (open) return sh.say('Your key is open for this session.\n');
          final r = await keys.unlock(
              user, (await sh.line.askSecret('PIN: ')).trim(),
              door: door);
          if (!r.ok) return sh.say('${why(r)}\n');
          if (ended) return keys.close(user);
          open = mine = true;
          sh.say('Your key is open for this session.\n');
        },
      },
      extraHelp: const {'unlock': 'open your key with the PIN, to write'},
    )..width = s.cols;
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
    sh.say('Signed in as ${user.toLowerCase()}.\n'
        '${open ? '' : 'You came in with an SSH key: type unlock to open your '
            'XPRS key with the PIN.\n'}'
        'Type help for the commands, Tab to complete.\n');
    sh.line.start();
    return sh;
  }
}
