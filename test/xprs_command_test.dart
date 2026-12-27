import 'package:test/test.dart';
import 'package:xprs_core/src/services/terminal/client/xprs_command.dart';

void main() {
  XprsTarget t(String w, {int? port}) => XprsTarget.parse(w, port: port)!;

  test('a callsign and a station', () {
    final a = t('x1watt@xprs.chat');
    expect([a.user, a.host, a.port, a.hostDefaulted],
        ['X1WATT', 'xprs.chat', 22, false]);
    expect(a.label, 'X1WATT@xprs.chat');
    expect(a.login, 'X1WATT');
  });

  test('a callsign alone goes to the meeting point', () {
    final a = t('x1watt');
    expect([a.user, a.host, a.port, a.hostDefaulted],
        ['X1WATT', 'xprs.chat', 22, true]);
  });

  test('a station alone is a newcomer', () {
    final a = t('xprs.chat');
    expect([a.user, a.host, a.login], ['', 'xprs.chat', 'new']);
    expect(t('localhost').host, 'localhost');
    expect(t('localhost').user, '');
  });

  test('ports: after a colon, in brackets, or as the option', () {
    expect(t('x1watt@example.org:2222').port, 2222);
    expect(t('x1watt@example.org', port: 2200).port, 2200);
    expect(t('x1watt@[::1]:2222').host, '::1');
    expect(t('x1watt@[::1]:2222').port, 2222);
    expect(t('127.0.0.1:2222').port, 2222);
    expect(t('x1watt@example.org:2222').label, 'X1WATT@example.org:2222');
    expect(t('x1watt@Example.org:2222').stationKey, 'example.org:2222');
  });

  test('a name that is no callsign is left as typed', () {
    expect(t('Maria@xprs.chat').user, 'Maria');
  });

  test('what is no target', () {
    for (final w in ['', '@host', 'user@', '-x', 'a b', 'u@h:0', 'u@h:x',
        'u ser@h', 'u@[::1', 'u@h/..']) {
      expect(XprsTarget.parse(w), isNull, reason: w);
    }
  });

  test('the command line', () {
    expect(XprsCommandLine.parse([]).help, isTrue);
    expect(XprsCommandLine.parse(['--help']).help, isTrue);
    expect(XprsCommandLine.parse(['--version']).showVersion, isTrue);
    expect(XprsCommandLine.parse(['x1watt', '-p', '2222']).target!.port, 2222);
    expect(XprsCommandLine.parse(['-p', '2222', 'x1watt']).target!.port, 2222);
    expect(XprsCommandLine.parse(['x1watt', '-p']).error, isNotEmpty);
    expect(XprsCommandLine.parse(['x1watt', 'x1other']).error, isNotEmpty);
    expect(XprsCommandLine.parse(['--nope']).error, contains('--nope'));
  });

  test('a launch with a link is for the window, any other word for the terminal', () {
    expect(XprsCommandLine.wantsTerminal([]), isFalse);
    expect(XprsCommandLine.wantsTerminal(['xprs://in/x5abcd']), isFalse);
    expect(XprsCommandLine.wantsTerminal(['https://xprs.dev/in/x5']), isFalse);
    expect(XprsCommandLine.wantsTerminal(['x1watt']), isTrue);
    expect(XprsCommandLine.wantsTerminal(['--help']), isTrue);
  });

  test('known stations: unknown, known, changed, and the file text', () {
    final k = KnownStations('# mine\nxprs.chat:22 SHA256:aaa\n\nbroken\n');
    expect(k.verdict('xprs.chat:22', 'SHA256:aaa'), 'known');
    expect(k.verdict('xprs.chat:22', 'SHA256:bbb'), 'changed');
    expect(k.verdict('other:22', 'SHA256:aaa'), 'unknown');
    k.accept('other:22', 'SHA256:ccc');
    expect(KnownStations(k.text).verdict('other:22', 'SHA256:ccc'), 'known');
    expect(k.text, 'xprs.chat:22 SHA256:aaa\nother:22 SHA256:ccc\n');
  });

  test('a typed line: backspace takes a whole character', () {
    final l = TypedLine();
    for (final b in 'ab'.codeUnits) {
      l.key(b);
    }
    for (final b in [0xc3, 0xa9]) {
      l.key(b); // é
    }
    l.key(127);
    expect(String.fromCharCodes(l.bytes), 'ab');
    l.key(21);
    expect(l.bytes, isEmpty);
    l.key(1); // a control key is not part of the answer
    expect(l.bytes, isEmpty);
    expect(l.key(13), isTrue);
  });
}
