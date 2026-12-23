/*
 * ProfileService — singleton managing iwi profiles.
 *
 * Persists a list of [IwiProfile]s to `profiles.json` at the xprs
 * root (see `xprsRootStorage()` in storage_paths.dart). Tracks a
 * single active profile id and publishes changes via
 * [activeProfileNotifier] so the launcher, storage paths, and any
 * other listener can rebuild when the user switches identities.
 *
 * The parent XPRS project has a much bigger ProfileService with
 * NIP-05 registry, station mode, vanity keygen, encrypted archives
 * and so on. iwi intentionally stays minimal: create / list / switch
 * / delete. Everything else is a future phase.
 */

import '../services/media/media_store_worker.dart';
import 'dart:async';


import 'package:reticulum/reticulum.dart' as reticulum;

import 'iwi_profile.dart';
import 'package:reticulum/reticulum.dart';
import '../services/log_service.dart';
import '../services/preferences_service.dart';
import 'identity_backup.dart';
import '../storage/pre_zx_cleanup.dart';
import '../storage/store_db.dart' show openStoreDb, openMemoryStoreDb;
import 'profile_keyring.dart' show ProfileKeyring;
import 'device_key_store.dart' show DeviceKeyStore;
import 'profile_encryption.dart';
import 'profile_storage.dart';
import 'profile_storage_encrypted.dart';
import 'storage_paths.dart';
import '../services/i18n/core_i18n.dart';
import 'package:xprs_core/src/util/observable.dart';

class ProfileService {
  ProfileService._();
  static final ProfileService instance = ProfileService._();

  static const String _profilesFile = 'profiles.json';
  static const String _activeKey = 'active';

  /// Profiles deleted while in use: their folders go at the next start,
  /// before any service opens a file in them ([deleteForever]).
  static const String _purgeKey = 'purge';
  List<String> _purge = const [];

  /// Keys (npub) of profiles deleted for good: the identity backup keeps
  /// every other identity it holds, on this device or not. Kept on disk,
  /// because the backup may be out of reach when the profile is deleted.
  static const String _forgottenKey = 'forgotten';
  Set<String> _forgotten = const {};

  /// All profiles currently known to the launcher, ordered by
  /// creation time (oldest first). Cached after the first [load].
  List<IwiProfile> _profiles = const [];

  /// Id of the currently-active profile, or null when the launcher is
  /// in "no profile yet" state. Persisted inside `profiles.json`.
  String? _activeId;

  /// Emits the active profile id on every switch (or null after
  /// deletion of the last profile). Widgets that care about the
  /// active identity (launcher grid, storage paths, App Creator
  /// Settings identity row, etc.) listen here and rebuild.
  final Observable<String?> activeProfileNotifier =
      Observable<String?>(null);

  /// Bumped on ANY profile-data change (switch, edit, add, delete). Widgets
  /// that render profile fields (AppBar label, avatar) listen here so an
  /// in-place edit of the active profile — which doesn't change the active id —
  /// still triggers a rebuild.
  final Observable<int> revision = Observable<int>(0);

  /// Set by a host that can start again (the app on a phone or a desktop):
  /// changing profile then waits for the next start ([nextProfileId]).
  ///
  /// The services open the profile's stores and its Reticulum identity once,
  /// when they come up (architecture.md, "The device and its people"). A
  /// change under a running core left all of them on the old profile while
  /// everything signed with the new one: a mail's picture was looked for in
  /// the wrong store, and the new callsign was announced from the old
  /// profile's address (2026-12-22). False (the server, the web, tests):
  /// the change is made at once, as before.
  bool changeNeedsRestart = false;

  /// The profile the next start opens, when it is not the one in use: the
  /// host restarts as soon as the flow that chose it is done. Null when there
  /// is nothing to restart for.
  String? get nextProfileId => _nextId;
  String? _nextId;

  /// The profile in use, deleted, until the restart that leaves it: the
  /// services still answer as it.
  IwiProfile? _leaving;

  /// Make [id] the profile in use, or the one the next start opens. True
  /// when it is in use now.
  bool _choose(String? id) {
    if (changeNeedsRestart &&
        _activeId != null &&
        id != null &&
        (id != _activeId || _leaving != null)) {
      _nextId = id;
      return false;
    }
    _nextId = null;
    _activeId = id;
    return true;
  }

  /// Emits the name this station AIRS, whenever it changes and never otherwise.
  ///
  /// [activeProfileNotifier] carries the profile ID, and an operator setting
  /// their licensed callsign does not change their ID: it is the folder on
  /// disk and must not move (XPRS.md 6.4.1 changes what goes in `f:`, not what
  /// is on the filesystem). So every listener that has to act on a rename, the
  /// mesh table, the RNS announce name, the signed `t:identity`, was DEAF to
  /// the one edit that matters most to the air. [revision] is no use either:
  /// it fires on an avatar colour.
  ///
  /// Empty until a profile loads, and empty again when the last one is
  /// deleted.
  final Observable<String> wireCallsignNotifier = Observable<String>('');

  /// Fire [wireCallsignNotifier] only on a real change.
  ///
  /// Every mutator calls this, including [delete]: losing the active profile
  /// changes what this station is called as surely as editing it does.
  void _notifyWireCallsign() {
    final cs = (activeProfile?.wireCallsign ?? '').trim();
    if (cs != wireCallsignNotifier.value) wireCallsignNotifier.value = cs;
    final all = (activeProfile?.allCallsigns ?? const <String>[]).join(',');
    if (all != callsignsNotifier.value) callsignsNotifier.value = all;
  }

  /// Every name the active profile answers to, comma-joined: the derived X1
  /// and each issued callsign. Fires when one is added or removed even though
  /// the one on the air ([wireCallsignNotifier]) stays the same -- a callsign
  /// added for another jurisdiction has to be bound (XPRS.md 6.4.2) and
  /// answered to at once, not at the next switch.
  final Observable<String> callsignsNotifier = Observable<String>('');

  /// True once [load] has completed at least once. Used by `main.dart`
  /// to decide whether to show WelcomePage or the launcher on boot.
  bool get isLoaded => _loaded;
  bool _loaded = false;

  /// True when at least one profile has been saved. Drives the
  /// "show WelcomePage first" gate.
  bool get hasProfiles => _profiles.isNotEmpty;

  List<IwiProfile> get profiles => List.unmodifiable(_profiles);

  /// The active profile, or null if none is selected yet. Called from
  /// storage_paths.dart to resolve profile-scoped folders.
  IwiProfile? get activeProfile {
    final id = _activeId;
    if (id == null) return null;
    for (final p in _profiles) {
      if (p.id == id) return p;
    }
    return _leaving;
  }

  /// Read profiles.json from disk into memory. Safe to call more than
  /// once; the second call is a no-op so the service can be used as a
  /// lazy singleton from anywhere that needs profile state.
  Future<void> load() async {
    if (_loaded) return;
    // Route every reticulum-package database open (media archive, disk
    // index, serve stats, relay events, coin wallet) through the store
    // opener so encrypted profiles get their zx store secrets. Must happen
    // before any store is constructed; this boot task runs before
    // wapp/reticulum autostart on both UI and headless engines.
    reticulum.dbOpener = (p, {bool durable = false, bool autoCompact = true}) =>
        openStoreDb(p, durable: durable, autoCompact: autoCompact);
    reticulum.dbMemoryOpener = openMemoryStoreDb;
    // And every media store's heavy work goes to a thread of its own.
    MediaStoreWorker.install();
    final root = xprsRootStorage();
    await root.createDirectory('');
    // The database files and profile.ear of before the zx stores: removed
    // once, in the background (nothing reads them).
    unawaited(removePreZxFiles(root.basePath).then((n) {
      if (n > 0) LogService.instance.add('storage: removed $n pre-zx file(s)');
    }));
    final existing = await root.readJson(_profilesFile);
    if (existing != null) {
      final list = existing['profiles'];
      if (list is List) {
        _profiles = list
            .whereType<Map>()
            .map((m) => IwiProfile.fromJson(m.cast<String, dynamic>()))
            .toList()
          ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
      }
      final active = existing[_activeKey];
      if (active is String && active.isNotEmpty) {
        _activeId = active;
      }
      final purge = existing[_purgeKey];
      if (purge is List) _purge = purge.whereType<String>().toList();
      final forgotten = existing[_forgottenKey];
      if (forgotten is List) _forgotten = forgotten.whereType<String>().toSet();
    }
    // Folders of profiles deleted while in use: nothing has opened them yet
    // in this run, so they can go now.
    if (_purge.isNotEmpty) {
      final gone = _purge;
      _purge = const [];
      for (final id in gone) {
        if (_profiles.any((p) => p.id == id)) continue; // brought back
        await _removeFolder(id);
      }
      await root.writeJson(_profilesFile, _json());
    }
    // If we loaded profiles but no active id is set (first time on
    // this machine after a manual copy, say), default to the oldest.
    if (_activeId == null && _profiles.isNotEmpty) {
      _activeId = _profiles.first.id;
    }
    _loaded = true;
    activeProfileNotifier.value = _activeId;
    _notifyWireCallsign();
    // Ensure existing identities are mirrored to survives-uninstall storage on
    // boot too (not only when a profile changes), so users who installed before
    // this feature — or who never edit their profile — still get the safety net.
    if (_profiles.isNotEmpty) {
      unawaited(backUpIdentities());
    }
  }

  /// Generate a fresh key pair and return an unpersisted preview.
  /// The welcome page iterates on these without writing anything to
  /// disk until the user hits Continue.
  ///
  /// [callsignLength] is how many characters of the key the callsign shows,
  /// 2 to 5 (spec section 3). Four is the default and what every callsign in
  /// the field is today; the length is fixed once the profile is written,
  /// because the callsign is also the profile's directory name on disk.
  IwiProfile generatePreview(
      {String nickname = '',
      int callsignLength = reticulum.NostrCrypto.kDefaultCallsignLength}) {
    final keys =
        NostrKeyGenerator.generateKeyPair(callsignLength: callsignLength);
    return IwiProfile(
      id: keys.callsign,
      nickname: nickname,
      callsign: keys.callsign,
      npub: keys.npub,
      nsec: keys.nsec,
      createdAt: DateTime.now().millisecondsSinceEpoch,
    );
  }

  /// Build an IwiProfile from an imported nsec. Throws
  /// [ArgumentError] if the nsec is malformed. Does not persist.
  ///
  /// [callsignLength] defaults to four, so an nsec imported from an older
  /// install rebuilds exactly the callsign it had before.
  ///
  /// [kind] picks the prefix (spec section 3): `X1` a person, `X2` a bot,
  /// `X3` a station. All are derived from the same key by the same
  /// arithmetic, so each is self-certifying exactly as an `X1` is -- the
  /// prefix says what kind of holder it is, not how much anyone should
  /// believe it.
  IwiProfile buildFromNsec(String nsec,
      {String nickname = '',
      CallsignKind kind = CallsignKind.person,
      int callsignLength = reticulum.NostrCrypto.kDefaultCallsignLength}) {
    if (!NostrKeyGenerator.isValidNsec(nsec)) {
      throw ArgumentError(tr('profile.nsec.invalid'));
    }
    final npub = NostrKeyGenerator.derivePublicKey(nsec);
    if (npub == null) {
      throw ArgumentError(tr('profile.nsec.no_npub'));
    }
    final callsign = switch (kind) {
      CallsignKind.person =>
        NostrKeyGenerator.deriveCallsign(npub, length: callsignLength),
      CallsignKind.bot =>
        NostrKeyGenerator.deriveMobileCallsign(npub, length: callsignLength),
      CallsignKind.station =>
        NostrKeyGenerator.deriveStationCallsign(npub, length: callsignLength),
    };
    return IwiProfile(
      id: callsign,
      nickname: nickname,
      callsign: callsign,
      npub: npub,
      nsec: nsec,
      createdAt: DateTime.now().millisecondsSinceEpoch,
    );
  }

  /// Persist a new (or edited) profile to disk and mark it active.
  /// Safe to call with a profile whose id already exists — that
  /// replaces the previous entry in place.
  ///
  /// A brand-new profile is ENCRYPTED straight away (device-key mode: the
  /// secret lives in the OS keychain, unlock is fingerprint/face — see
  /// ProfileEncryption.enableWithDeviceKey). Encryption is the default, not
  /// a thing the user has to find in a settings page after their messages
  /// have already been written to the disk in the clear.
  Future<void> saveAndActivate(IwiProfile profile,
      {bool encrypt = true}) async {
    final isNew = _profiles.every((p) => p.id != profile.id);
    final without = _profiles.where((p) => p.id != profile.id).toList();
    without.add(profile);
    _forgotten = _forgotten.difference({profile.npub}); // back again
    without.sort((a, b) => a.createdAt.compareTo(b.createdAt));
    _profiles = without;

    // Encrypt BEFORE the profile is announced as active. Enabling wipes the
    // profile's data/ tree, and announcing it first lets the services open
    // their stores there (mesh, xprs_archive, xprs_groups, ...), so the wipe
    // unlinked databases still held open: every write after onboarding went
    // to a deleted file until the next restart, and a group created then
    // failed with "readonly". Encrypting first also means those stores are
    // opened with the profile key, not in the clear.
    if (isNew && encrypt && profile.nsec.isNotEmpty) {
      await _persist();
      try {
        await ProfileEncryption.enableWithDeviceKey(profile.id);
      } catch (e) {
        // A keychain that refuses to store the key must not cost the user
        // their profile — they keep an unencrypted one and can turn
        // encryption on by hand.
        LogService.instance.add('encryption: default enable failed: $e');
      }
    }

    final now = _choose(profile.id);
    await _persist();
    if (now) activeProfileNotifier.value = _activeId;
    revision.value++;
    _notifyWireCallsign();
  }

  /// Replace an existing profile in place (same [id]) without changing
  /// which profile is active — used by the profile editor to persist
  /// nickname/description/colour/avatar edits. Fires the notifier so the
  /// AppBar label, avatar and any other listeners rebuild immediately.
  Future<void> update(IwiProfile profile) async {
    if (_profiles.every((p) => p.id != profile.id)) {
      throw StateError('Unknown profile id: ${profile.id}');
    }
    _profiles = _profiles
        .map((p) => p.id == profile.id ? profile : p)
        .toList()
      ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
    await _persist();
    revision.value++;
    _notifyWireCallsign();
  }

  /// Per-profile storage root (`devices/<id>/`) for any profile id — used
  /// to read/write that profile's avatar image. (cf. [activeProfileStorage].)
  ///
  /// Encrypted profiles (keyslot.json present) get the routing backend that
  /// keeps loose files inside profile.ear; plain profiles get the plain
  /// filesystem scope, exactly as before.
  ProfileStorage storageForProfile(String id) {
    if (ProfileKeyring.instance.isEncryptedProfile(id)) {
      return EncryptedProfileStorage(
          id, xprsRootStorage().getAbsolutePath('devices/$id'));
    }
    return ScopedProfileStorage(xprsRootStorage(), 'devices/$id');
  }

  /// Switch the active profile to [id]. Fires the notifier so the
  /// launcher rescans. Throws [StateError] if the id is unknown. With
  /// [changeNeedsRestart] nothing changes in this run: see [nextProfileId].
  Future<void> switchTo(String id) async {
    if (_profiles.every((p) => p.id != id)) {
      throw StateError('Unknown profile id: $id');
    }
    if (_activeId == id && _nextId == null) return;
    final now = _choose(id);
    await _persist();
    if (now) activeProfileNotifier.value = id;
    revision.value++;
    _notifyWireCallsign();
  }

  /// Remove [id] from the on-disk list. If it was the active profile,
  /// falls back to the oldest remaining. If no profiles remain the
  /// active id becomes null and [hasProfiles] turns false, which
  /// drops the app back into welcome-page state on the next rebuild.
  Future<void> delete(String id) async {
    final inUse = activeProfile;
    _profiles = _profiles.where((p) => p.id != id).toList();
    if (_nextId == id) _nextId = null;
    if (_activeId == id) {
      if (changeNeedsRestart && _profiles.isNotEmpty) _leaving = inUse;
      _choose(_nextId ?? (_profiles.isNotEmpty ? _profiles.first.id : null));
    }
    await _persist();
    activeProfileNotifier.value = _activeId;
    revision.value++;
    _notifyWireCallsign();
  }

  /// Delete profile [id] from this device for good: its entry, its keys in
  /// the keychain, its folder (chats, messages, files) and its line in the
  /// backup that survives a reinstall.
  ///
  /// Never the last profile: the caller creates the one that replaces it
  /// first. The one in use is switched away from, and since the services
  /// still have its files open until the next start, its folder goes then.
  /// Nothing is said on the network: what was already said stays said.
  Future<void> deleteForever(String id) async {
    if (_profiles.every((p) => p.id != id)) {
      throw StateError('Unknown profile id: $id');
    }
    if (_profiles.length < 2) {
      throw StateError('The last profile is replaced, not deleted');
    }
    final inUse = _activeId == id;
    if (inUse) _purge = [..._purge, id];
    _forgotten = {
      ..._forgotten,
      for (final p in _profiles)
        if (p.id == id && p.npub.isNotEmpty) p.npub,
    };
    await delete(id); // falls back to the oldest remaining, persists
    ProfileKeyring.instance.lock(id);
    try {
      await DeviceKeyStore.instance.clearAll(id);
    } catch (e) {
      LogService.instance.add('profile: keychain not cleared for $id: $e');
    }
    if (!inUse) await _removeFolder(id);
    LogService.instance.add(inUse
        ? 'profile: deleted $id; its folder goes at the next start'
        : 'profile: deleted $id');
  }

  Future<void> _removeFolder(String id) async {
    try {
      await xprsRootStorage().deleteDirectory('devices/$id', recursive: true);
    } catch (e) {
      LogService.instance.add('profile: folder of $id not removed: $e');
    }
  }

  Map<String, dynamic> _json() => {
        'profiles': _profiles.map((p) => p.toJson()).toList(),
        _activeKey: _nextId ?? _activeId,
        if (_purge.isNotEmpty) _purgeKey: _purge,
        if (_forgotten.isNotEmpty) _forgottenKey: _forgotten.toList(),
      };

  Future<void> _persist() async {
    final root = xprsRootStorage();
    await root.writeJson(_profilesFile, _json());
    // Mirror the identity (nsec) to survives-uninstall storage so a reinstall /
    // data wipe can restore it. Best-effort and fire-and-forget — a missing
    // storage permission must never break a profile save.
    unawaited(backUpIdentities());
  }

  /// Write the identity backup now, under the passphrase in the settings.
  /// What the backup already holds stays in it, except what was deleted here.
  ///
  /// The settings are waited for: the profiles load before them at start-up,
  /// and a passphrase not read yet looked like none, so on a desktop every
  /// start replaced the encrypted backup with a plaintext one (2026-12-23).
  Future<void> backUpIdentities() async {
    final PreferencesService prefs;
    try {
      prefs = await PreferencesService.instance();
    } catch (e) {
      LogService.instance.add('profile: no identity backup, no settings: $e');
      return;
    }
    await IdentityBackup.instance.backupAll(
      _profiles,
      passphrase: prefs.identityBackupPassphrase,
      forget: _forgotten,
    );
  }

  /// Absolute path to the active profile's per-profile storage root
  /// (i.e. `<xprs root>/devices/<id>/`). Called from
  /// storage_paths.dart when resolving apps/ and wapps/ per profile.
  /// Returns null when there is no active profile.
  ProfileStorage? activeProfileStorage() {
    final active = activeProfile;
    if (active == null) return null;
    return storageForProfile(active.id);
  }
}


/// What kind of holder a callsign names (spec section 3).
enum CallsignKind { person, bot, station }
