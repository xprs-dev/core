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
        ' ${_w('An open network of messages, over the internet, Wi-Fi, Bluetooth and radio.')}',
        _rule(),
        '',
      ].join('\n');

  /// For somebody new, before anything is asked of them.
  String newcomer({int here = 0}) => [
        banner(),
        ' ${_p(TermShell.green, 'Hello, and welcome!')}',
        '',
        ' ${_w('Here you can chat with people who are on a phone, on the web, on a radio, or in a terminal like you.')}',
        '',
        ' ${_w('There is nothing to sign up for. You get a callsign and a key of your own, and that is all it takes.')}',
        '',
        if (here > 0) ...[
          ' ${_w(here == 1 ? 'One person is in the terminal now.' : '$here people are in the terminal now.')}',
          '',
        ],
        ' ${TermShell.wrapTo('Been here before? Leave with Ctrl-C and come back with your callsign:', 1, width)}',
        '',
        '   ${_p(TermShell.green, 'ssh')} ${_p(TermShell.cyan, 'x1abcd')}@$station',
        '',
        '',
      ].join('\n');

  /// The identity made for them.
  String identity(String callsign, String nsec, String command) => [
        '',
        ' This is you now:',
        '',
        '   Callsign   ${_p(TermShell.green, callsign)}',
        '   Key        ${_p(TermShell.yellow, nsec)}',
        '',
        ' ${_p(TermShell.yellow, 'SAVE THE KEY NOW.')} '
            '${TermShell.wrapTo('It is shown only this once and is not kept here. Whoever has it is you, and nobody can give it back to you.', 1, width, first: 19)}',
        '',
        ' ${_w('To come back later, type')}',
        '',
        '   ${_p(TermShell.green, command)}',
        '',
        ' ${_w('and paste the key when it asks for the password. The same key works in the XPRS app (Import nsec).')}',
        '',
        '',
      ].join('\n');

  /// For somebody who is in.
  String inside({required String name, required bool back, required String first}) => [
        if (back) banner(),
        ' ${_p(TermShell.green, back ? 'Welcome back, $name!' : 'You are in, $name.')}',
        '',
        for (final (c, what) in [
          if (first.isNotEmpty) ('cd $first', 'go in and talk'),
          ('ls', 'see what is here'),
          ('cd settings', 'choose your name'),
          ('help', 'everything else'),
        ])
          '   ${_p(TermShell.green, c.padRight(13))}$what',
        '',
        ' The ${_p(TermShell.yellow, 'Tab')} key finishes names for you.',
        '',
        '',
      ].join('\n');
}
