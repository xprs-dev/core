// A torrent's reference (collection_ref.dart): '/' before a place, '-'
// before a version; names in capitals, anything else '-', and what a place
// meant found against the names really there.
import 'dart:io';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/collections/collection_book_io.dart';
import 'package:xprs_core/src/services/collections/collection_ref.dart';
import 'package:zx/zx.dart';

void main() {
  test('names: capitals, accents taken off, any other run one dash', () {
    expect(torrentRefName('Field day 2026'), 'FIELD-DAY-2026');
    expect(torrentRefName('field-day'), 'FIELD-DAY');
    expect(torrentRefName('FIELD__DAY'), 'FIELD-DAY');
    expect(torrentRefName('  .hidden  '), 'HIDDEN');
    expect(torrentRefName('IMG_20260614_sat.jpg'), 'IMG-20260614-SAT-JPG');
    expect(torrentRefName('Fotografias de Março'), 'FOTOGRAFIAS-DE-MARCO');
    expect(torrentRefName('Ålesund Straße Łódź'), 'ALESUND-STRASE-LODZ');
    expect(torrentRefName('★'), '');
  });

  test('parsed from a message or the app link', () {
    final a = parseTorrentRef('look: @X6M9Q8/FIELD-DAY/PHOTOS.')!;
    expect((a.x6, a.version), ('X6M9Q8', ''));
    expect(a.names, ['FIELD-DAY', 'PHOTOS']);
    final c = parseTorrentRef('xprs://in/x6m9q8-1f3a9c04b2e7?at=x1pt9t')!;
    expect((c.x6, c.version), ('X6M9Q8', '1F3A9C04B2E7'));
    expect(c.names, isEmpty);
    final d = parseTorrentRef('xprs://in/x6m9q8/photos/img-1-jpg?at=x1pt9t')!;
    expect(d.names, ['PHOTOS', 'IMG-1-JPG']);
    expect(parseTorrentRef('@X6M9Q8')!.names, isEmpty);
    expect(parseTorrentRef('@X6M9Q8/'), isNotNull, reason: 'a trailing / is punctuation');
    expect(parseTorrentRef('@X6M9Q8-PHOTOS'), isNull, reason: "'-' is only a version");
    expect(parseTorrentRef('me@x6m9q8.org'), isNull, reason: 'lower case is no mention');
    expect(parseTorrentRef('@X5ABCD'), isNull);
    expect('${parseTorrentRef('@X6M9Q8/A/B')}', '@X6M9Q8/A/B');
    expect('${parseTorrentRef('@X6M9Q8-ABCDEF12')}', '@X6M9Q8-ABCDEF12');
  });

  group('in a catalog', () {
    late Directory dir;
    late XprsCollectionBook b;
    String sha(int n) => List.filled(32, n.toRadixString(16).padLeft(2, '0')).join();
    setUp(() async {
      dir = Directory.systemTemp.createTempSync('ref');
      final admin = nsecEncode(List<int>.generate(32, (i) => i + 1));
      b = await XprsCollectionBook.create('${dir.path}/c.zx', name: 'T', signKey: admin);
      var i = 0;
      await b.addRefs([
        for (final p in [
          'Field day/Photos/a.jpg', //  1
          'Field/Day/b.jpg', //         2
          'Field/Notes/c.txt', //       3
          'Saturday-Sunday/d.jpg', //   4
          'Saturday/e.jpg', //          5
          'Música/f.mp3', //            6
          '★/g.txt', //                 7
          'field_day/h.txt', //         8: reads as "Field day" does
          'Photos/IMG_1.jpg', //        9
          'Photos/img-1.jpg', //       10: reads as IMG_1.jpg does
          'Photos/.notes.txt', //      11: starts with no letter
          'Photos/✦.txt', //           12: only its extension reads
          'Photos/✦', //               13: nothing reads
        ])
          (path: p, size: 1, shaHex: sha(++i)),
      ], signKey: admin);
    });
    tearDown(() async {
      await b.close();
      dir.deleteSync(recursive: true);
    });

    Future<({String ref, bool exact})> said(String x6, String path, {bool version = false}) async {
      final r = await b.refOf(x6, path, version: version);
      return (ref: r.ref, exact: r.exact);
    }

    Future<String?> at(String ref) async => (await b.resolveRef(parseTorrentRef(ref)!))?.path;

    test("'-' is inside a name, '/' between names", () async {
      expect(await at('@X6M9Q8/FIELD-DAY/PHOTOS'), 'Field day/Photos/');
      expect(await at('@X6M9Q8/FIELD/DAY'), 'Field/Day/');
      expect(await at('@X6M9Q8/FIELD/NOTES'), 'Field/Notes/');
      expect(await at('@X6M9Q8/SATURDAY-SUNDAY'), 'Saturday-Sunday/');
      expect(await at('@X6M9Q8/SATURDAY'), 'Saturday/');
      expect(await at('@X6M9Q8/MUSICA'), 'Música/');
    });

    test('a file by its place follows it; by its version it is that content', () async {
      final f = await b.resolveRef(parseTorrentRef('@X6M9Q8/FIELD/NOTES/C-TXT')!);
      expect((f?.path, f?.file), ('Field/Notes/c.txt', true));
      expect(await at('@X6M9Q8/PHOTOS/NOTES-TXT'), 'Photos/.notes.txt');
      expect(await at('@X6M9Q8-040404040404'), 'Saturday-Sunday/d.jpg');
      expect(await at('@X6M9Q8-EEEEEEEEEEEE'), isNull, reason: 'that content is not in it');
      expect((await said('X6M9Q8', 'Field/Notes/c.txt')).ref, '@X6M9Q8/FIELD/NOTES/C-TXT');
      expect((await said('X6M9Q8', 'Field/Notes/c.txt', version: true)).ref,
          '@X6M9Q8-030303030303');
      expect(await said('X6M9Q8', 'Photos/✦.txt'), (ref: '@X6M9Q8/PHOTOS/TXT', exact: true));
      // A name with no letter or digit: the file is given by its version.
      expect((await said('X6M9Q8', 'Photos/✦')).ref, '@X6M9Q8-0D0D0D0D0D0D');
    });

    test('once the file changes, its place leads to the new content, its version nowhere', () async {
      final admin = nsecEncode(List<int>.generate(32, (i) => i + 1));
      await b.addRefs([(path: 'Field/Notes/c.txt', size: 2, shaHex: sha(0x33))], signKey: admin);
      final f = await b.resolveRef(parseTorrentRef('@X6M9Q8/FIELD/NOTES/C-TXT')!);
      expect((f?.path, f?.file), ('Field/Notes/c.txt', true));
      expect(await at('@X6M9Q8-030303030303'), isNull);
      expect((await said('X6M9Q8', 'Field/Notes/c.txt', version: true)).ref, '@X6M9Q8-333333333333');
    });

    test('names side by side that read alike are said to be so', () async {
      expect(await at('@X6M9Q8/FIELD-DAY'), 'Field day/', reason: 'the first by name');
      expect(await said('X6M9Q8', 'Field day/'), (ref: '@X6M9Q8/FIELD-DAY', exact: true));
      expect(await said('X6M9Q8', 'field_day/'), (ref: '@X6M9Q8/FIELD-DAY', exact: false));
      expect(await said('X6M9Q8', 'Field/Day/'), (ref: '@X6M9Q8/FIELD/DAY', exact: true));
      expect(await at('@X6M9Q8/PHOTOS/IMG-1-JPG'), 'Photos/IMG_1.jpg');
      expect((await said('X6M9Q8', 'Photos/img-1.jpg')).exact, isFalse);
    });

    test('what is handed out names the whole key, and a version the whole hash', () async {
      final place = parseTorrentRef((await b.refOf('X6M9Q8', 'Field/Notes/c.txt')).address)!;
      expect(place.key, hasLength(64));
      expect(place.x6, torrentX6Of(place.key));
      expect(place.names, ['FIELD', 'NOTES', 'C-TXT']);
      final one = parseTorrentRef(
          (await b.refOf('X6M9Q8', 'Field/Notes/c.txt', version: true)).address)!;
      expect((one.key, one.version), (place.key, '03' * 32));
      expect((await b.resolveRef(one))?.path, 'Field/Notes/c.txt');
      // It stands alone, also in a sentence, and says X6.
      expect(place.address, startsWith(place.x6));
      expect(place.address.split('/').first, hasLength(60));
      for (final t in [
        'Look: ${place.address}, all of it',
        'here (${place.address.toLowerCase()})',
        '@${place.address}',
      ]) {
        expect(parseTorrentRef(t)?.address, place.address, reason: t);
      }
      // An invitation: the address and a secret, whose letters keep their case.
      const secret = 'aB3-_xYz01234567890';
      final inv = torrentInvitation(place.address, secret);
      expect((parseTorrentRef(inv)?.address, torrentInviteOf(inv)), (place.address, secret));
      expect(torrentInviteOf(place.address), '');
      final wrong = place.address.replaceRange(20, 21, place.address[20] == 'Q' ? 'P' : 'Q');
      expect(parseTorrentRef(wrong), isNull, reason: 'one letter mistyped');
      expect(parseTorrentRef('Z${place.address}'), isNull, reason: 'part of another word');
      expect(parseTorrentRef(place.address.toLowerCase())?.key, place.key, reason: 'any case');
    });

    test('what is not there: the nearest folder', () async {
      final near = await b.resolveRef(parseTorrentRef('@X6M9Q8/FIELD/NOTES/OLD')!);
      expect((near?.path, near?.whole), ('Field/Notes/', false));
      expect(await b.resolveRef(parseTorrentRef('@X6M9Q8/NOWHERE')!), isNull);
      expect(await said('X6M9Q8', '★/'), (ref: '@X6M9Q8', exact: false));
    });
  });
}
