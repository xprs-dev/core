// fetchByPiecesToFile (folders/piece_hashes.dart) opens its `.part` file in
// append mode and writes each piece at its own position, so a resume keeps
// what an earlier attempt wrote. This holds that assumption about the file
// layer: append mode does not truncate, and a set position is honoured.
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';

void main() {
  test('append mode keeps the file and writes where it is told', () async {
    final dir = Directory.systemTemp.createTempSync('pieceat_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final f = File('${dir.path}/x.part');
    final r0 = await f.open(mode: FileMode.write);
    await r0.truncate(8);
    await r0.close();
    // A first attempt wrote piece 0.
    var raf = await f.open(mode: FileMode.append);
    await raf.setPosition(0);
    await raf.writeFrom([1, 1, 1, 1]);
    await raf.close();
    // The resume writes piece 1 only.
    raf = await f.open(mode: FileMode.append);
    await raf.setPosition(4);
    await raf.writeFrom([2, 2, 2, 2]);
    await raf.close();
    expect(await f.readAsBytes(), Uint8List.fromList([1, 1, 1, 1, 2, 2, 2, 2]));
  });
}
