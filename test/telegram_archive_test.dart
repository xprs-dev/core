// The Telegram archive on its own: files kept once by SHA-256, streamed in
// pieces, read back through the media store; messages as rows.
@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:reticulum/reticulum.dart' show MediaArchive;
import 'package:test/test.dart';
import 'package:xprs_core/src/services/bridges/telegram/telegram_archive.dart';
import 'package:zx/zx.dart' show ZxArchive, generateSecretKey;

/// A source handing [bytes] over in [chunk]-sized parts, as Telegram does.
Future<bool> Function(Future<bool> Function(Uint8List) onPart) parts(
        Uint8List bytes, {int chunk = 512 * 1024}) =>
    (onPart) async {
      for (var i = 0; i < bytes.length; i += chunk) {
        final end = i + chunk < bytes.length ? i + chunk : bytes.length;
        if (!await onPart(Uint8List.sublistView(bytes, i, end))) return false;
      }
      return true;
    };

Uint8List noise(int n, int seed) {
  final b = Uint8List(n);
  var x = seed;
  for (var i = 0; i < n; i++) {
    x = (x * 1103515245 + 12345) & 0x7fffffff;
    b[i] = x >> 16;
  }
  return b;
}

void main() {
  late Directory dir;
  late TelegramArchive a;
  final key = TelegramArchive.hexOf(generateSecretKey());

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('tg_archive_');
    a = await TelegramArchive.open('${dir.path}/Telegram.zx',
        secret: 'ab' * 32, signKey: key);
  });
  tearDown(() async {
    MediaArchive.holders.remove(a);
    await a.close();
    await dir.delete(recursive: true);
  });

  test('a compaction does not compress the pictures again', () async {
    // zx's strongest compressor took ten seconds of CPU a megabyte here, on
    // a desktop: a phone had a core busy for hours (performance.md 8.47).
    final film = noise(4 << 20, 11);
    await a.keep(
        tg: 'document.9', ext: 'mp4', name: 'film.mp4', mime: 'video/mp4',
        path: 'Hams/film.mp4', source: parts(film));
    final sw = Stopwatch()..start();
    await a.clear(messages: true); // compacts; the file stays
    expect(sw.elapsed, lessThan(const Duration(seconds: 5)));
    final sha = base64Url.encode(crypto.sha256.convert(film).bytes).replaceAll('=', '');
    expect(a.readRange(sha, 0, film.length), film);
  });

  test('a file streams in, is kept once by its hash, and reads back', () async {
    final film = noise(1300 * 1024 + 17, 7); // six pieces, the last short
    final t = await a.keep(
        tg: 'document.1', ext: 'mp4', name: 'film.mp4', mime: 'video/mp4',
        path: 'Hams/2026-12-15-film.mp4', caption: 'our trip',
        tags: ['Hams', 'Ann'], source: parts(film));
    final sha = base64Url.encode(crypto.sha256.convert(film).bytes).replaceAll('=', '');
    expect(t, 'file:$sha.mp4');
    expect(a.sizeOf(sha), film.length);
    expect(a.readRange(sha, 0, film.length), film);
    expect(a.readRange(sha, 262144 - 3, 10), film.sublist(262141, 262151));

    // Forwarded to another group: the same Telegram file, nothing fetched.
    var asked = false;
    final again = await a.keep(
        tg: 'document.1', ext: 'mp4', name: 'film.mp4', mime: 'video/mp4',
        path: 'Other/2026-12-16-film.mp4',
        source: (_) async => asked = true);
    expect(again, t);
    expect(asked, isFalse);

    // The same bytes uploaded again (another Telegram id): stored once.
    final copy = await a.keep(
        tg: 'document.2', ext: 'mp4', name: 'copy.mp4', mime: 'video/mp4',
        path: 'Other/2026-12-16-copy.mp4', source: parts(film, chunk: 100000));
    expect(copy, t);
    expect(a.tokenOfTelegram('document.2'), t);

    // Opened again: known at once, and what is not here is answered no.
    await a.close();
    a = await TelegramArchive.open('${dir.path}/Telegram.zx',
        secret: 'ab' * 32, signKey: key);
    expect(a.sizeOf(sha), film.length);
    expect(a.metaOf(sha)!.ext, 'mp4');
    final other = sha.split('').reversed.join();
    expect((a.sizeOf(other), a.metaOf(other), a.readRange(other, 0, 10)),
        (null, null, null));
  });

  test('a file that does not come whole is not kept', () async {
    final t = await a.keep(
        tg: 'photo.9', ext: 'jpg', name: '', mime: 'image/jpeg', path: 'x/p.jpg',
        source: (onPart) async {
          await onPart(Uint8List(1000));
          return false;
        });
    expect(t, isNull);
    expect(a.tokenOfTelegram('photo.9'), isNull);
  });

  test('a chat picture opens from it through the media store', () async {
    final jpg = noise(90000, 3);
    final t = (await a.keep(
        tg: 'photo.5', ext: 'jpg', name: '', mime: 'image/jpeg',
        path: 'Hams/p.jpg', source: parts(jpg)))!;
    final sha = t.substring(5, 5 + 43);
    final store = MediaArchive.forDirectory('${dir.path}/media');
    expect(store.has(sha), isFalse);
    MediaArchive.holders.add(a);
    expect(store.has(sha), isTrue);
    expect(store.sizeOf(sha), jpg.length);
    expect(store.get(t), jpg);
    expect(store.readRange(sha, 10, 5), jpg.sublist(10, 15));
    // The screens decide from its description that it is here.
    expect(store.getMeta(sha)?.ext, 'jpg');
    expect(store.getMeta(sha)?.size, jpg.length);
  });

  test('a kept file is announced as arrived to the media store', () async {
    final store = MediaArchive.forDirectory('${dir.path}/media2');
    final heard = <String>[];
    store.onPut = (sha, size, ext) => heard.add('$sha.$ext:$size');
    addTearDown(() => store.onPut = null);
    final pic = noise(3000, 5);
    final t = (await a.keep(
        tg: 'photo.8', ext: 'png', name: '', mime: 'image/png',
        path: 'Hams/r.png', source: parts(pic)))!;
    expect(heard, ['${t.substring(5)}:3000']);
  });

  test('messages are rows that name their file by hash', () async {
    final pic = noise(5000, 11);
    final t = (await a.keep(
        tg: 'photo.6', ext: 'jpg', name: '', mime: 'image/jpeg',
        path: 'Hams/q.jpg', source: parts(pic)))!;
    final sha = t.substring(5, 5 + 43);
    a.noteChat('ch1', 'group', 'Hams');
    a.notePerson('u2', 'Ann');
    for (final (chat, id) in [('ch1', 10), ('ch3', 4)]) {
      a.noteMessage(TelegramArchivedMessage(
          chat: chat, id: id, date: DateTime.utc(2026, 12, 15),
          author: 'u2', authorName: 'Ann', text: 'look', fileSha: sha));
    }
    await a.flush();
    expect(a.messagesWith(sha), 2, reason: 'one file, two messages');
    final m = a.messagesOf('ch1');
    expect(m.single['text'], 'look');
    expect(m.single['author_name'], 'Ann');
  });

  test('it is a collection: the descriptor is an entry of the archive', () async {
    await a.close();
    final z = await ZxArchive.open(a.path, password: 'ab' * 32);
    final d = jsonDecode(utf8.decode(await z.readBytes('.collection.json')));
    expect(d['format'], 'xprs-collection/1');
    expect(d['name'], 'Telegram');
    await z.close();
    a = await TelegramArchive.open(a.path, secret: 'ab' * 32, signKey: key);
  });

  test('a message is found by its identifier', () async {
    a.noteMessage(TelegramArchivedMessage(
        chat: 'ch1', id: 20, date: DateTime.utc(2026, 12, 15), mid: 'a1b2c3'));
    await a.flush();
    expect(a.messageOf('a1b2c3'), ('ch1', 20));
    expect(a.messageOf('ffffff'), isNull);
  });

  test('a conversation reads back as it was said, by topic, newest first',
      () async {
    final day = DateTime.utc(2026, 12, 15);
    for (final (id, topic, out) in [
      (1, null, false), (2, 1, true), (3, 2, false), (4, 2, false),
    ]) {
      a.noteMessage(TelegramArchivedMessage(
          chat: 'ch1', id: id, topic: topic, out: out,
          date: day.add(Duration(minutes: id)), wire: 'wire$id'));
    }
    a.noteMessage(TelegramArchivedMessage(chat: 'u5', id: 9, date: day));
    await a.flush();
    expect(await a.saidOf('ch1', 2), [(4, 'wire4', false), (3, 'wire3', false)]);
    expect(await a.saidOf('ch1', 1), [(2, 'wire2', true), (1, 'wire1', false)],
        reason: 'General holds the messages with no topic too');
    expect((await a.saidOf('ch1', null, max: 2)).map((e) => e.$1), [4, 3]);
    expect(await a.saidOf('u5', null), isEmpty, reason: 'no packet kept for it');
  });

  test('it says what it holds, and deletes by what was asked, keeping '
      'the rest', () async {
    Future<String> file(String tg, int n) async => (await a.keep(
        tg: tg, ext: 'bin', name: '', mime: 'application/octet-stream',
        path: 'Hams/$tg', source: parts(noise(n, n))))!;
    final small = await file('document.1', 3000);
    final big = await file('document.2', 90000);
    String sha(String t) => t.substring(5, 5 + 43);
    a.noteChat('ch1', 'group', 'Hams');
    a.notePerson('u2', 'Ann');
    a.noteMessage(TelegramArchivedMessage(
        chat: 'ch1', id: 1, date: DateTime.utc(2026, 12, 15), topic: 2,
        text: 'big', fileSha: sha(big)));
    a.noteMessage(TelegramArchivedMessage(
        chat: 'u2', id: 2, date: DateTime.utc(2026, 12, 15), text: 'hi'));
    await a.flush();
    final s0 = await a.storage(bigBytes: 50000);
    expect(s0['files'], 2);
    expect(s0['files_bytes'], 93000);
    expect(s0['big_files'], 1);
    expect(s0['big_bytes'], 90000);
    expect(s0['messages'], 2);
    expect(s0['chats'], 1);
    expect(s0['file_bytes'], greaterThan(0));

    // The large files go; the messages, and the small file, stay.
    final r = await a.clear(filesOver: 50000);
    expect(r.files, 1);
    expect(a.sizeOf(sha(big)), isNull);
    expect(a.tokenOfTelegram('document.2'), isNull,
        reason: 'fetched again when next wanted');
    expect(a.sizeOf(sha(small)), 3000);
    expect(a.messagesOf('ch1').single['text'], 'big');
    expect(a.messagesWith(sha(big)), 0);
    expect(a.fileCount(), (1, 3000));

    // The groups' messages go, a person's stay; each conversation named.
    final g = await a.clear(groups: true);
    expect(g.talk, [('ch1', 2)]);
    expect(a.messagesOf('ch1'), isEmpty);
    expect(a.messagesOf('u2').single['text'], 'hi');

    // Everything: no files, no messages, no names. Still a working archive.
    await a.clear(everything: true);
    final s1 = await a.storage(bigBytes: 50000);
    expect([s1['files'], s1['messages'], s1['chats']], [0, 0, 0]);
    expect(await file('document.3', 500), startsWith('file:'));
  });

  test('a message said before is found by its chat and id, as it was said',
      () async {
    a.noteMessage(TelegramArchivedMessage(
        chat: 'ch1', id: 7, date: DateTime.utc(2026, 12, 15),
        wire: 't:message f:TG1H d:X1TEST m:first'));
    expect(a.wireOf('ch1', 7), 't:message f:TG1H d:X1TEST m:first',
        reason: 'still waiting to be written');
    await a.flush();
    expect(a.wireOf('ch1', 7), 't:message f:TG1H d:X1TEST m:first');
    expect(a.wireOf('ch1', 8), isNull);
  });
}
