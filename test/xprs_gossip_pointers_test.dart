// Directory pointers (12.9): a directory read again writes only what moved
// (performance.md 8.35), and what moved still lands.
import 'dart:io';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_gossip.dart';

void main() {
  late Directory tmp;
  final g = XprsGossip.instance;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('ptr');
    g.init('${tmp.path}/gossip.zx');
    g.debugReset();
  });
  tearDown(() {
    g.close();
    tmp.deleteSync(recursive: true);
  });

  test('a directory read again changes nothing; a newer hearing moves it', () {
    g.notePointers('X3AAAA', [('X1ONE', 100), ('X1TWO', 200)]);
    g.notePointers('X3BBBB', [('X1ONE', 150)]);
    expect(g.keepersOf('X1ONE'), ['X3BBBB', 'X3AAAA']);

    g.notePointers('X3AAAA', [('X1ONE', 100), ('X1TWO', 200)]); // the same
    expect(g.keepersOf('X1ONE'), ['X3BBBB', 'X3AAAA']);

    g.notePointers('X3AAAA', [('X1ONE', 300), ('X1TWO', 200)]); // moved
    expect(g.keepersOf('X1ONE'), ['X3AAAA', 'X3BBBB']);
    expect(g.keepersOf('X1TWO'), ['X3AAAA']);
  });

  test('the cap still holds when rows are added', () {
    final was = XprsGossip.directoryMaxRows;
    XprsGossip.directoryMaxRows = 3;
    addTearDown(() => XprsGossip.directoryMaxRows = was);
    g.notePointers('X3AAAA', [('X1A', 1), ('X1B', 2)]);
    g.notePointers('X3BBBB', [('X1C', 3), ('X1D', 4)]);
    expect(g.keepersOf('X1A'), isEmpty, reason: 'the stalest left');
    expect(g.keepersOf('X1D'), ['X3BBBB']);
    g.notePointers('X3AAAA', [('X1A', 5)]); // came back, newer
    expect(g.keepersOf('X1A'), ['X3AAAA']);
  });
}
