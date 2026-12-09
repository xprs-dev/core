// The names a torrent accepts (collection_names.dart): letters of any
// alphabet, digits, spaces and a few signs; folders fewer signs than files;
// never wider than Linux and macOS.
import 'package:test/test.dart';
import 'package:xprs_core/src/services/collections/collection_names.dart';

void main() {
  test('files: letters of any alphabet, digits, spaces and . - _ ( )', () {
    for (final ok in ['IMG_20260614_sat.jpg', 'Março 2026 (final).pdf', 'Ålesund-kart.png',
        'Отчёт.txt', '会议记录.docx', 'notes', 'a.b.c']) {
      expect(torrentNameRefusal(ok), isNull, reason: ok);
    }
    for (final bad in ['', '.', '..', '.hidden', ' lead', 'trail ', 'a/b', 'a:b', 'a\\b',
        'tab\there', 'party 🎉.jpg', 'star★.txt', 'price\$.txt', 'a#b', 'q?.txt', 'x' * 256]) {
      expect(torrentNameRefusal(bad), isNotNull, reason: bad);
    }
    expect(torrentNameRefusal('é' * 128), isNotNull, reason: '256 bytes in UTF-8');
  });

  test('folders: stricter, no dots or brackets', () {
    expect(torrentNameRefusal('Field day_2026-06', folder: true), isNull);
    expect(torrentNameRefusal('Fotografias de Março', folder: true), isNull);
    expect(torrentNameRefusal('v1.2', folder: true), isNotNull);
    expect(torrentNameRefusal('Old (2025)', folder: true), isNotNull);
    expect(torrentNameRefusal('📁 Photos', folder: true), isNotNull);
  });

  test('a path: the first name refused, folders by the folder rule', () {
    expect(torrentPathRefusal('Photos/Saturday/IMG_1.jpg'), isNull);
    expect(torrentPathRefusal('Photos/v1.2/IMG_1.jpg'), startsWith('"v1.2"'));
    expect(torrentPathRefusal('Photos/🎉.jpg'), startsWith('"🎉.jpg"'));
  });

  test('a received name is written to disk only as a safe one', () {
    expect(torrentSafeName('IMG_1.jpg'), 'IMG_1.jpg');
    expect(torrentSafeName('party 🎉 time.jpg'), 'party time.jpg');
    expect(torrentSafeName('..'), 'file');
    expect(torrentSafeName('🎉.jpg'), 'file.jpg');
    expect(torrentSafeName('a:b.txt'), 'a b.txt');
    expect(torrentSafeName('.env'), 'file.env');
    for (final s in ['🎉.jpg', '..', 'a:b.txt', '.env', '★']) {
      expect(torrentNameRefusal(torrentSafeName(s)), isNull, reason: s);
    }
  });
}
