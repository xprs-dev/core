// A collection made from a folder on a memory card keeps its archive on that
// card (collection_shelf_io.dart collectionCardHome): a collection holds a copy
// of every file, and on a phone whose files live on the card the internal
// storage is the smaller one.
import 'package:test/test.dart';
import 'package:xprs_core/src/services/collections/collection_shelf_io.dart';

void main() {
  test('a memory card or USB drive keeps its own collections', () {
    expect(collectionCardHome('/storage/1A2B-3C4D/DCIM/Camera'),
        '/storage/1A2B-3C4D/XPRS/collections');
    expect(collectionCardHome('/storage/1A2B-3C4D'), '/storage/1A2B-3C4D/XPRS/collections');
  });
  test('the internal storage and anything else stay with the app', () {
    expect(collectionCardHome('/storage/emulated/0/Music'), isNull);
    expect(collectionCardHome('/storage/self/primary/Music'), isNull);
    expect(collectionCardHome('/home/me/talks'), isNull);
    expect(collectionCardHome('/storageX/1A2B/x'), isNull);
  });
}
