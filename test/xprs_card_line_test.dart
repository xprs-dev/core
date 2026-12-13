// The line a link card adds to a message (xprs_card_line.dart): a Markdown
// quote, so readers draw the page's words apart from the sender's.
import 'package:test/test.dart';
import 'package:xprs_core/src/services/linkcards/xprs_card_line.dart';

void main() {
  test('the card is one quoted line', () {
    expect(xprsCardLine('Antenna survives', 'A dipole\non the ridge.'),
        '> Antenna survives — A dipole on the ridge.');
  });

  test('nothing to say gives no quote mark alone', () {
    expect(xprsCardLine('', ''), '');
    expect(xprsCardLine(' ', '\n'), '');
  });

  test('a long summary is cut so the quote, mark included, fits', () {
    final line = xprsCardLine('Title', List.filled(80, 'word').join(' '));
    expect(line, startsWith('> Title — word'));
    expect(line, endsWith('…'));
    expect(line.length, lessThanOrEqualTo(kCardLineMax));
  });
}
