// The torrents of the `xprs` command (xprs_torrents_io.dart): what it does
// without being asked, which is nothing.
import 'dart:io';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/collections/collection_state_io.dart';
import 'package:xprs_core/src/services/collections/torrent_downloads_io.dart';
import 'package:xprs_core/src/services/preferences_service.dart';
import 'package:xprs_core/src/services/terminal/client/torrent_station_io.dart';

void main() {
  test('looking into a torrent takes nothing of it for others', () async {
    // 1.17.34: `xprs files` followed the torrent to read its list, following
    // is hosting, and all of its files came into the current folder.
    final prefs = await PreferencesService.instance();
    expect(prefs.xprsHosting, isTrue, reason: 'as the app does');
    await XprsTorrentStation.onlyWhatIsAsked(prefs);
    expect(prefs.xprsHosting, isFalse);
    expect(prefs.xprsArchivers, isNotEmpty);
  });

  test('what 1.17.34 began to take goes at the start, what was asked for stays', () async {
    final dir = Directory.systemTemp.createTempSync('xprs_torrents_');
    addTearDown(() {
      CollectionState.closeAll();
      dir.deleteSync(recursive: true);
    });
    final at = '${dir.path}/state';
    TorrentDownload one(String name, String sha, {bool hosted = false, TorrentState state = TorrentState.waiting}) =>
        TorrentDownload(x6: 'X6ABCD', name: 'Walk', path: name, shaHex: sha * 64, size: 5, ext: 'wav',
            file: '${dir.path}/here/Walk/$name', hosted: hosted, state: state);
    final rows = [
      one('a.wav', 'a', hosted: true),
      one('b.wav', 'b', state: TorrentState.paused),
      one('c.wav', 'c', hosted: true, state: TorrentState.done),
    ];
    for (final f in rows) {
      File(f.state == TorrentState.done ? f.file : '${f.file}.part').createSync(recursive: true);
    }
    final state = CollectionState.at(at);
    await state.open();
    state.put('downloads', [for (final f in rows) f.toJson()]);
    final d = TorrentDownloads.debugFresh()..takesForOthers = false;
    await d.start(at);
    addTearDown(d.stop);
    expect([for (final f in d.all) f.path], ['b.wav', 'c.wav']);
    expect([for (final f in rows) File('${f.file}.part').existsSync()], [false, true, false]);
    expect(File(rows[2].file).existsSync(), isTrue);
  });
}
