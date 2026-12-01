// Which addresses are one station's, and so carried as its mail: never a
// group's. A collection (X6, XPRS.md §10.11) is a group of its kind: a file
// sent to one was kept in custody as a stranger's mail and aired again every
// minute by the very device that holds the collection (seen on two desktops).
import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_vocab.dart';

void main() {
  test('a person or a station is addressed; a group or a collection is not', () {
    expect(xprsAddressesStation('X1A67X'), isTrue);
    expect(xprsAddressesStation('X3RLY7'), isTrue);
    expect(xprsAddressesStation('X5A3F2'), isFalse);
    expect(xprsAddressesStation('X6WNNT'), isFalse);
    expect(xprsAddressesStation('#LISBOA'), isFalse);
  });
}
