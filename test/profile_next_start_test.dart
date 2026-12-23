// Changing profile in a program that can restart: the choice is written for
// the next start and nothing changes under the running services, whose stores
// and Reticulum address belong to the profile in use (2026-12-22).
//
// Runs in a child process with an empty HOME: ProfileService keeps its file
// there, and a person's own profiles are never touched by a test.
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xprs_core/src/profile/profile_service.dart';
import 'package:xprs_core/src/profile/storage_paths.dart';

void main() {
  final isolated = Platform.environment['AURORA_TEST_HOME'] == '1';

  if (!isolated) {
    test('in an empty home', () async {
      final home = Directory.systemTemp.createTempSync('xprs-next-start');
      addTearDown(() => home.deleteSync(recursive: true));
      final r = await Process.run(
          Platform.resolvedExecutable, ['test', 'test/profile_next_start_test.dart'],
          environment: {
            'HOME': home.path,
            'AURORA_TEST_HOME': '1',
            'PUB_CACHE': Platform.environment['PUB_CACHE'] ??
                '${Platform.environment['HOME']}/.pub-cache',
          });
      expect(r.exitCode, 0, reason: '${r.stdout}\n${r.stderr}');
    }, timeout: const Timeout(Duration(minutes: 5)));
    return;
  }

  final service = ProfileService.instance;
  Map<String, dynamic> saved() =>
      jsonDecode(File('${xprsRootStorage().basePath}/profiles.json')
          .readAsStringSync()) as Map<String, dynamic>;

  test('the choice waits for the next start; the services keep the profile',
      () async {
    await service.load();
    service.changeNeedsRestart = true;
    final told = <String?>[];
    service.activeProfileNotifier
        .addListener(() => told.add(service.activeProfileNotifier.value));

    // The first profile of an install: nothing is open yet, no restart.
    final a = service.generatePreview(nickname: 'A');
    await service.saveAndActivate(a, encrypt: false);
    expect(service.activeProfile!.id, a.id);
    expect(service.nextProfileId, isNull);
    expect(told, [a.id]);

    // One more: made and written, opened by the next start.
    final b = service.generatePreview(nickname: 'B');
    await service.saveAndActivate(b, encrypt: false);
    expect(service.activeProfile!.id, a.id);
    expect(service.wireCallsignNotifier.value, a.wireCallsign);
    expect(service.nextProfileId, b.id);
    expect(saved()['active'], b.id);

    // Back to the one in use: nothing to restart for.
    await service.switchTo(a.id);
    expect(service.nextProfileId, isNull);
    expect(saved()['active'], a.id);

    await service.switchTo(b.id);
    expect(service.nextProfileId, b.id);
    // An edit meanwhile does not lose the choice.
    await service.update(a.copyWith(nickname: 'A2'));
    expect(saved()['active'], b.id);
    expect(told, [a.id], reason: 'no listener was told of a change');
  });

  test('the profile in use, deleted, answers until the restart', () async {
    final a = service.activeProfile!;
    final b = service.nextProfileId!;
    await service.deleteForever(a.id);
    expect(service.profiles.map((p) => p.id), [b]);
    expect(service.activeProfile!.id, a.id);
    expect(service.nextProfileId, b);
    expect(saved()['active'], b);
    expect(saved()['purge'], [a.id]);
    expect(jsonEncode(saved()['profiles']), isNot(contains(a.npub)));
  });
}
