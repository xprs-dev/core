/// A long message is cut at its spaces: every word in its place, a web address
/// whole wherever it can be.
library;

import 'dart:convert';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_body.dart';

void main() {
  const wiki = 'https://en.wikipedia.org/wiki/Bulletin_board_system';
  final file = '${'A' * 43}.jpg';

  test('a word too long for a part is cut in its place, not moved', () {
    final long = 'x' * 25;
    final c = xprsChunkAtSpaces('see $long now', 10);
    expect(c.first, 'see');
    expect(c.last, endsWith('now'));
    expect(c.join(' ').replaceAll(' ', ''), 'see${long}now');
    for (final p in c) {
      expect(utf8.encode(p).length, lessThanOrEqualTo(10));
    }
  });

  test('words that fit are cut at spaces only', () {
    const t = 'one two three four five six seven';
    expect(xprsChunkAtSpaces(t, 12).join(' '), t);
  });

  test('a sealed link is whole without a picture, and cut with one', () {
    final text = 'see $wiki  > Bulletin board system - Wikipedia, and more words '
        'so that one packet does not hold it all, which is the case that matters';
    expect(xprsSealedKeepsWords(text, from: 'X1AAAA', to: 'X1BBBB'), isTrue);
    expect(xprsSealedKeepsWords(text, from: 'X1AAAA', to: 'X1BBBB', file: file), isFalse);
    // The line break of a card belongs to the word beside it: no space there.
    expect(xprsSealedKeepsWords('hi', from: 'X1AAAA', to: 'X1BBBB', file: file), isTrue);
    expect(xprsSealedKeepsWords('https://example.com/${'a' * 200}', from: 'X1AAAA', to: 'X1BBBB'), isFalse);
  });
}
