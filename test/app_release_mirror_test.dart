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
import 'package:hex/hex.dart';
import 'package:reticulum/src/util/nostr_crypto.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/preferences_service.dart';
import 'package:xprs_core/src/services/updates/app_release_mirror.dart';
import 'package:xprs_core/src/services/updates/update_models.dart';
import 'package:xprs_core/src/services/xprs/xprs_file_catalog.dart';
import 'package:xprs_core/src/services/xprs/xprs_folder.dart';

// A stand-in for the project's publisher key (the real one signs only where
// the feed is written).
final _pair = NostrCrypto.generateKeyPair();
final _key = BigInt.parse(_pair.privateKeyHex, radix: 16);
final _pubHex = NostrCrypto.derivePublicKey(_pair.privateKeyHex);
final _other = BigInt.parse(NostrCrypto.generateKeyPair().privateKeyHex, radix: 16);

/// The publisher's description of one file, as the site's sync writes it.
String _signed(String name, String sha, int size, {BigInt? key}) =>
    xprsDescribeMember(
            self: kAppReleasePublisher,
            entry: XprsFolderEntry(shaHex: sha, size: size, name: name),
            ts: '20261220T120000Z',
            key: key ?? _key,
            tag: kAppUpdateTag)!
        .encode();

Uint8List _bytes(int n, int seed) =>
    Uint8List.fromList(List.generate(n, (i) => (i * seed + 3) & 0xff));
String _sha(List<int> b) => crypto.sha256.convert(b).toString();

void main() {
  appReleasePublisherKeyHex = _pubHex;

  group('the publisher signature', () {
    final r = ReleaseInfo(version: '1.17.30', tagName: 'v1.17.30', assets: [
      ReleaseAsset(name: 'xprs-1.17.30-linux-x64.tar.gz', url: 'https://x',
          size: 50, sha256: 'aa' * 32),
      ReleaseAsset(name: 'xprs-1.17.30-android-arm64-v8a.apk', url: 'https://x',
          size: 60, sha256: 'bb' * 32),
    ]);
    test('a file counts when a description verifies and names it by '
        'digest, size and name', () {
      final good = _signed('xprs-1.17.30-linux-x64.tar.gz', 'aa' * 32, 50);
      final doc = {
        'wires': [
          good,
          _signed('xprs-1.17.30-android-arm64-v8a.apk', 'bb' * 32, 60, key: _other),
          _signed('xprs-1.17.30-android-arm64-v8a.apk', 'bb' * 32, 61),
          'not a wire',
        ]
      };
      final signed = appReleaseSignedAssets(doc, r, Uint8List.fromList(HEX.decode(_pubHex)));
      expect(signed, {'aa' * 32: good},
          reason: 'another key, or another size, is not the publisher');
      expect(appReleaseSignedAssets({}, r, Uint8List.fromList(HEX.decode(_pubHex))), isEmpty);
    });

    test('the descriptions of a real release fit one packet each and keep '
        'their names', () {
      final real = ReleaseInfo(version: '1.17.124', tagName: 'v1.17.124', assets: [
        for (final n in ['android-arm64-v8a.apk', 'android-armeabi-v7a.apk',
            'android-x86_64.apk', 'linux-x64.tar.gz', 'windows-x64-setup.exe'])
          ReleaseAsset(name: 'xprs-1.17.124-$n', url: '', size: 174803352,
              sha256: 'ab' * 32),
      ]);
      final rw = [for (final a in real.assets) _signed(a.name, a.sha256, a.size)];
      expect(rw, hasLength(5));
      for (final w in rw) {
        expect(w.length, lessThanOrEqualTo(250), reason: w);
        expect(appReleaseDescription(w, Uint8List.fromList(HEX.decode(_pubHex))),
            isNotNull, reason: 'the name is in it: $w');
      }
    });
  });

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
    final kept = <String>[];
    var learnt = <ReleaseInfo>[];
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

    /// [feed] with the publisher's descriptions of its two release files.
    Map<String, dynamic> signedFeed(String v, {bool skipTar = false}) {
      final d = feed(v);
      d['wires'] = [
        for (final a in (d['assets'] as List).cast<Map<String, dynamic>>())
          if ('${a['name']}'.startsWith('xprs-') &&
              !(skipTar && '${a['name']}'.endsWith('.tar.gz')))
            _signed('${a['name']}', '${a['sha256']}', a['size'] as int)
      ];
      return d;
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
        ..keepWire = ((w) => kept.add(w))
        ..learn = (() async => learnt)
        ..fetchFrom = null
        ..nowMs = (() => now);
      kept.clear();
      learnt = [];
      m.learned = 0;
      m.refused = 0;
      m.pruned = 0;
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

    test('a signed feed: only what the publisher signed is fetched, and its '
        'descriptions are kept and left with the archives beside the '
        'holder record', () async {
      feeds['beta.json'] = signedFeed('1.17.30', skipTar: true);
      await m.tick();
      expect(m.held.keys, ['xprs-1.17.30-android-arm64-v8a.apk']);
      expect(downloads, ['xprs-1.17.30-android-arm64-v8a.apk']);
      expect(m.refused, 1);
      expect(m.lastError, 'not signed: xprs-1.17.30-linux-x64.tar.gz');
      final apk = m.held.values.single;
      expect(apk.wire, isNotEmpty);
      expect(kept, [apk.wire]);
      expect(saidBatches.single, [apk.wire, 'rec:${apk.name}']);
      // The signature survives a restart.
      m.held.clear();
      feeds.clear();
      expect(await m.restore(), 1);
      expect(m.held.values.single.wire, apk.wire);
    });

    test('a file already held gets the signature when a later feed carries '
        'it, and is said again', () async {
      feeds['beta.json'] = feed('1.17.30');
      await m.tick();
      expect(m.held.values.every((a) => a.wire.isEmpty), isTrue);
      feeds['beta.json'] = signedFeed('1.17.30');
      downloads.clear();
      await m.tick();
      expect(downloads, isEmpty);
      expect(m.held.values.every((a) => a.wire.isNotEmpty), isTrue);
      expect(saidBatches, hasLength(2));
    });

    test('with no web, a newer signed release is fetched from the servers '
        'that hold it; unsigned or wrong bytes are not kept', () async {
      final good = _bytes(4000, 7);
      final bad = _bytes(4000, 9);
      final apk = 'xprs-1.17.31-android-arm64-v8a.apk';
      final tar = 'xprs-1.17.31-linux-x64.tar.gz';
      final exe = 'xprs-1.17.31-windows-x64-setup.exe';
      learnt = [
        ReleaseInfo(version: '1.17.31', tagName: 'v1.17.31', assets: [
          ReleaseAsset(name: apk, url: '', size: good.length, sha256: _sha(good),
              signedWire: _signed(apk, _sha(good), good.length)),
          // Signed, but the server hands over other bytes.
          ReleaseAsset(name: tar, url: '', size: 4000, sha256: 'ee' * 32,
              signedWire: _signed(tar, 'ee' * 32, 4000)),
          // A server's word alone.
          ReleaseAsset(name: exe, url: '', size: 10, sha256: 'ff' * 32),
        ])
      ];
      final asked = <String>[];
      m.fetchFrom = (a, dir) async {
        asked.add(a.name);
        final p = '$dir/fetched-${a.sha256.substring(0, 8)}';
        await File(p).writeAsBytes(a.name == apk ? good : bad);
        return p;
      };
      await m.tick(web: false);
      expect(asked, [apk, tar]);
      expect(m.held.keys, [apk]);
      expect(m.held[apk]!.wire, isNotEmpty);
      expect(File('${tmp.path}/$apk').readAsBytesSync(), good);
      expect(m.learned, 1);
      expect(m.refused, 1);
      expect(downloads, isEmpty, reason: 'no web read');
      expect(saidBatches.single, contains(m.held[apk]!.wire));
    });

    test('a release learned from the servers counts for the two kept', () async {
      for (final v in ['1.17.22', '1.17.23']) {
        feeds['beta.json'] = feed(v);
        await m.tick();
      }
      final b = _bytes(500, 11);
      final apk = 'xprs-1.17.40-android-arm64-v8a.apk';
      learnt = [
        ReleaseInfo(version: '1.17.40', tagName: 'v1.17.40', assets: [
          ReleaseAsset(name: apk, url: '', size: b.length, sha256: _sha(b),
              signedWire: _signed(apk, _sha(b), b.length)),
        ])
      ];
      m.fetchFrom = (a, dir) async {
        await File('$dir/x').writeAsBytes(b);
        return '$dir/x';
      };
      feeds.clear();
      await m.tick();
      expect(m.held.values.map((a) => a.version).toSet(), {'1.17.23', '1.17.40'});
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
    final askedPub = <List<String>>[];
    final records = <String, List<XprsFileFound>>{};
    var signedList = <XprsFileFound>[];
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
        ..askPublisher = ((l) async => askedPub.add(l))
        ..signedDescribed = (() => signedList)
        ..described = ((s) => records[s] ?? const []);
      askedPub.clear();
      signedList = [];
    });

    XprsFileFound pubRec(String name, String sha, int size) => XprsFileFound(
        publisher: kAppReleasePublisher,
        name: name,
        tag: kAppUpdateTag,
        shaHex: sha,
        size: size,
        tsMs: 0,
        wire: _signed(name, sha, size));

    test('marks what the publisher signed; signedOnly keeps only that, also '
        'a signed file no holder named yet', () async {
      records['X3SRVA'] = [
        rec('X3SRVA', 'xprs-1.17.24-android-arm64-v8a.apk', 'aa' * 32, 100),
        // Claims a signed digest under another name: not the signed file.
        rec('X3SRVA', 'xprs-1.17.24-android-x86_64.apk', 'bb' * 32, 50),
      ];
      signedList = [
        pubRec('xprs-1.17.24-android-arm64-v8a.apk', 'aa' * 32, 100),
        pubRec('xprs-1.17.24-linux-x64.tar.gz', 'bb' * 32, 50),
      ];
      final all = await f.releases();
      expect(askedPub.single, ['X3SRVA', 'X3SRVB', 'X3PHON']);
      final byName = {for (final a in all.single.assets) a.name: a};
      expect(byName['xprs-1.17.24-android-arm64-v8a.apk']!.signed, isTrue);
      expect(byName, isNot(contains('xprs-1.17.24-android-x86_64.apk')),
          reason: 'the signed name wins for a digest');
      expect(byName['xprs-1.17.24-linux-x64.tar.gz']!.signed, isTrue);
      final signed = await f.releases(signedOnly: true);
      expect(signed.single.assets.map((a) => a.name).toSet(), {
        'xprs-1.17.24-android-arm64-v8a.apk',
        'xprs-1.17.24-linux-x64.tar.gz',
      });
      records.clear();
      signedList = [];
      expect(await f.releases(signedOnly: true), isEmpty);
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
