/// At start-up the profiles load before the settings, as in the app. The
/// backup written then must still be under the passphrase, and keep the
/// identities that are not on this device.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xprs_core/src/platform/core_host.dart';
import 'package:xprs_core/src/platform/key_value_store.dart';
import 'package:xprs_core/src/profile/identity_backup.dart';
import 'package:xprs_core/src/profile/profile_service.dart';
import 'package:xprs_core/src/profile/storage_paths.dart';
import 'package:xprs_core/src/services/preferences_service.dart';

void main() {
  test('a start before the settings are read leaves the backup encrypted',
      () async {
    final dir = Directory.systemTemp.createTempSync('idstart');
    final service = ProfileService.instance;
    final backup = IdentityBackup.instance..debugDir = '${dir.path}/backup';
    Directory('${dir.path}/backup').createSync();
    addTearDown(() {
      backup.debugDir = null;
      dir.deleteSync(recursive: true);
    });
    setStorageRootForTest('${dir.path}/root');
    Directory('${dir.path}/root').createSync();

    final a = service.generatePreview(nickname: 'A');
    final b = service.generatePreview(nickname: 'B');
    await backup.backupAll([a, b], passphrase: 'open sesame');
    File('${dir.path}/root/profiles.json').writeAsStringSync(
        jsonEncode({'profiles': [b.toJson()], 'active': b.id}));

    final opened = Completer<KeyValueStore>();
    CoreHost.openPreferences = () => opened.future;
    PreferencesService.resetForTest();
    await service.load();
    final store = MemoryKeyValueStore();
    await store.setString('identityBackup.passphrase', 'open sesame');
    opened.complete(store);
    await service.backUpIdentities();

    expect(await backup.isEncrypted(), isTrue);
    final held = await backup.readBackup(passphrase: 'open sesame');
    expect(held.map((i) => i.nickname), unorderedEquals(['A', 'B']));
    expect(Directory('${dir.path}/backup').listSync(), hasLength(1));
  });
}
