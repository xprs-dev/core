/*
 * The app release mirror and the finder (docs/updates.md 4, 5): a server
 * reads the feed, fetches what a kept version lacks, checks every digest,
 * keeps the two newest versions of each channel, serves them and says so;
 * a device learns versions from the archives' records and fetches from the
 * holders they name. No network, no device: every effect injected.
 */
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:test/test.dart';
import 'package:xprs_core/src/services/preferences_service.dart';
import 'package:xprs_core/src/services/updates/app_release_mirror.dart';
import 'package:xprs_core/src/services/updates/update_models.dart';
import 'package:xprs_core/src/services/xprs/xprs_file_catalog.dart';

Uint8List _bytes(int n, int seed) =>
    Uint8List.fromList(List.generate(n, (i) => (i * seed + 3) & 0xff));
String _sha(List<int> b) => crypto.sha256.convert(b).toString();

void main() {
  group('which versions stay', () {
    test('the two newest of each channel, judged apart', () {
      final keep = appReleaseVersionsToKeep(
          ['1.17.0', '1.16.0', '1.15.0', '1.17.22', '1.17.23', '1.17.24']);
      expect(keep, {'1.17.0', '1.16.0', '1.17.24', '1.17.23'});
    });
    test('a run of betas never pushes the stable out', () {
      final keep = appReleaseVersionsToKeep(
          ['1.17.0', for (var i = 1; i < 30; i++) '1.17.$i']);
      expect(keep, contains('1.17.0'));
      expect(keep, hasLength(3));
    });
    test('newerOf prefers the feed on a tie', () {
      final web = ReleaseInfo(version: '1.17.24', tagName: 'v1.17.24', assets: const [], body: 'notes');
      final arc = ReleaseInfo(version: '1.17.24', tagName: 'v1.17.24', assets: const []);
      final newer = ReleaseInfo(version: '1.17.25', tagName: 'v1.17.25', assets: const []);
      expect(newerOf(web, arc), same(web));
      expect(newerOf(web, newer), same(newer));
      expect(newerOf(null, arc), same(arc));
      expect(newerOf(web, null), same(web));
    });
  });

  group('a tick', () {
    late Directory tmp;
    late AppReleaseMirror m;
    final files = <String, Uint8List>{}; // url -> bytes
    final feeds = <String, Map<String, dynamic>>{}; // stable.json / beta.json
    final downloads = <String>[];
    final held = <String>[];
    final saidBatches = <List<String>>[];
    var now = 1000000000;

    Map<String, dynamic> feed(String v, {bool corrupt = false}) {
      final apk = _bytes(3000, v.hashCode & 0x7f | 1);
      final tar = _bytes(2000, v.hashCode & 0x3f | 1);
      final apkName = 'xprs-$v-android-arm64-v8a.apk';
      final tarName = 'xprs-$v-linux-x64.tar.gz';
      files['https://x/$apkName'] = apk;
      files['https://x/$tarName'] = tar;
      return {
        'version': v,
        'tagName': 'v$v',
        'assets': [
          {'name': apkName, 'url': 'https://x/$apkName', 'size': apk.length,
            'sha256': corrupt ? 'ab' * 32 : _sha(apk)},
          {'name': tarName, 'url': 'https://x/$tarName', 'size': tar.length, 'sha256': _sha(tar)},
          {'name': 'notes.txt', 'url': 'https://x/notes.txt', 'size': 3, 'sha256': 'cd' * 32},
        ],
      };
    }

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('relmirror_');
      files.clear();
      feeds.clear();
      downloads.clear();
      held.clear();
      saidBatches.clear();
      m = AppReleaseMirror.instance
        ..held.clear()
        ..feedBase = 'https://feed'
        ..fetchText = ((url) async {
          final f = feeds[url.split('/').last];
          return f == null ? null : jsonEncode(f);
        })
        ..download = ((url, path) async {
          downloads.add(url.split('/').last);
          final b = files[url];
          if (b == null) return false;
          await File(path).writeAsBytes(b);
          return true;
        })
        ..hashFile = ((path) async => _sha(await File(path).readAsBytes()))
        ..dirOf = (() async => tmp.path)
        ..hold = ((a) => held.add(a.name))
        ..sign = ((said) => [for (final a in said) 'rec:${a.name}'])
        ..deposit = ((w) => saidBatches.add(w))
        ..nowMs = (() => now);
    });
    tearDown(() => tmp.deleteSync(recursive: true));

    test('a device set to update over Reticulum only never reads the feed; '
        'a server does', () async {
      final prefs = await PreferencesService.instance();
      var reads = 0;
      m.fetchText = (url) async {
        reads++;
        return null;
      };
      prefs.updateMirrorEnabled = true;
      prefs.updateReticulumOnly = true;
      try {
        m.always = false;
        await m.readNow();
        expect(reads, 0);
        m.always = true;
        await m.readNow();
        expect(reads, 2, reason: 'stable.json and beta.json');
      } finally {
        prefs.updateReticulumOnly = false;
        prefs.updateMirrorEnabled = false;
        m.always = false;
      }
    });

    test('fetches every artifact of the feed, checks it, holds it and says '
        'so once', () async {
      feeds['stable.json'] = feed('1.17.0');
      feeds['beta.json'] = feed('1.17.24');
      await m.tick();
      expect(m.held.keys.toSet(), {
        'xprs-1.17.0-android-arm64-v8a.apk',
        'xprs-1.17.0-linux-x64.tar.gz',
        'xprs-1.17.24-android-arm64-v8a.apk',
        'xprs-1.17.24-linux-x64.tar.gz',
      });
      expect(downloads, isNot(contains('notes.txt')),
          reason: 'a name with no version is not a release artifact');
      expect(held, hasLength(4));
      expect(saidBatches.single, hasLength(4));
      expect(m.lastError, isNull);
      // Nothing new: nothing fetched or said again.
      downloads.clear();
      await m.tick();
      expect(downloads, isEmpty);
      expect(saidBatches, hasLength(1));
      // Said again before the archives forget it.
      now += AppReleaseMirror.sayEvery.inMilliseconds;
      await m.tick();
      expect(saidBatches, hasLength(2));
    });

    test('a file that does not hash to the feed\'s digest is refused and '
        'deleted', () async {
      feeds['beta.json'] = feed('1.17.24', corrupt: true);
      await m.tick();
      expect(m.held.keys, ['xprs-1.17.24-linux-x64.tar.gz']);
      expect(m.refused, 1);
      expect(m.lastError, startsWith('digest mismatch'));
      expect(tmp.listSync().map((e) => e.uri.pathSegments.last),
          isNot(contains(endsWith('.part'))));
    });

    test('keeps two versions per channel: the third deletes the oldest',
        () async {
      for (final v in ['1.17.22', '1.17.23', '1.17.24']) {
        feeds['beta.json'] = feed(v);
        await m.tick();
      }
      expect(m.held.values.map((a) => a.version).toSet(), {'1.17.23', '1.17.24'});
      expect(m.pruned, 2);
      expect(File('${tmp.path}/xprs-1.17.22-android-arm64-v8a.apk').existsSync(), isFalse);
    });

    test('after a restart it serves what is on disk without the web', () async {
      feeds['beta.json'] = feed('1.17.24');
      await m.tick();
      m.held.clear();
      held.clear();
      feeds.clear();
      expect(await m.restore(), 2);
      expect(held, hasLength(2));
      expect(m.pathForSha(_sha(files['https://x/xprs-1.17.24-android-arm64-v8a.apk']!)),
          endsWith('xprs-1.17.24-android-arm64-v8a.apk'));
      await m.tick();
      expect(m.lastError, 'feed unreachable');
      expect(m.held, hasLength(2), reason: 'no web is no reason to delete');
    });
  });

  group('the finder', () {
    final f = AppReleaseFinder.instance;
    final asked = <String>[];
    final records = <String, List<XprsFileFound>>{};
    XprsFileFound rec(String holder, String name, String sha, int size) =>
        XprsFileFound(
            publisher: holder,
            name: name,
            tag: kAppUpdateTag,
            shaHex: sha,
            size: size,
            tsMs: 0,
            wire: '');

    setUp(() {
      asked.clear();
      records.clear();
      f
        ..stations = (() => ['X3SRVA', 'X3SRVB', 'X3PHON'])
        ..ask = ((s) async => asked.add(s))
        ..described = ((s) => records[s] ?? const []);
    });

    test('asks each archive and groups what they hold by version', () async {
      records['X3SRVA'] = [
        rec('X3SRVA', 'xprs-1.17.24-android-arm64-v8a.apk', 'aa' * 32, 100),
        rec('X3SRVA', 'xprs-1.17.0-android-arm64-v8a.apk', 'bb' * 32, 90),
      ];
      records['X3SRVB'] = [
        rec('X3SRVB', 'xprs-1.17.24-android-arm64-v8a.apk', 'aa' * 32, 100),
        rec('X3SRVB', 'xprs-1.17.24-android-x86_64.apk', 'cc' * 32, 101),
      ];
      final found = await f.releases();
      expect(asked, ['X3SRVA', 'X3SRVB', 'X3PHON']);
      expect(found.map((r) => r.version), ['1.17.24', '1.17.0']);
      expect(found.first.assets.map((a) => a.name).toSet(), {
        'xprs-1.17.24-android-arm64-v8a.apk',
        'xprs-1.17.24-android-x86_64.apk',
      });
      expect(found.first.assets.every((a) => a.url.isEmpty), isTrue,
          reason: 'no web copy: the bytes come from the holders');
      expect(f.holdersOf['aa' * 32], ['X3SRVA', 'X3SRVB']);
      expect(AppReleaseFinder.newest(found, prereleaseOk: false)!.version, '1.17.0');
      expect(AppReleaseFinder.newest(found, prereleaseOk: true)!.version, '1.17.24');
    });

    test('fetches from the stations that said they hold it, first', () async {
      records['X3SRVB'] = [
        rec('X3SRVB', 'xprs-1.17.24-android-arm64-v8a.apk', 'aa' * 32, 100),
      ];
      await f.releases();
      List<String>? first;
      f.fetchFile = (file, dir, firstAsked) async {
        first = firstAsked;
        expect(file.shaHex, 'aa' * 32);
        expect(file.size, 100);
        return '$dir/x.apk';
      };
      final got = await f.fetch(
          const ReleaseAsset(name: 'xprs-1.17.24-android-arm64-v8a.apk', url: '',
              size: 100, sha256: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'),
          destDir: '/tmp/d');
      expect(got, '/tmp/d/x.apk');
      expect(first, ['X3SRVB']);
    });

    test('a digest nobody named still goes to the archives (they name '
        'holders)', () async {
      await f.releases();
      String? publisher;
      f.fetchFile = (file, dir, firstAsked) async {
        publisher = file.publisher;
        return null;
      };
      expect(
          await f.fetch(
              ReleaseAsset(name: 'xprs-1.17.24-linux-x64.tar.gz', url: 'https://x',
                  size: 5, sha256: 'dd' * 32),
              destDir: '/tmp/d'),
          isNull);
      expect(publisher, 'X3SRVA');
    });
  });
}
