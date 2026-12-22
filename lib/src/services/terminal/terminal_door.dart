/*
 * TerminalDoor -- who may come in through SSH (and later Telnet), and what
 * they find: the PIN or an enrolled key (TerminalKeys), the owner list of
 * allowed callsigns, and the shell (TermShell over XprsTermTree).
 *
 * Pure: the sockets are SshServer's. Every host (phone, desktop, server)
 * builds the same door; TerminalDoors (terminal_doors_io.dart) opens it on
 * the port the owner chose.
 */
import 'dart:async';

import '../station/ssh/ssh_connection.dart';
import 'term_shell.dart';
import 'term_tree.dart';
import 'terminal_keys.dart';

class TerminalDoor {
  final TerminalKeys keys;

  /// The name this archive goes by in the prompt (its X3).
  final String Function() host;

  /// The owner list: callsigns allowed in, empty for everybody enrolled.
  final Set<String> Function() allow;

  /// The folders for [user]; the core tree by default.
  final TermTree Function(String user) treeFor;

  TerminalDoor({
    TerminalKeys? keys,
    required this.host,
    required this.allow,
    TermTree Function(String user)? treeFor,
  })  : keys = keys ?? TerminalKeys.instance,
        treeFor = treeFor ?? ((u) => XprsTermTree(u));

  bool allowed(String user) {
    final u = TerminalKeys.norm(user);
    final a = allow();
    return u.isNotEmpty && (a.isEmpty || a.contains(u)) && keys.enrolled(u);
  }

  /// The words for a PIN that did not open the key.
  static String why(TerminalUnlockResult r) {
    switch (r.outcome) {
      case TerminalUnlock.opened:
        return '';
      case TerminalUnlock.wrong:
        return 'Wrong PIN.';
      case TerminalUnlock.malformed:
        return 'The PIN is ${TerminalKeys.pinLength} digits.';
      case TerminalUnlock.doorClosed:
        return 'PIN login is not allowed through this door for this account.';
      case TerminalUnlock.unknown:
        return 'Wrong PIN.';
      case TerminalUnlock.wait:
        final w = r.wait;
        final say = w.inHours >= 1
            ? '${w.inHours} h ${w.inMinutes % 60} min'
            : w.inMinutes >= 1
                ? '${w.inMinutes} min'
                : '${(w.inSeconds).clamp(1, 59)} s';
        return 'Too many tries. Wait $say.';
    }
  }

  SshDoor ssh() => SshDoor(
        banner: 'XPRS on ${host()}\r\n',
        pinPrompt: 'PIN: ',
        pinInstruction: '',
        keyAllowed: (user, line) async =>
            allowed(user) && keys.sshKeyKnown(user, line),
        pin: (user, pin) async {
          // An account that is not here, or not allowed, is told the same
          // as a wrong PIN, after the same wait.
          if (!allowed(user)) return const SshPinVerdict(false, 'Wrong PIN.');
          final r = await keys.unlock(user, pin, door: 'ssh');
          return SshPinVerdict(r.ok, why(r));
        },
        session: (s) => _session(s),
      );

  void _session(SshSession s) {
    final user = TerminalKeys.norm(s.user);
    final opened = s.loggedInBy == 'pin';
    var ended = false;
    void end([int status = 0]) {
      if (ended) return;
      ended = true;
      if (opened) keys.close(user);
      s.close(status);
    }

    final sh = TermShell(
      user: user,
      host: host(),
      tree: treeFor(user),
      out: s.writeText,
      exit: end,
    )..width = s.cols;
    s.resized.listen((_) => sh.width = s.cols);
    if (s.command != null) {
      // `ssh x1watt@host ls chat`: one command, then out.
      unawaited(sh.run(s.command!).whenComplete(end));
      return;
    }
    s.input.listen(sh.line.feed, onDone: end);
    sh.say('Signed in as ${user.toLowerCase()}'
        '${opened ? '' : ' (with a key: your posts need your PIN)'}.\n'
        'Type help for the commands, Tab to complete.\n');
    sh.line.start();
  }
}
