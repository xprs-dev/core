import 'dart:convert';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/terminal/client/xprs_command.dart';

void main() {
  XprsTarget t(String w, {int? port}) => XprsTarget.parse(w, port: port)!;

  test('which way it goes', () {
    const rns = XprsWay.reticulum, ssh = XprsWay.ssh;
    expect(t('x1watt').ways, [rns, ssh]);
    expect(t('x1watt@xprs.chat').ways, [ssh, rns]);
    expect(t('x1watt@xprs.chat:2222').ways, [ssh]);
    expect(t('x1watt', port: 2222).ways, [ssh]);
    // A station by its callsign, with a person or without one.
    expect(t('x1watt@x3abcd').station, 'X3ABCD');
    expect(t('x1watt@x3abcd').ways, [rns]);
    expect((t('x3abcd').user, t('x3abcd').station), ('', 'X3ABCD'));
    expect('${t('x1watt@x3abcd').hub}', 'wss://xprs.chat/rns');
    expect('${t('x1watt').hub}', 'wss://xprs.chat/rns');
    expect('${t('x1watt@127.0.0.1:8080').hub}', 'ws://127.0.0.1:8080/rns');
    expect('${t('x1watt@example.org').hub}', 'wss://example.org/rns');
  });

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
    expect(XprsCommandLine.parse(['x1watt', '--rns']).only, XprsWay.reticulum);
    expect(XprsCommandLine.parse(['--ssh', 'x1watt']).only, XprsWay.ssh);
    expect(XprsCommandLine.parse(['x1watt', '--ssh', '--rns']).error,
        isNotEmpty);
    expect(XprsCommandLine.parse(['x1watt@x3abcd', '--ssh']).error,
        contains('X3ABCD'));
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

  test('known stations: the callsigns agreed for the identity of this computer',
      () {
    final k = KnownStations('xprs.chat:22 SHA256:aaa X1WATT\n');
    expect(k.mayLogin('xprs.chat:22', 'x1watt'), isTrue);
    expect(k.mayLogin('xprs.chat:22', 'X1OTHER'), isFalse);
    expect(k.mayLogin('other:22', 'X1WATT'), isFalse);
    // Nothing is agreed with a station whose key was never accepted.
    k.allowLogin('other:22', 'X1WATT');
    expect(k.mayLogin('other:22', 'X1WATT'), isFalse);
    k.allowLogin('xprs.chat:22', 'x1abcd');
    expect(k.text, 'xprs.chat:22 SHA256:aaa X1WATT X1ABCD\n');
    expect(KnownStations(k.text).mayLogin('xprs.chat:22', 'X1ABCD'), isTrue);
    // The same key again keeps the yes; another key is another station.
    k.accept('xprs.chat:22', 'SHA256:aaa');
    expect(k.mayLogin('xprs.chat:22', 'X1WATT'), isTrue);
    k.accept('xprs.chat:22', 'SHA256:bbb');
    expect(k.mayLogin('xprs.chat:22', 'X1WATT'), isFalse);
    expect(k.text, 'xprs.chat:22 SHA256:bbb\n');
  });

  test('the identities of this computer', () {
    final key = 'nsec1${'q' * 58}';
    final l = LocalIdentities.parse(jsonEncode({
      'profiles': [
        {'id': 'X1AAAA', 'callsign': 'X1AAAA', 'nsec_enc': {'ct': 'x'}},
        {
          'id': 'X1BBBB',
          'callsign': 'X1BBBB',
          'nsec': key,
          'licenceCallsign': 'ct1abc',
          'licenceCallsigns': ['CT1ABC', 'EA1XYZ'],
        },
        {'id': '../../etc', 'callsign': 'X1EVIL', 'nsec': key},
        'junk',
      ],
      'active': 'X1AAAA',
    }));
    expect(l.all.map((p) => p.id), ['X1AAAA', 'X1BBBB']);
    // No name: the one in use in the desktop program.
    expect(l.choose('')!.id, 'X1AAAA');
    expect(l.choose('')!.nsec, isEmpty);
    expect(l.choose('x1bbbb')!.nsec, key);
    expect(l.choose('ea1xyz')!.callsign, 'X1BBBB');
    expect(l.choose('X1NONE'), isNull);
    expect(l.choose('new'), isNull);
    expect(LocalIdentities.keyFile('X1AAAA'), 'keycache-X1AAAA.json');
    expect(LocalIdentities.keyOf(jsonEncode({'pmk': 'AAAA', 'nsec': key})), key);
    expect(LocalIdentities.keyOf('{"nsec":"12345678"}'), isEmpty);
    expect(LocalIdentities.keyOf('not json'), isEmpty);
    expect(LocalIdentities.parse('not json').all, isEmpty);
    expect(LocalIdentities.parse('[]').choose(''), isNull);
    // One profile and no active one written: that one.
    expect(
        LocalIdentities.parse('{"profiles":[{"id":"X1CC","callsign":"X1CC"}]}')
            .choose('')!
            .id,
        'X1CC');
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

  test('torrents: by callsign or link, with a place in them', () {
    TorrentWords? t(String line) =>
        XprsCommandLine.parse(line.split(' ')).torrent;
    String e(String line) => XprsCommandLine.parse(line.split(' ')).error;
    var w = t('get x6abcd')!;
    expect((w.verb, w.x6, w.path, w.folder, w.keep), ('get', 'X6ABCD', '', '', false));
    w = t('get X6ABCD /Films/Old/ --to /tmp/x --keep')!;
    expect((w.path, w.folder, w.keep), ('Films/Old', '/tmp/x', true));
    for (final l in [
      '@X6ABCD/FILMS/OLD',
      'https://xprs.dev/X6ABCD/FILMS/OLD',
      'xprs://X6ABCD/films/old/'
    ]) {
      w = t('files $l')!;
      expect((w.x6, w.names.join('/')), ('X6ABCD', 'FILMS/OLD'), reason: l);
    }
    // The address: X6 and the whole key, wherever it was copied from.
    const whole = 'X6SCGPL038WDLYJZCA5LTXTNXHHG96YV7PUCLP8UCU4ZLEFLX9RFAQFUH7A7';
    w = t('get $whole/FIELD-DAY/FILM-MP4')!;
    expect((w.x6, w.key.length, w.names.join('/')), ('X6SCGP', 64, 'FIELD-DAY/FILM-MP4'));
    w = t('get https://example.org/${whole.toLowerCase()}/photos')!;
    expect((w.x6, w.key.length, w.names.single), ('X6SCGP', 64, 'PHOTOS'));
    w = t('get $whole-${'0a' * 32} --to /tmp/x')!;
    expect((w.key.length, w.version.length, w.folder), (64, 64, '/tmp/x'));
    expect(e('get ${whole.replaceFirst('SCGP', 'SCGQ')}'), contains('Not a torrent'),
        reason: 'one letter wrong: its check digits say so');
    w = t('get xprs://in/x6abcd/films/film-mp4?at=x3efgh')!;
    expect((w.x6, w.names.join('/')), ('X6ABCD', 'FILMS/FILM-MP4'));
    w = t('get @X6ABCD-1F3A9C04B2E7')!;
    expect((w.x6, w.version, w.names.length), ('X6ABCD', '1F3A9C04B2E7', 0));
    w = t('get https://xprs.dev/in/x6abcd')!;
    expect((w.x6, w.names.length), ('X6ABCD', 0));
    expect(t('share ./Photos')!.folder, './Photos');
    expect(t('find field day 2026')!.path, 'field day 2026');
    expect(e('find x'), contains('words'));
    expect(e('get X1WATT'), contains('Not a torrent'));
    expect(e('get X6ABCD --to'), contains('takes a folder'));
    expect(e('files X6ABCD --keep'), contains('Unknown option'));
    expect(e('share a b'), contains('one folder'));
    // One word is still a person.
    expect(XprsCommandLine.parse(['get']).target!.user, 'get');
  });
}
