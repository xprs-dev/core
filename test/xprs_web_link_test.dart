// xprs.dev links to a station, a group or a torrent: the short form, the
// long ones shared before it, and the names the site keeps for its pages.
import 'package:test/test.dart';
import 'package:xprs_core/src/services/collections/collection_ref.dart';
import 'package:xprs_core/src/services/xprs/xprs_web_link.dart';

void main() {
  test('a name is linked at the top, lower case', () {
    expect(xprsWebLink('#DEUTSCH'), 'https://xprs.dev/deutsch');
    expect(xprsWebLink('X3N5K5'), 'https://xprs.dev/x3n5k5');
    expect(xprsWebLink('X6M9Q8', base: 'http://h'), 'http://h/x6m9q8');
  });

  test('a group named like a page of the site keeps /in/', () {
    expect(xprsWebLink('#SERVER'), 'https://xprs.dev/in/server');
    expect(xprsWebLink('apps'), 'https://xprs.dev/in/apps');
  });

  test('every form reads back to the name', () {
    for (final u in [
      'https://xprs.dev/deutsch',
      'https://xprs.dev/Deutsch/',
      'https://xprs.dev/in/deutsch',
      'https://xprs.dev/in/g/deutsch',
      'xprs://in/deutsch',
    ]) {
      expect(xprsWebLinkName(u), 'DEUTSCH', reason: u);
    }
    expect(xprsWebLinkName('https://xprs.dev/in/server'), 'SERVER');
    expect(xprsWebLinkName(xprsWebLink('#SERVER')), 'SERVER');
  });

  test('the site\'s own pages and other hosts are no names', () {
    for (final u in [
      'https://xprs.dev/server',
      'https://xprs.dev/firmware/docs/',
      'https://xprs.dev/in/',
      'https://xprs.dev/in/index.html',
      'https://xprs.dev/',
      'https://example.com/deutsch',
    ]) {
      expect(xprsWebLinkName(u), isNull, reason: u);
    }
  });

  test('a torrent link in either form is a torrent reference', () {
    expect(parseTorrentRef('see https://xprs.dev/x6m9q8#invite=ab')!.x6, 'X6M9Q8');
    expect(parseTorrentRef('https://xprs.dev/in/x6m9q8')!.x6, 'X6M9Q8');
  });
}
