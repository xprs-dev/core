@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/station/ssh/ssh_client.dart';
import 'package:xprs_core/src/services/station/ssh/ssh_client_io.dart';
import 'package:xprs_core/src/services/station/ssh/ssh_connection.dart';
import 'package:xprs_core/src/services/station/ssh/ssh_server_io.dart';
import 'package:xprs_core/src/services/terminal/client/xprs_rns_line_io.dart';
import 'package:xprs_core/src/services/terminal/terminal_rns.dart';

/// The `xprs` command over Reticulum against the terminal door: a hub with
/// `/rns` on loopback, the SSH server behind it, no port of its own.
void main() {
  late Directory dir;
  late SshServer door;
  late HttpServer http;
  late RnsRequestServer station;
  late RnsIdentity id;
  late Uri hub;
  var open = true;
  Object? prove;
  final peers = <String>[];

  setUpAll(() async {
    dir = await Directory.systemTemp.createTemp('xprs_rnst_');
    door = await SshServer.withKeyFile(
        SshDoor(
          password: (user, password, peer, _) async {
            peers.add(peer);
            return SshPasswordVerdict(password == '12345678');
          },
          session: (s) {
            s.writeText('welcome ${s.user} ${s.cols}x${s.rows}\r\n');
            s.resized.listen((_) => s.writeText('size ${s.cols}x${s.rows}\r\n'));
            s.input.listen((b) {
              final t = utf8.decode(b, allowMalformed: true);
              if (t.contains('big')) {
                s.writeText('${'x' * 1000000}\r\nend of big\r\n');
              } else if (t.contains('quit')) {
                s.writeText('bye\r\n');
                s.close(3);
              } else {
                s.write(b);
              }
            });
          },
        ),
        '${dir.path}/host_key');
    id = await RnsIdentity.generate();
    WebSocket? ws;
    station = RnsRequestServer(
        identity: id,
        destHash: RnsDestination.hash(id, 'xprs', const ['wapp']),
        send: (raw) => ws?.add(raw));
    station
      ..register('/xprs/prove', (d, l) async => prove)
      ..register(
          TerminalRns.path,
          TerminalRns(
                  seats: () => open ? door.seats : null,
                  channelOf: station.channelOf,
                  closeLink: station.closeLink)
              .answer);
    http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    hub = Uri.parse('ws://127.0.0.1:${http.port}/rns');
    http.listen((q) async {
      final s = ws = await WebSocketTransformer.upgrade(q);
      s.listen((m) async {
        if (m is List<int>) {
          await station.handlePacket(RnsPacket.parse(Uint8List.fromList(m))!);
          return;
        }
        final j = jsonDecode('$m') as Map;
        if (j['op'] == 'hello') {
          s.add(jsonEncode({'op': 'gateway', 'station': 'X3TEST'}));
        } else {
          final known = j['call'] == 'X3TEST';
          s.add(jsonEncode({
            'op': 'resolved',
            'call': j['call'],
            'rns': known
                ? id
                    .getPublicKey()
                    .map((b) => b.toRadixString(16).padLeft(2, '0'))
                    .join()
                : null,
          }));
          s.add((await RnsAnnounceBuilder.build(id, 'xprs', const ['wapp']))
              .pack());
        }
      });
    });
  });

  tearDownAll(() async {
    await http.close(force: true);
    await door.close();
    await dir.delete(recursive: true);
  });

  setUp(() => open = true);

  Future<(SshClient, Future<void> Function(String), StringBuffer)> login(
      {String password = '12345678'}) async {
    final text = StringBuffer();
    final waits = <String, Completer<void>>{};
    var asked = false;
    final c = SshClientIo.start(await XprsRnsLine.open(hub),
        user: 'X1ABCD',
        cols: 100,
        rows: 30,
        ask: SshClientAsk(
          hostKey: (_, fp) async => fp == door.fingerprint,
          password: (_, __) async {
            if (asked) return null;
            asked = true;
            return password;
          },
          say: (_) {},
        ));
    c.output.listen((b) {
      text.write(utf8.decode(b, allowMalformed: true));
      waits.removeWhere((k, w) {
        if (!text.toString().contains(k)) return false;
        w.complete();
        return true;
      });
    });
    Future<void> until(String k) => text.toString().contains(k)
        ? Future.value()
        : (waits[k] = Completer<void>())
            .future
            // The megabyte alone takes 28 s on n5.
            .timeout(const Duration(seconds: 120));
    return (c, until, text);
  }

  test('a session: the same door, a megabyte, a resize, the exit status',
      () async {
    final (c, until, text) = await login();
    await c.shellOpen;
    await until('welcome X1ABCD 100x30');
    expect(peers.last, TerminalRns.place);
    c.resize(80, 24);
    await until('size 80x24');
    c.write(utf8.encode('big'));
    await until('end of big');
    expect('x'.allMatches(text.toString()).length, greaterThanOrEqualTo(1000000));
    c.write(utf8.encode('quit'));
    final end = await c.done.timeout(const Duration(seconds: 10));
    expect(end.exitStatus, 3);
    expect(text.toString(), contains('bye'));
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(door.seats.taken, 0);
    expect(station.openLinks, 0);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('a wrong password is refused as on the port', () async {
    final (c, _, __) = await login(password: 'wrong');
    expect((await c.done.timeout(const Duration(seconds: 10))).clean, isFalse);
  });

  test('the person leaves: the seat is free at once', () async {
    final (c, until, _) = await login();
    await until('welcome');
    expect(door.seats.taken, 1);
    c.leave();
    await c.done;
    for (var i = 0; i < 40 && door.seats.taken > 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(door.seats.taken, 0);
  });

  Matcher fault(String words) => throwsA(isA<XprsRnsFault>()
      .having((f) => f.why, 'why', contains(words)));

  test('why there is no line is said', () async {
    open = false;
    await expectLater(XprsRnsLine.open(hub), fault('no terminal'));
    await expectLater(
        XprsRnsLine.open(hub, call: 'X3GONE'), fault('does not know where'));
    await expectLater(XprsRnsLine.open(Uri.parse('ws://127.0.0.1:1/rns')),
        fault('does not answer over Reticulum'));
  });

  test('a station named by its callsign proves it, or nothing is sent',
      () async {
    prove = {'identity': 't:identity f:X3EVIL', 'session': 't:session f:X3EVIL'};
    final before = peers.length;
    await expectLater(
        XprsRnsLine.open(hub, call: 'X3TEST'), fault('did not prove itself'));
    expect(peers.length, before);
    expect(door.seats.taken, 0);
  });
}
