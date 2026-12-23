/*
 * What a person sees first in the XPRS terminal: the name in large letters, as
 * a bulletin board greeted its callers, and in a few words where they are. It
 * fits a phone held upright (40 columns).
 */
import 'term_shell.dart';

class TermWelcome {
  const TermWelcome(
      {required this.width,
      required this.color,
      this.many = false,
      this.station = ''});
  final int width;
  final bool color;

  /// The terminal has 256 colors.
  final bool many;

  /// The name of this place: `xprs.chat`.
  final String station;

  static const _art = [
    r' __  __ ____  ____  ____',
    r' \ \/ /|  _ \|  _ \/ ___|',
    r'  \  / | |_) | |_) \___ \',
    r'  /  \ |  __/|  _ < ___) |',
    r' /_/\_\|_|   |_| \_\____/',
  ];

  /// From light to deep, one for each row of the name.
  static const _sky = [87, 81, 75, 69, 63];

  /// Where people are, each in its color.
  String _places(String s) => s
      .replaceAll('internet', _p(TermShell.cyan, 'internet'))
      .replaceAll('Wi-Fi', _p(TermShell.green, 'Wi-Fi'))
      .replaceAll('Bluetooth', _p(TermShell.blue, 'Bluetooth'))
      .replaceAll(RegExp(r'\bradio\b'), _p(TermShell.yellow, 'radio'))
      .replaceAll(RegExp(r'\bphone\b'), _p(TermShell.green, 'phone'))
      .replaceAll(RegExp(r'\bweb\b'), _p(TermShell.cyan, 'web'))
      .replaceAll(RegExp(r'\bterminal\b'), _p(TermShell.magenta, 'terminal'))
      .replaceAll(RegExp(r'\bcallsign\b'), _p(TermShell.green, 'callsign'))
      .replaceAll(RegExp(r'\bkey\b'), _p(TermShell.yellow, 'key'));

  String _p(String style, String s) => color ? '\x1b[${style}m$s\x1b[0m' : s;
  String _w(String s) => _places(TermShell.wrapTo(s, 1, width));

  String _rule() => _p(TermShell.blue, ' ${'-' * (width - 2).clamp(10, 60)}');

  String press(String why) => ' Press ${_p(TermShell.yellow, 'Enter')} $why';

  /// The banner, the same for everybody.
  String banner() => [
        '',
        for (var i = 0; i < _art.length; i++)
          _p(many ? '1;38;5;${_sky[i]}' : TermShell.cyan, _art[i]),
        '',
        ' ${_p(TermShell.yellow, station.isEmpty ? 'XPRS' : station)}',
        ' ${_w('An open network for messages. It works over internet / Wi-Fi / Bluetooth / radio.')}',
        _rule(),
        '',
      ].join('\n');

  /// For somebody new, before anything is asked of them.
  /// No example callsign here: it reads as the one they were given. How to
  /// come back is said with their own, once they have it ([identity]).
  String newcomer({int here = 0}) => [
        banner(),
        ' ${_p(TermShell.green, 'Welcome to XPRS!')}',
        '',
        ' ${_w('Here you can chat with people everywhere. Some use a phone or the web. Others use a radio or a terminal like you.')}',
        '',
        ' ${_w('You do not need to sign up. You receive your own callsign and your own key.')}',
        '',
        if (here > 0) ...[
          ' ${_w(here == 1 ? 'One person is using the terminal now.' : '$here people are using the terminal now.')}',
          '',
        ],
        '',
      ].join('\n');

  /// The identity made for them.
  String identity(String callsign, String nsec, String command) => [
        '',
        ' This is your new identity:',
        '',
        '   Callsign   ${_p(TermShell.green, callsign)}',
        '   Key        ${_p(TermShell.yellow, nsec)}',
        '',
        ' ${_p(TermShell.yellow, 'SAVE THE KEY NOW.')} '
            '${TermShell.wrapTo('It is shown only once and we do not keep a copy. Anyone who has it can write in your name. Nobody can recover it for you.', 1, width, first: 19)}',
        '',
        ' ${_w('To come back later type this command:')}',
        '',
        '   ${_p(TermShell.green, command)}',
        '',
        ' ${_w('Paste the key when you are asked for the password. The same key also works in the XPRS app under Import nsec.')}',
        '',
        '',
      ].join('\n');

  /// For somebody who is in.
  String inside({required String name, required bool back, required String first}) => [
        if (back) banner(),
        ' ${_p(TermShell.green, back ? 'Welcome back $name!' : 'You are now inside the platform as $name.')}',
        '',
        for (final (c, what) in [
          if (first.isNotEmpty) ('cd $first', 'start talking'),
          ('groups', 'show the most active groups'),
          ('msg CALLSIGN hello', 'write to one person'),
          ('ls', 'show what is here'),
          ('cd settings', 'choose your name'),
          ('help', 'show all commands'),
        ])
          '   ${_p(TermShell.green, c.padRight(20))}$what',
        '',
        ' The ${_p(TermShell.yellow, 'Tab')} key completes names for you.',
        '',
        '',
      ].join('\n');
}
