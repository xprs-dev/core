/// The identity backup keeps every key it holds (2026-12-23): restoring one of
/// several profiles used to rewrite the file with that one alone, and the keys
/// of the others were gone.
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xprs_core/src/profile/identity_backup.dart';
import 'package:xprs_core/src/profile/iwi_profile.dart';
import 'package:xprs_core/src/profile/profile_service.dart';

void main() {
  final backup = IdentityBackup.instance;
  late Directory dir;
  late File file;

  IwiProfile make(String nick) =>
      ProfileService.instance.generatePreview(nickname: nick);
  Future<Set<String>> held([String pass = '']) async => {
        for (final i in await backup.readBackup(passphrase: pass)) i.nickname,
      };
  List<File> old() => dir
      .listSync()
      .whereType<File>()
      .where((f) => f.path.contains('identity-backup-old-'))
      .toList();

  /// Another run of the app: what was read or written before is not known, so
  /// the file has to be opened. Rewriting the text alone does that.
  void newRun() {
    final m = jsonDecode(file.readAsStringSync()) as Map;
    m['savedAt'] = '${m['savedAt']}.';
    file.writeAsStringSync(jsonEncode(m));
  }

  setUp(() {
    dir = Directory.systemTemp.createTempSync('idbackup');
    file = File('${dir.path}/identity-backup.json');
    backup.debugDir = dir.path;
    backup.debugShared = false;
  });
  tearDown(() {
    backup.debugDir = null;
    backup.debugShared = null;
    dir.deleteSync(recursive: true);
  });

  for (final pass in ['', 'open sesame']) {
    test('restoring one of three keeps the others (passphrase "$pass")',
        () async {
      final a = make('A'), b = make('B'), c = make('C');
      await backup.backupAll([a, b, c], passphrase: pass);
      newRun();
      await backup.backupAll([b], passphrase: pass);
      expect(await held(pass), {'A', 'B', 'C'});
      final kept = (await backup.readBackup(passphrase: pass))
          .firstWhere((i) => i.npub == a.npub);
      expect(kept.nsec, a.nsec);
      expect(old(), isEmpty);
    });
  }

  test('one deleted for good is taken out, and only that one', () async {
    final a = make('A'), b = make('B'), c = make('C');
    await backup.backupAll([a, b, c]);
    newRun();
    await backup.backupAll([b], forget: {c.npub});
    expect(await held(), {'A', 'B'});
  });

  test('a locked profile keeps its key in the file', () async {
    final a = make('A');
    await backup.backupAll([a]);
    newRun();
    await backup.backupAll([a.copyWith(nsec: '')]);
    expect((await backup.readBackup()).single.nsec, a.nsec);
  });

  test('a new passphrase takes everything along', () async {
    final a = make('A'), b = make('B');
    await backup.backupAll([a, b], passphrase: 'first');
    newRun();
    await backup.readBackup(passphrase: 'first');
    await backup.backupAll([a], passphrase: 'second');
    await backup.backupAll([a], passphrase: 'third');
    newRun();
    expect(await held('third'), {'A', 'B'});
  });

  test('a file the passphrase does not open is kept and still restorable',
      () async {
    final a = make('A'), b = make('B');
    await backup.backupAll([a], passphrase: 'first');
    newRun();
    await backup.backupAll([b], passphrase: 'second');
    await backup.backupAll([b], passphrase: 'second');
    expect(old(), hasLength(1));
    expect(await held('first'), containsAll({'A'}));
    newRun();
    expect(await held('second'), {'B'});
    // Refused also in the run that wrote the file.
    await expectLater(
        backup.readBackup(passphrase: 'wrong'), throwsA(isA<BadPassphrase>()));
  });

  test('a damaged file is kept too', () async {
    file.writeAsStringSync('{"profiles": [{"nsec": "ns');
    await backup.backupAll([make('A')]);
    expect(await held(), {'A'});
    expect(old().single.readAsStringSync(), contains('nsec'));
  });

  test('shared storage: plaintext goes only when nothing else is in it',
      () async {
    final a = make('A'), b = make('B');
    await backup.backupAll([a, b]);
    newRun();
    backup.debugShared = true;
    await backup.backupAll([a]);
    expect(await held(), {'A', 'B'});
    await backup.backupAll([a, b]);
    expect(file.existsSync(), isFalse);
  });

  test('shared storage: setting a passphrase encrypts them all', () async {
    final a = make('A'), b = make('B');
    await backup.backupAll([a, b]);
    newRun();
    backup.debugShared = true;
    await backup.backupAll([a], passphrase: 'open sesame');
    expect(await backup.isEncrypted(), isTrue);
    expect(file.readAsStringSync(), isNot(contains('nsec')));
    newRun();
    expect(await held('open sesame'), {'A', 'B'});
  });
}
