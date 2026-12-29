@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/terminal/client/xprs_command.dart';
import 'package:xprs_core/src/services/terminal/client/xprs_rns_line_io.dart';
import 'package:xprs_core/src/services/terminal/client/xprs_self_update_io.dart';
import 'package:xprs_core/src/services/updates/app_release_signed.dart';
import 'package:xprs_core/src/services/xprs/xprs_folder.dart';

final _pair = NostrCrypto.generateKeyPair();
final _key = BigInt.parse(_pair.privateKeyHex, radix: 16);
final _pub = NostrCrypto.derivePublicKey(_pair.privateKeyHex);
final _other =
    BigInt.parse(NostrCrypto.generateKeyPair().privateKeyHex, radix: 16);

String _signed(String name, String sha, int size, {BigInt? key}) =>
    xprsDescribeMember(
            self: kAppReleasePublisher,
            entry: XprsFolderEntry(shaHex: sha, size: size, name: name),
            ts: '20261228T100000Z',
            key: key ?? _key,
            tag: kAppUpdateTag)!
        .encode();
String _termux(String v, {int size = 100, BigInt? key}) =>
    _signed('xprs-$v-termux-arm64.deb', 'ab' * 32, size, key: key);

/// The update of the `xprs` command against a hub with `/rns` on loopback.
void main() {
  test('only a newer package the publisher signed is taken', () {
    final pub = Uint8List.fromList(HEX.decode(_pub));
    String? pick(List<String> w, [String now = '1.17.33-4']) =>
        XprsUpdate.pick(w, now, pub)?.version;
    expect(pick([_termux('1.17.34'), _termux('1.18.0'), _termux('1.17.35')]),
        '1.18.0');
    expect(pick([_termux('1.17.34', key: _other)]), isNull);
    expect(pick([_termux('1.17.34').replaceFirst('size:100', 'size:101')]), isNull);
    expect(pick([_termux('1.17.32')]), isNull);
    expect(pick([_termux('1.17.33')]), isNull, reason: 'a rebuild stays');
    expect(pick([_termux('1.17.34')], '1.17.34'), isNull);
    expect(pick([_termux('1.17.34', size: 40 << 20)]), isNull);
    expect(
        pick([_signed('xprs-1.17.34-android-arm64-v8a.apk', 'ab' * 32, 100)]),
        isNull);
  });

  test('the words after xprs', () {
    expect(XprsCommandLine.parse(['--update']).update, isTrue);
    expect(XprsCommandLine.parse(['--auto-update', 'off']).autoUpdate, isFalse);
    expect(XprsCommandLine.parse(['--auto-update', 'on']).autoUpdate, isTrue);
    expect(XprsCommandLine.parse(['--auto-update']).error, isNotEmpty);
  });

  group('from an archive', () {
    late Directory dir;
    late HttpServer http;
    late RnsRequestServer station;
    late Uri hub;
    late List<String> wires;
    late Uint8List deb, served;
    late List<int> asked; // the offsets asked for
    late int breakAt; // no answer from this offset on
    var looks = 0;
    var nowMs = 1000000000000;
    final installed = <Uint8List>[];
    String? refuse;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('xprs_upd_');
      final rnd = Random(7);
      deb = served = Uint8List.fromList(
          [for (var i = 0; i < 700000; i++) rnd.nextInt(256)]);
      final sha = '${crypto.sha256.convert(deb)}';
      wires = [
        _signed('xprs-1.17.34-linux-x64.tar.gz', 'cd' * 32, 5000),
        _signed('xprs-1.17.34-termux-arm64.deb', sha, deb.length),
      ];
      asked = [];
      breakAt = 1 << 40;
      looks = 0;
      installed.clear();
      refuse = null;
      final id = await RnsIdentity.generate();
      WebSocket? ws;
      station = RnsRequestServer(
          identity: id,
          destHash: RnsDestination.hash(id, 'xprs', const ['wapp']),
          send: (raw) {
            try {
              ws?.add(raw);
            } on StateError {
              // Closed by the test: the line is broken.
            }
          })
        ..register('/xprs/api', (d, _) async {
          final q = d as Map;
          if (q['p'] == '/api/xprs/history') {
            looks++;
            final first = (q['q'] as Map)['until'] == null;
            return {
              's': 200,
              't': 'application/json',
              'b': utf8.encode(jsonEncode({
                'ok': true,
                'rows': [
                  if (first)
                    for (final w in wires) {'wire': w, 'ts': 1700000000}
                ]
              }))
            };
          }
          expect(q['p'], '/api/xprs/file/${xprsFileRefOf(sha, 'deb')}');
          final at = int.parse(RegExp(r'bytes=(\d+)')
              .firstMatch('${(q['h'] as Map)['Range']}')![1]!);
          asked.add(at);
          if (at >= breakAt) {
            await ws?.close();
            return null;
          }
          final to = min(at + 128 * 1024, served.length);
          return {
            's': 206,
            't': 'application/octet-stream',
            'b': Uint8List.sublistView(served, at, to),
            'h': {'Content-Range': 'bytes $at-${to - 1}/${served.length}'}
          };
        });
      http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      hub = Uri.parse('ws://127.0.0.1:${http.port}/rns');
      final key = id
          .getPublicKey()
          .map((b) => b.toRadixString(16).padLeft(2, '0'))
          .join();
      http.listen((r) async {
        final s = ws = await WebSocketTransformer.upgrade(r);
        s.listen((m) async {
          if (m is List<int>) {
            await station.handlePacket(RnsPacket.parse(Uint8List.fromList(m))!);
            return;
          }
          final j = jsonDecode('$m') as Map;
          if (j['op'] == 'hello') {
            s.add(jsonEncode({'op': 'gateway', 'station': 'X3TEST'}));
          } else {
            s.add(jsonEncode({'op': 'resolved', 'call': j['call'], 'rns': key}));
            s.add((await RnsAnnounceBuilder.build(id, 'xprs', const ['wapp']))
                .pack());
          }
        });
      });
    });
    tearDown(() async {
      await http.close(force: true);
      await dir.delete(recursive: true);
    });

    XprsSelfUpdate update({String version = '1.17.33-4'}) => XprsSelfUpdate(
        version: version,
        dir: dir.path,
        hub: hub,
        publisherKeyHex: _pub,
        nowMs: () => nowMs,
        install: (path) async {
          if (refuse != null) return refuse;
          installed.add(await File(path).readAsBytes());
          return null;
        });
    List<String> left() =>
        [for (final f in dir.listSync()) f.uri.pathSegments.last]..sort();

    test('is fetched whole, installed once, and leaves nothing behind',
        () async {
      final u = update(), said = <String>[];
      expect((await u.now(doing: said.add))?.version, '1.17.34');
      expect(said.last, 'Downloading XPRS 1.17.34, 100%');
      final r = await u.finish();
      expect(r?.ok, isTrue);
      expect(r?.say, 'XPRS 1.17.34 is installed. It starts next time.');
      expect(installed.single, deb);
      expect(await u.finish(), isNull);
      expect(left(), ['update.json']);
      expect(await update(version: '1.17.34').now(), isNull);
    });

    test('by itself: once a day, and never when it is off', () async {
      await update().inBackground();
      expect(looks, 1);
      nowMs += 3600 * 1000;
      await update().inBackground();
      expect(looks, 1);
      expect((await update().finish())?.ok, isTrue);
      nowMs += 24 * 3600 * 1000;
      await update().setAuto(false);
      await update().inBackground();
      expect(looks, 1);
      await update().setAuto(true);
      await update().inBackground();
      expect(looks, 2);
    });

    test('a broken line: nothing is installed, the next try goes on', () async {
      breakAt = 3 * 128 * 1024;
      await update().inBackground();
      expect(await update().finish(), isNull);
      expect(asked, [0, 131072, 262144, 393216]);
      asked.clear();
      breakAt = 1 << 40;
      await update().inBackground();
      expect(asked.first, 393216);
      expect((await update().finish())?.ok, isTrue);
      expect(installed.single, deb);
    }, timeout: const Timeout(Duration(seconds: 60)));

    test('other bytes than the signed ones are never installed', () async {
      served = Uint8List.fromList(deb)..[500000] ^= 1;
      await expectLater(
          update().now(),
          throwsA(isA<XprsRnsFault>()
              .having((f) => f.why, 'why', contains('complete'))));
      expect(await update().finish(), isNull);
      expect(installed, isEmpty);
      expect(left(), ['update.json']);
    });

    test('changed on the disk after it came: not installed', () async {
      await update().now();
      final f = File('${dir.path}/update.deb');
      await f.writeAsBytes((await f.readAsBytes())..[3] ^= 1);
      expect(await update().finish(), isNull);
      expect(installed, isEmpty);
    });

    test('an installer that refuses is quoted', () async {
      refuse = 'the lock is taken';
      await update().now();
      final r = await update().finish();
      expect(r?.ok, isFalse);
      expect(r?.say, contains('the lock is taken'));
    });

    test('no hub: quiet by itself, a reason when asked', () async {
      await http.close(force: true);
      await update().inBackground();
      await expectLater(update().now(), throwsA(isA<XprsRnsFault>()));
    });
  });
}
