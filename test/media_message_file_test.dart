// A file a message carries without naming it (size: and name:, the network
// it came from still holding it): the index keeps what the message said,
// the file server asks the connector that brought it, the one door fetches
// it on a tap, and its t:file r: describes it (XPRS.md 7.7.7).
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart' show MediaArchive, MediaRef;
import 'package:test/test.dart';
import 'package:xprs_core/src/services/media/media_fetch.dart';
import 'package:xprs_core/src/services/media/media_ref_index.dart';
import 'package:xprs_core/src/services/xprs/xprs_files.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_ingest.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

void main() {
  late Directory dir;
  const sha = 'qL0gqL0gqL0gqL0gqL0gqL0gqL0gqL0gqL0gqL0gqL0';

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('msg_file_');
    MediaRefIndex.instance.init('${dir.path}/refs.zx');
  });
  tearDown(() async {
    MediaRefIndex.instance.close();
    await dir.delete(recursive: true);
  });

  XprsPacket pk(Map<String, String?> m) => XprsPacket.of(m);

  test('the index keeps a message\'s undescribed file, then its description',
      () {
    MediaRefIndex.instance.note(
        pk({
          't': 'message', 'f': 'TG42', 'd': 'X1TEST',
          'ts': '2026-12-15_03:04:05', 'size': '41943040', 'name': 'film.mkv',
        }),
        msgId: 'a1b2c3');
    var at = MediaFetch.instance.attachmentOf('a1b2c3')!;
    expect(at.size, 41943040);
    expect(at.name, 'film.mkv');
    expect(at.file, isNull);
    // A message with nothing of the kind has none.
    MediaRefIndex.instance.note(
        pk({'t': 'message', 'f': 'TG42', 'd': 'X1TEST', 'ts': '2026-12-15_03:04:06', 'm': 'hi'}),
        msgId: 'd4e5f6');
    expect(MediaFetch.instance.attachmentOf('d4e5f6'), isNull);
    // Its t:file r: names it.
    MediaRefIndex.instance.note(
        pk({
          't': 'file', 'f': 'TG42', 'd': 'X1TEST', 'ts': '2026-12-15_03:04:05',
          'r': 'a1b2c3', 'file': '$sha.mkv', 'size': '41943040', 'name': 'film.mkv',
        }),
        msgId: 'ffff00');
    at = MediaFetch.instance.attachmentOf('a1b2c3')!;
    expect(at.file?.token, 'file:$sha.mkv');
  });

  test('a tap asks the connector that brought the message, once', () async {
    MediaRefIndex.instance.note(
        pk({
          't': 'message', 'f': 'TG42', 'd': 'X1TEST',
          'ts': '2026-12-15_03:04:05', 'size': '4', 'name': 'a.mkv',
        }),
        msgId: 'a1b2c4');
    var asked = 0;
    XprsMessageFile? connector(String mid) => mid != 'a1b2c4'
        ? null
        : (onBytes) async {
            asked++;
            onBytes(2, 4);
            expect(MediaFetch.instance.progress('a1b2c4').received, 2);
            return 'file:$sha.mkv';
          };
    XprsFileServer.instance.addMessageResolver(connector);
    addTearDown(() => XprsFileServer.instance.removeMessageResolver(connector));

    expect(await MediaFetch.instance.wantOfMessage('a1b2c4'), isNull,
        reason: 'nobody tapped');
    expect(asked, 0);
    final first = MediaFetch.instance.wantOfMessage('a1b2c4', userTapped: true);
    final again = MediaFetch.instance.wantOfMessage('a1b2c4', userTapped: true);
    expect((await first)?.token, 'file:$sha.mkv');
    expect((await again)?.token, 'file:$sha.mkv');
    expect(asked, 1);
    expect(MediaFetch.instance.progress('a1b2c4').state, MediaState.ready);
    // A message no connector brought: nothing to ask.
    expect(await MediaFetch.instance.wantOfMessage('000000', userTapped: true),
        isNull);
  });

  test('a message off the internet says its file as one off the air does',
      () {
    final p = pk({
      't': 'message', 'f': 'TG42', 'd': 'X1TEST',
      'ts': '2026-12-15_03:04:07', 'size': '41943040', 'name': 'film.mkv',
    });
    XprsIngest.reticulum('TG42', Uint8List.fromList(utf8.encode(p.encode())),
        bearer: 'telegram');
    expect(MediaFetch.instance.attachmentOf(xprsIdentifier(p))?.size, 41943040);
  });

  test('the files a network\'s messages carry and are not named yet, listed',
      () {
    for (final (mid, from) in [('aa0001', 'TG42'), ('aa0002', 'X1ABCD')]) {
      MediaRefIndex.instance.note(
          pk({
            't': 'message', 'f': from, 'd': 'X1TEST',
            'ts': '2026-12-15_03:04:05', 'size': '9', 'name': 'x.zip',
          }),
          msgId: mid);
    }
    var l = MediaRefIndex.instance.undescribed(fromPrefix: 'TG');
    expect([for (final m in l) m.msg], ['aa0001']);
    expect(l.single.file, isNull);
    MediaRefIndex.instance.note(
        pk({
          't': 'file', 'f': 'TG42', 'd': 'X1TEST', 'ts': '2026-12-15_03:04:05',
          'r': 'aa0001', 'file': '$sha.zip', 'size': '9',
        }),
        msgId: 'ffff01');
    l = MediaRefIndex.instance.undescribed(fromPrefix: 'TG');
    expect(l.single.file?.token, 'file:$sha.zip');
  });

  test('a file missing here is fetched again by its connector on a tap only',
      () async {
    MediaFetch.instance.archive = () => MediaArchive.forDirectory(dir.path);
    addTearDown(() => MediaFetch.instance.archive = null);
    MediaRefIndex.instance.note(
        pk({
          't': 'message', 'f': 'TG42', 'd': 'X1TEST',
          'ts': '2026-12-15_03:04:05', 'file': '$sha.txt', 'size': '5',
        }),
        msgId: 'aa0003');
    var asked = 0;
    XprsMessageFile? connector(String mid) =>
        mid != 'aa0003' ? null : (onBytes) async {
          asked++;
          return 'file:$sha.txt';
        };
    XprsFileServer.instance.addMessageResolver(connector);
    addTearDown(() => XprsFileServer.instance.removeMessageResolver(connector));
    final ref = MediaRef.parse('file:$sha.txt')!;
    expect(MediaFetch.instance.fromConnector(sha), isTrue);
    expect(MediaFetch.instance.fromConnector('x' * 43), isFalse);
    unawaited(MediaFetch.instance.want(ref));
    await Future<void>.delayed(Duration.zero);
    expect(asked, 0, reason: 'nobody tapped: offered, not fetched');
    unawaited(MediaFetch.instance.want(ref, userTapped: true));
    await Future<void>.delayed(Duration.zero);
    expect(asked, 1);
  });
}
