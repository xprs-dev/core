// A torrent's reference (collection_ref.dart): names in capitals, anything
// else '-', and what a reference meant found by the best match against the
// folders that are really there; the sharer writes the strict form ('/'
// between folders) when the '-' form would lead elsewhere.
import 'dart:io';

import 'package:zx/zx.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/collections/collection_book_io.dart';
import 'package:xprs_core/src/services/collections/collection_ref.dart';

void main() {
  test('names: capitals, accents taken off, any other run one dash', () {
    expect(torrentRefName('Field day 2026'), 'FIELD-DAY-2026');
    expect(torrentRefName('field-day'), 'FIELD-DAY');
    expect(torrentRefName('FIELD__DAY'), 'FIELD-DAY');
    expect(torrentRefName('  .hidden  '), 'HIDDEN');
    expect(torrentRefName('Fotografias de Março'), 'FOTOGRAFIAS-DE-MARCO');
    expect(torrentRefName('Ålesund Straße Łódź'), 'ALESUND-STRASE-LODZ');
    expect(torrentRefName('★'), '');
  });

  test('parsed from a message or the app link', () {
    final a = parseTorrentRef('look: @X6M9Q8-PHOTOS-SATURDAY.')!;
    expect(a.x6, 'X6M9Q8');
    expect(a.rest, 'PHOTOS-SATURDAY');
    expect(a.strict, isFalse);
    final b = parseTorrentRef('@X6M9Q8/FIELD-DAY/PHOTOS')!;
    expect((b.rest, b.strict), ('FIELD-DAY/PHOTOS', true));
    final c = parseTorrentRef('xprs://in/x6m9q8-1f3a9c04b2e7?at=x1pt9t')!;
    expect((c.x6, c.rest, c.mayBeFile), ('X6M9Q8', '1F3A9C04B2E7', true));
    expect(parseTorrentRef('@X6M9Q8')!.rest, '');
    expect(parseTorrentRef('me@x6m9q8.org'), isNull, reason: 'lower case is no mention');
    expect(parseTorrentRef('@X5ABCD'), isNull);
    expect('${parseTorrentRef('@X6M9Q8/A/B')}', '@X6M9Q8/A/B');
  });

  group('the best match in a catalog', () {
    late Directory dir;
    late XprsCollectionBook b;
    setUp(() async {
      dir = Directory.systemTemp.createTempSync('ref');
      final admin = nsecEncode(List<int>.generate(32, (i) => i + 1));
      b = await XprsCollectionBook.create('${dir.path}/c.zx', name: 'T', signKey: admin);
      String sha(int n) => List.filled(32, n.toRadixString(16).padLeft(2, '0')).join();
      var i = 0;
      await b.addRefs([
        for (final p in [
          'Field day/Photos/a.jpg', // FIELD-DAY-PHOTOS
          'Field/Day/b.jpg', //        FIELD-DAY (another way)
          'Field/Notes/c.txt',
          'Saturday-Sunday/d.jpg', //  a dash in the name
          'Saturday/e.jpg',
          'Música/f.mp3',
          '★/g.txt',
          'field_day/h.txt', //       reads as "Field day" does
        ])
          (path: p, size: 1, shaHex: sha(++i)),
      ], signKey: admin);
    });
    tearDown(() async {
      await b.close();
      dir.deleteSync(recursive: true);
    });

    Future<String?> at(String ref) async => (await b.resolveRef(parseTorrentRef(ref)!))?.path;

    test('a dash read as a folder break or as part of a name, whichever is there', () async {
      expect(await at('@X6M9Q8-FIELD-DAY-PHOTOS'), 'Field day/Photos/');
      expect(await at('@X6M9Q8-FIELD-NOTES'), 'Field/Notes/');
      expect(await at('@X6M9Q8-SATURDAY-SUNDAY'), 'Saturday-Sunday/', reason: 'the longer name first');
      expect(await at('@X6M9Q8-SATURDAY'), 'Saturday/');
      expect(await at('@X6M9Q8-MUSICA'), 'Música/');
    });

    test('two readings that both exist: the strict form says which', () async {
      // FIELD-DAY is both "Field day" and "Field/Day": the longer name wins
      // the '-' form, and the strict form reaches the other.
      expect(await at('@X6M9Q8-FIELD-DAY'), 'Field day/');
      expect(await at('@X6M9Q8/FIELD/DAY'), 'Field/Day/');
      expect(await b.refOf('X6M9Q8', 'Field day/'), '@X6M9Q8-FIELD-DAY');
      expect(await b.refOf('X6M9Q8', 'Field/Day/'), '@X6M9Q8/FIELD/DAY');
      expect(await b.refOf('X6M9Q8', 'Field/Notes/'), '@X6M9Q8-FIELD-NOTES');
      expect(await b.refOf('X6M9Q8', 'Saturday/'), '@X6M9Q8-SATURDAY');
    });

    test('what is not there: the nearest folder, or a file by its hash', () async {
      final near = await b.resolveRef(parseTorrentRef('@X6M9Q8-FIELD-NOTES-OLD')!);
      expect((near?.path, near?.whole), ('Field/Notes/', false));
      expect(await b.resolveRef(parseTorrentRef('@X6M9Q8-NOWHERE')!), isNull);
      final f = await b.resolveRef(parseTorrentRef('@X6M9Q8-040404040404')!);
      expect((f?.path, f?.file), ('Saturday-Sunday/d.jpg', true));
      expect(await b.refOf('X6M9Q8', 'Saturday-Sunday/d.jpg'), '@X6M9Q8-040404040404');
      // Side by side and alike: the first by name is the one reached.
      expect(await at('@X6M9Q8/FIELD-DAY'), 'Field day/');
      expect(await b.refOf('X6M9Q8', 'field_day/'), '@X6M9Q8/FIELD-DAY');
      // A name with no letter or digit: the reference stops at its parent.
      expect(await b.refOf('X6M9Q8', '★/'), '@X6M9Q8');
    });
  });
}
