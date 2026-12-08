// What a collection says about a file (plan-collections.md §2a, step 5 of
// plan-collections-impl.md): the file with its metadata and its companions
// (subtitles, a cover), a word search over the collection, and the signed
// t:file a holder announces the collection with.
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:test/test.dart';
import 'package:xprs_core/src/services/collections/collection.dart';
import 'package:xprs_core/src/services/collections/collection_book_io.dart';
import 'package:xprs_core/src/services/collections/collection_served_io.dart';
import 'package:xprs_core/src/services/xprs/xprs_folder.dart' show xprsFileRefOf;
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:zx/zx.dart' show nsecEncode;

void main() {
  late Directory dir;
  final admin = nsecEncode(List<int>.generate(32, (i) => i + 1));
  setUp(() => dir = Directory.systemTemp.createTempSync('collection_describe_'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('companions: subtitles, covers and stills beside a file, not its siblings', () {
    final all = [
      'Docs/Talk.webm',
      'Docs/Talk.en.srt',
      'Docs/Talk.pt-BR.vtt',
      'Docs/Talk.jpg',
      'Docs/Talk.arca.json',
      'Docs/Talk.mp4', // another cut of the talk, not a companion
      'Docs/Talker.mp3',
      'Docs/Sub/Talk.en.srt',
      'Music/Song.mp3',
      'Music/Song.flac',
      'Music/Song.mp3.en.srt',
    ];
    expect(collectionCompanionsOf('Docs/Talk.webm', all),
        ['Docs/Talk.en.srt', 'Docs/Talk.pt-BR.vtt', 'Docs/Talk.jpg']);
    expect(collectionCompanionsOf('Music/Song.mp3', all), ['Music/Song.mp3.en.srt']);
    expect(collectionCompanionsOf('Docs/Talker.mp3', all), isEmpty);
  });

  test('a file described, its companions, a word search, and the answer about it', () async {
    final p = '${dir.path}/talks.zx';
    final b = await XprsCollectionBook.create(p, name: 'Field talks',
        description: 'antennas and digipeaters', signKey: admin);
    File w(String n, String body) => File('${dir.path}/$n')..writeAsStringSync(body);
    await b.add([
      (w('t.webm', 'video bytes').path, 'Docs/Talk.webm'),
      (w('t.srt', '1\n00:00:01,000 --> 00:00:02,000\nthe digipeater on the hill\n').path,
          'Docs/Talk.en.srt'),
      (w('t.jpg', 'cover bytes').path, 'Docs/Talk.jpg'),
      (w('t.mp4', 'other cut').path, 'Docs/Talk.mp4'),
      (w('r.mp3', 'radio show').path, 'Docs/Talker.mp3'),
    ], signKey: admin);
    await b.setMeta(
        'Docs/Talk.webm',
        const CollectionMeta(
            title: 'Building a dipole',
            description: 'feed point, balun and the antenna mast',
            tags: ['Radio', 'how to']),
        signKey: admin);

    expect((await b.name()).name, 'Field talks');

    final d = (await b.describe('Docs/Talk.webm'))!;
    expect(d.file.title, 'Building a dipole');
    expect(d.file.tags, ['Radio', 'how to']);
    expect([for (final c in d.companions) c.path], ['Docs/Talk.en.srt', 'Docs/Talk.jpg']);
    expect(await b.describe('Docs/None.webm'), isNull);

    // The full-text index finds the described file by its description, and
    // a file nobody described is found by its name.
    expect([for (final e in await b.search('antenna')) e.path], contains('Docs/Talk.webm'));
    expect([for (final e in await b.search('talker')) e.path], ['Docs/Talker.mp3']);
    expect(await b.search('nothing-like-this'), isEmpty);
    await b.close();

    // A holder asked about the file answers with it and its companions.
    final served = (await XprsServedCollection.startAll([p])).single;
    final webm = d.file.shaHex;
    final lines = (await XprsServedCollection.historyAnswer(
        xprsFileRefOf(webm, 'webm'), '', null))!
        .map((p) => p.encode())
        .toList();
    expect(lines.length, 3);
    expect(lines.first, startsWith('t:file file:${xprsFileRefOf(webm, 'webm')} size:11 name:Talk.webm'));
    expect(lines.first, contains(' tag:radio,how-to '));
    expect(lines.first,
        endsWith(' m:Building a dipole: feed point, balun and the antenna mast'));
    expect(lines[1], endsWith('name:Talk.en.srt m:Docs/Talk.en.srt'));
    expect(lines[2], endsWith('name:Talk.jpg m:Docs/Talk.jpg'));
    // A hash no served collection lists is not answered here.
    final other = crypto.sha256.convert([1, 2, 3]).toString();
    expect(await XprsServedCollection.historyAnswer(xprsFileRefOf(other, 'bin'), '', null),
        isNull);
    await served.stop();
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('the announcement is one signed t:file naming the collection', () {
    final wire = collectionAnnouncement(
        self: 'X3QKHH',
        id: 'utrjIzNaiLPxJFOnCNG2AEFU33B4-2_nJk7-Wk33nPk.zx',
        size: 7650657,
        count: 5,
        name: 'Field talks',
        description: 'antennas and digipeaters',
        ts: '2026-11-30_20:00:00',
        key: BigInt.from(123456789))!;
    final p = XprsPacket.parse(wire)!;
    expect(p.type, 'file');
    expect(p['file'], 'utrjIzNaiLPxJFOnCNG2AEFU33B4-2_nJk7-Wk33nPk.zx');
    expect(p['tag'], 'collection');
    expect(p['count'], '5');
    // Name and description in m:; name: was dropped to fit one packet.
    expect(p['m'], 'Field talks: antennas and digipeaters');
    expect(p.has('name'), isFalse);
    expect(p.has('sig'), isTrue);
    expect(p.fits, isTrue);

    // A description too long for one packet is dropped, the name kept.
    final long = collectionAnnouncement(
        self: 'X3QKHH',
        id: 'utrjIzNaiLPxJFOnCNG2AEFU33B4-2_nJk7-Wk33nPk.zx',
        size: 1,
        count: 1,
        name: 'Field talks',
        description: 'x' * 400,
        ts: '2026-11-30_20:00:00',
        key: BigInt.from(123456789))!;
    expect(XprsPacket.parse(long)!['m'], 'Field talks');

    // A short one keeps name: too.
    final short = XprsPacket.parse(collectionAnnouncement(
        self: 'X3QKHH',
        id: 'utrjIzNaiLPxJFOnCNG2AEFU33B4-2_nJk7-Wk33nPk.zx',
        size: 1,
        count: 1,
        name: 'Maps',
        ts: '2026-11-30_20:00:00',
        key: BigInt.from(123456789))!)!;
    expect(short['name'], 'Maps.zx');
    expect(short['m'], 'Maps');
  });
}
