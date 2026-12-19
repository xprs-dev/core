// When is a mailbox declaration (9.12, 13.12) taken, so the catch-up stops
// retrying it every tick? A bearer sent it, or an archive it names was
// handed a copy (XprsPublisher.publishMailboxDecl, 12.9.9).
import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_catchup.dart';

void main() {
  test('a bearer that sent it', () {
    expect(xprsMailboxDeclTaken({'reticulum': 'sent', 'lan': 'inactive'}),
        isTrue);
  });

  test('an archive handed a copy, no bearer up', () {
    // The desktop with only its line: without this it queued one more copy
    // for its archives every five seconds.
    expect(
        xprsMailboxDeclTaken(
            {'line': 'inactive', 'reticulum': 'inactive', 'archives': '1'}),
        isTrue);
  });

  test('nothing took it: retried', () {
    expect(xprsMailboxDeclTaken({'reticulum': 'queued', 'line': 'refused'}),
        isFalse);
    expect(xprsMailboxDeclTaken(const {}), isFalse);
  });
}
