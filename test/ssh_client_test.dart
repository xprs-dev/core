@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/station/ssh/ssh_client.dart';
import 'package:xprs_core/src/services/station/ssh/ssh_client_io.dart';
import 'package:xprs_core/src/services/station/ssh/ssh_connection.dart';
import 'package:xprs_core/src/services/station/ssh/ssh_server_io.dart';
import 'package:xprs_core/src/services/terminal/door_connection.dart';

/// Our client against our server, on loopback.
void main() {
  late Directory dir;
  late SshServer server;
  final sessions = <SshSession>[];
  final said = <String>[];

  setUpAll(() async {
    dir = await Directory.systemTemp.createTemp('xprs_sshc_');
    server = await SshServer.withKeyFile(
        SshDoor(
          guest: (user) => user == 'newcomer',
          password: (user, password, _, say) async {
            say('Looking for $user...');
            return password == '12345678'
                ? const SshPasswordVerdict(true)
                : const SshPasswordVerdict(false, 'Try again later.');
          },
          banner: 'XPRS test door',
          session: (s) {
            sessions.add(s);
            s.writeText('welcome ${s.user} by ${s.loggedInBy} '
                '${s.term} ${s.cols}x${s.rows}\r\n');
            s.resized.listen((_) => s.writeText('size ${s.cols}x${s.rows}\r\n'));
            s.input.listen((b) {
              final t = utf8.decode(b, allowMalformed: true);
              if (t.contains('big')) {
                s.writeText('${'x' * 3000000}\r\nend of big\r\n');
              } else if (t.contains('quit')) {
                s.close(3);
              } else {
                s.write(b);
              }
            });
          },
        ),
        '${dir.path}/host_key');
    await server.listen(0, address: InternetAddress.loopbackIPv4);
  });

  tearDownAll(() async {
    await server.close();
    await dir.delete(recursive: true);
  });

  Future<SshClient> connect(String user,
      {List<String?> passwords = const [],
      bool trust = true,
      int rekeyBytes = 1 << 30,
      Future<String?> Function()? login,
      Map<String, Future<bool> Function()> own = const {},
      List<String>? seen}) {
    final left = List.of(passwords);
    return SshClientIo.connect('127.0.0.1', server.port,
        user: user,
        cols: 100,
        rows: 30,
        term: 'xterm-256color',
        rekeyBytes: rekeyBytes,
        ask: SshClientAsk(
          hostKey: (pub, fp) async {
            seen?.add(fp);
            return trust;
          },
          password: (u, again) async => left.isEmpty ? null : left.removeAt(0),
          say: said.add,
          login: login,
          own: own,
        ));
  }

  /// Everything the station writes, as text; [until] completes on a marker.
  ({StringBuffer text, Future<void> Function(String) until}) reading(
      SshClient c) {
    final text = StringBuffer();
    final waits = <String, Completer<void>>{};
    c.output.listen((b) {
      text.write(utf8.decode(b, allowMalformed: true));
      for (final e in waits.entries.toList()) {
        if (text.toString().contains(e.key)) {
          waits.remove(e.key);
          e.value.complete();
        }
      }
    });
    Future<void> until(String marker) {
      if (text.toString().contains(marker)) return Future.value();
      return (waits[marker] = Completer<void>())
          .future
          .timeout(const Duration(seconds: 20));
    }

    return (text: text, until: until);
  }

  test('somebody who takes their time to accept the key of the station is not '
      'cut off', () async {
    final key = await Ed25519().newKeyPair();
    final pub = Uint8List.fromList((await key.extractPublicKey()).bytes);
    final seats = DoorSeats(
        (send, hangUp, peer, blame, held) => SshConnection(
            hostKey: key,
            hostPublic: pub,
            door: SshDoor(
                password: (_, p, __, ___) async => SshPasswordVerdict(p == 'x'),
                session: (s) => s.writeText('in')),
            send: send,
            hangUp: hangUp,
            peer: peer,
            blame: blame),
        handshake: const Duration(milliseconds: 200));
    late final SshClient c;
    final seat = seats.take('9.9.9.9', '9.9.9.9',
        send: (b) => c.feed(b), hangUp: () => c.lost())!;
    c = SshClient(
        user: 'x1abcd',
        send: seat.feed,
        hangUp: seat.lost,
        ask: SshClientAsk(
            hostKey: (_, __) => Future.delayed(
                const Duration(milliseconds: 900), () => true),
            password: (_, __) async => 'x',
            say: (_) {}));
    seat.start();
    c.start();
    await c.shellOpen.timeout(const Duration(seconds: 20));
    expect(seat.stage, DoorStage.inside);
    expect(seats.counts, isEmpty);
    c.leave();
  });

  test('a password logs in, the shell echoes, the exit status comes back',
      () async {
    said.clear();
    final seen = <String>[];
    final c = await connect('X1TEST', passwords: ['12345678'], seen: seen);
    final r = reading(c);
    await c.shellOpen;
    expect(c.loggedInBy, 'password');
    expect(seen, [server.fingerprint]);
    await r.until('welcome X1TEST by password xterm-256color 100x30');
    c.write(utf8.encode('hello'));
    await r.until('hello');
    c.resize(120, 40);
    await r.until('size 120x40');
    c.write(utf8.encode('quit'));
    final end = await c.done.timeout(const Duration(seconds: 20));
    expect(end.exitStatus, 3);
    expect(end.clean, isTrue);
    expect(said.join(), allOf(contains('XPRS test door'),
        contains('Looking for X1TEST...')));
  });

  test('the name is asked once the station proved its key', () async {
    final order = <String>[];
    final seen = <String>[];
    final c = await connect('newcomer',
        passwords: ['12345678'], seen: seen, login: () async {
      order.add('login after ${seen.length} key');
      return 'X1LOCAL';
    });
    final r = reading(c);
    await c.shellOpen;
    expect(order, ['login after 1 key']);
    expect(c.user, 'X1LOCAL');
    expect(c.loggedInBy, 'password');
    await r.until('welcome X1LOCAL by password');
    c.leave();
    await c.done.timeout(const Duration(seconds: 20));
    // No answer: the name the client was made with.
    final d = await connect('newcomer', login: () async => null);
    await d.shellOpen;
    expect(d.user, 'newcomer');
    expect(d.loggedInBy, 'none');
    d.leave();
    await d.done.timeout(const Duration(seconds: 20));
  });

  test('a newcomer is asked nothing', () async {
    final c = await connect('newcomer');
    final r = reading(c);
    await c.shellOpen;
    expect(c.loggedInBy, 'none');
    await r.until('welcome newcomer by guest');
    c.leave();
    final end = await c.done.timeout(const Duration(seconds: 20));
    expect(end.exitStatus, isNull);
  });

  test('a wrong password is asked again, and giving up ends it', () async {
    said.clear();
    final c = await connect('X1TEST', passwords: ['00000000', null]);
    final end = await c.done.timeout(const Duration(seconds: 20));
    expect(end.exitStatus, isNull);
    expect(end.why, 'not logged in');
    expect(said.join(), contains('Try again later.'));
    await expectLater(c.shellOpen, throwsStateError);
  });

  test('the second try may be the right one', () async {
    final c = await connect('X1TEST', passwords: ['00000000', '12345678']);
    await c.shellOpen;
    c.leave();
    await c.done;
  });

  test('a station whose key is refused is told nothing', () async {
    final before = sessions.length;
    final c = await connect('X1TEST', passwords: ['12345678'], trust: false);
    final end = await c.done.timeout(const Duration(seconds: 20));
    expect(end.why, 'the key of the station was refused');
    expect(sessions.length, before);
  });

  test('three megabytes cross the window whole', () async {
    final c = await connect('X1TEST', passwords: ['12345678']);
    final r = reading(c);
    await c.shellOpen;
    c.write(utf8.encode('big'));
    await r.until('end of big');
    expect(r.text.length, greaterThan(3000000));
    c.leave();
    await c.done;
  });

  test('new keys are exchanged in the middle and nothing is lost', () async {
    final c = await connect('X1TEST',
        passwords: ['12345678'], rekeyBytes: 200 * 1024);
    final r = reading(c);
    await c.shellOpen;
    c.write(utf8.encode('big'));
    await r.until('end of big');
    // One unbroken run: not a byte lost or doubled across the new keys.
    expect(RegExp(r'[^x]x{3000000}[^x]').hasMatch(r.text.toString()), isTrue);
    c.write(utf8.encode('after'));
    await r.until('after');
    c.write(utf8.encode('quit'));
    expect((await c.done.timeout(const Duration(seconds: 20))).exitStatus, 3);
  });

  test('new keys asked for again and again end the connection', () async {
    final c = await connect('X1TEST', passwords: ['12345678'], rekeyBytes: 300);
    reading(c);
    await c.shellOpen;
    var ended = false;
    unawaited(c.done.then((_) => ended = true));
    for (var i = 0; i < 60 && !ended; i++) {
      c.write(utf8.encode('word $i ' * 40));
      await Future<void>.delayed(const Duration(milliseconds: 40));
    }
    final end = await c.done.timeout(const Duration(seconds: 20));
    expect(end.why, contains('too many key exchanges'));
  });

  group('what the program shows itself:', () {
    test('the station asks for it, and what it writes meanwhile comes after', () async {
      var shows = 0;
      final back = Completer<bool>();
      final c = await connect('newcomer', own: {
        'torrents': () {
          shows++;
          return back.future;
        }
      });
      final text = StringBuffer();
      final sub = c.output.listen((b) => text.write(utf8.decode(b, allowMalformed: true)));
      await c.shellOpen;
      final s = sessions.last;
      expect(s.own, {'torrents'});
      expect(await s.shown('chat'), isFalse, reason: 'it did not say that it has that');
      sub.pause();
      final shown = s.shown('torrents');
      expect(await s.shown('torrents'), isFalse, reason: 'one at a time');
      // More than a window: the station keeps the rest until somebody reads.
      s.writeText('${'#' * 3000000}end');
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(shows, 1);
      expect(text.toString(), isNot(contains('#')));
      sub.resume();
      back.complete(true);
      expect(await shown, isTrue);
      for (var i = 0; i < 400 && !'$text'.endsWith('end'); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect('#'.allMatches('$text').length, 3000000);
      // And again, where it cannot be shown.
      final no = s.shown('torrents');
      expect(await no, isTrue);
      expect(shows, 2);
      c.leave();
      await c.done;
    });

    test('it fails, or the line ends: the station is not left waiting', () async {
      final c = await connect('newcomer', own: {
        'torrents': () async => throw StateError('no'),
        'later': () => Completer<bool>().future,
      });
      c.output.listen((_) {});
      await c.shellOpen;
      final s = sessions.last;
      expect(s.own, {'torrents', 'later'});
      expect(await s.shown('torrents'), isFalse);
      final never = s.shown('later');
      c.leave();
      expect(await never.timeout(const Duration(seconds: 10)), isFalse);
    });

    test('a program that shows nothing itself is asked nothing', () async {
      final c = await connect('newcomer');
      c.output.listen((_) {});
      await c.shellOpen;
      expect(sessions.last.own, isEmpty);
      expect(await sessions.last.shown('torrents'), isFalse);
      c.leave();
      await c.done;
    });
  });

  test('a station that goes away ends the connection', () async {
    final c = await connect('X1TEST', passwords: ['12345678']);
    await c.shellOpen;
    sessions.last.close(0);
    final end = await c.done.timeout(const Duration(seconds: 20));
    expect(end.exitStatus, 0);
  });

  test('a door that is not SSH is refused', () async {
    final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    s.listen((c) {
      c.add(Uint8List.fromList(utf8.encode('SSH-1.5-old\r\n')));
    });
    final c = await SshClientIo.connect('127.0.0.1', s.port,
        user: 'X1TEST',
        ask: SshClientAsk(
            hostKey: (_, _) async => true,
            password: (_, _) async => null,
            say: (_) {}));
    final end = await c.done.timeout(const Duration(seconds: 20));
    expect(end.why, 'SSH 2 only');
    await s.close();
  });

  test('a station that closes while the password is typed is heard at once',
      () async {
    final asked = Completer<void>();
    late final SshClient c;
    final seat = server.seats.take('test', 'test',
        send: (b) => c.feed(b), hangUp: () {})!;
    c = SshClient(
        user: 'x1abcd',
        send: seat.feed,
        hangUp: () {},
        ask: SshClientAsk(
          hostKey: (_, __) async => true,
          password: (_, __) {
            asked.complete();
            return Completer<String?>().future; // still typing
          },
          say: (_) {},
        ));
    seat.start();
    c.start();
    await asked.future;
    seat.sendAway('Login took too long.');
    final end = await c.done.timeout(const Duration(seconds: 5));
    expect(end.why, 'Login took too long.');
  });
}
