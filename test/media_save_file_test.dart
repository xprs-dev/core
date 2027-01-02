// Keeping a file from a conversation on the device (the viewer's Save):
// the bytes written are the file's own, untouched, under its name; a name
// another file holds gets a number, and the same file saved twice is one
// copy. And the event that tells a bubble drawing a carried preview that
// its original was named (XPRS.md 7.7.7).
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart' show MediaArchive, MediaRef;
import 'package:test/test.dart';
import 'package:xprs_core/src/platform/core_host.dart';
import 'package:xprs_core/src/services/media/media_fetch.dart';
import 'package:xprs_core/src/services/media/media_ref_index.dart';
import 'package:xprs_core/src/services/reticulum/rns_service.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

void main() {
  late Directory dir;
  late MediaArchive archive;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('save_file_');
    archive = MediaArchive.forDirectory('${dir.path}/store');
    CoreHost.mediaArchive = () => archive;
  });
  tearDown(() async {
    CoreHost.mediaArchive = () => null;
    await dir.delete(recursive: true);
  });

  Uint8List bytes(int n, int seed) =>
      Uint8List.fromList([for (var i = 0; i < n; i++) (i * 7 + seed) & 0xff]);

  test('a saved file is the file, byte for byte, under its name', () async {
    final picture = bytes(700 * 1024, 3); // several store pieces
    final ref = MediaRef.parse(
        archive.putBytes(picture, 'jpg', name: 'storm antenna.jpg'))!;
    final out = '${dir.path}/out';
    final path = await RnsService.instance
        .saveArchivedFile(ref.sha256, into: out);
    expect(path, '$out/storm antenna.jpg');
    expect(await File(path!).readAsBytes(), picture);

    // Saved again: the same copy, no second file.
    expect(await RnsService.instance.saveArchivedFile(ref.sha256, into: out),
        path);
    expect(Directory(out).listSync(), hasLength(1));

    // Another file of the same name does not replace it.
    final other = MediaRef.parse(
        archive.putBytes(bytes(1000, 9), 'jpg', name: 'storm antenna.jpg'))!;
    final second = await RnsService.instance
        .saveArchivedFile(other.sha256, into: out);
    expect(second, '$out/storm antenna (2).jpg');
    expect(await File(path).readAsBytes(), picture);

    // A file with no name is named by its hash and type.
    final bare = MediaRef.parse(archive.putBytes(bytes(10, 1), 'pdf'))!;
    final third =
        await RnsService.instance.saveArchivedFile(bare.sha256, into: out);
    expect(third, '$out/${bare.sha256.substring(0, 10)}.pdf');

    // Not held: nothing written.
    expect(
        await RnsService.instance.saveArchivedFile(
            'qL0gqL0gqL0gqL0gqL0gqL0gqL0gqL0gqL0gqL0gqL0',
            into: out),
        isNull);
  });

  test('a bubble drawing a preview is told when its original is named',
      () async {
    MediaRefIndex.instance.init('${dir.path}/refs.zx');
    addTearDown(MediaRefIndex.instance.close);
    MediaRefIndex.instance.onOriginal = MediaFetch.instance.noteDescribed;
    addTearDown(() => MediaRefIndex.instance.onOriginal = null);
    const preview = 'qiO966OKkb1p7wTVyGn13orREOc_FJooEGzQleUUDRU';
    const original = 'TNC46LbxpKOR6QzVsYaZ019bKxKKp_kmRk143eNQ4Ww';
    final heard = <String>[];
    final sub = MediaFetch.instance.events.listen((e) => heard.add(e.sha));
    addTearDown(sub.cancel);
    MediaRefIndex.instance.note(
        XprsPacket.parse('t:message f:X1ARKL d:X1WATT ts:2026-09-08_10:00:00 '
            'file:$preview.jpg size:23800 m:x')!,
        msgId: 'aa11bb');
    MediaRefIndex.instance.note(
        XprsPacket.parse('t:file f:X1ARKL d:X1WATT ts:2026-09-08_10:00:01 '
            'r:aa11bb file:$original.jpg size:2457600 name:antenna.jpg')!,
        msgId: 'x');
    // Said with the write, half a second later.
    MediaRefIndex.instance.flush();
    await Future<void>.delayed(Duration.zero);
    expect(heard, [preview]);
    expect(MediaFetch.instance.originalOf(preview)?.sha, original);
  });
}
