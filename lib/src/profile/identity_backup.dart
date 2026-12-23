/*
 * IdentityBackup — keep the user's identity (the nsec) safe across uninstall.
 *
 * The nsec IS the identity: npub, callsign, and the ability to sign/decrypt all
 * derive from it. It normally lives only in `profiles.json` under the app's
 * private support dir, which Android deletes on uninstall — so a reinstall (or a
 * data wipe) loses the identity forever.
 *
 * This service mirrors the identity-only subset of every profile to a location
 * that SURVIVES uninstall:
 *   - Android: /storage/emulated/0/XPRS/identity-backup.json (public storage,
 *     reachable via MANAGE_EXTERNAL_STORAGE, or READ/WRITE_EXTERNAL_STORAGE
 *     below Android 11 — the same access the disk-folder picker uses).
 *     Android keeps this when the app is removed.
 *   - Desktop: $HOME/.config/xprs/identity-backup.json (deliberately OUTSIDE
 *     ~/.local/share/xprs so wiping app data doesn't take the backup with it).
 *
 * On Android the file sits in shared storage, where any app with all-files
 * access (or legacy storage below Android 11) can read it, so it is ONLY ever
 * written encrypted: AES-256-GCM with a PBKDF2-HMAC-SHA256 key from the user's
 * passphrase. Without a passphrase nothing is written there, and a plaintext
 * file left by an older build is deleted (after it has had its chance to be
 * restored from on the welcome page). On desktop the file sits beside the
 * profile store under the user's own home, so it may stay plaintext when no
 * passphrase is set. We never store the passphrase in the backup: the user
 * must remember it (the device keystore can't help: it is wiped on uninstall
 * too). The key derivation runs on a worker isolate, never the UI isolate.
 *
 * The file only ever gains identities. A write starts from what the file
 * holds: an identity that is not on this device (the ones not restored yet
 * after a reinstall) stays in it, and only one the person deleted for good is
 * taken out. A file this passphrase does not open is copied to
 * identity-backup-old-<hash>.json before a new one takes its place, and
 * [readBackup] looks in those copies too. Before 2026-12-23 a write held the
 * profiles on the device and nothing else, so restoring one of several
 * erased the keys of the others.
 *
 * Writes are best-effort and atomic (tmp + rename); failures are logged, never
 * thrown into the caller, so a missing permission never breaks profile saves.
 */

import 'dart:convert';
import 'package:file/file.dart';
import 'dart:math';

import 'package:crypto/crypto.dart' as crypto show sha256;
import 'package:cryptography/cryptography.dart';
import 'package:meta/meta.dart';

import 'package:xprs_core/src/platform/os.dart' as platform;
import '../services/log_service.dart';
import 'iwi_profile.dart';
import '../platform/fs.dart';
import '../services/i18n/core_i18n.dart';
import 'package:xprs_core/src/platform/off_thread.dart';
import 'package:xprs_core/src/platform/core_host.dart';

/// One identity restorable from a backup file.
class RestorableIdentity {
  final String callsign;

  /// The licensed callsign this identity transmitted under, or empty.
  ///
  /// Carried because a restore re-derives everything else from the nsec
  /// (XPRS.md 3: the derived callsign IS a function of the key) but cannot
  /// re-derive this one: an issued callsign has no arithmetic relationship to
  /// any key (XPRS.md 6.4.2). Without it, restoring a backup would silently
  /// put a licensed operator back on the air under an `X1`.
  final String licenceCallsign;

  /// Every issued callsign the identity held (one per jurisdiction), the
  /// active one among them. Empty in a backup written before a profile could
  /// hold several; [licenceCallsign] alone is then the list.
  final List<String> licenceCallsigns;
  final String npub;
  final String nsec;
  final String nickname;
  final int createdAt;
  const RestorableIdentity({
    required this.callsign,
    required this.npub,
    required this.nsec,
    required this.nickname,
    required this.createdAt,
    this.licenceCallsign = '',
    this.licenceCallsigns = const [],
    this.label = '',
  });

  /// The longer label the profile moved to (IwiProfile.label), or empty.
  final String label;

  /// The entry as the backup file holds it.
  Map<String, dynamic> toJson() => {
        'callsign': callsign,
        if (licenceCallsign.isNotEmpty) 'licenceCallsign': licenceCallsign,
        if (licenceCallsigns.isNotEmpty) 'licenceCallsigns': licenceCallsigns,
        if (label.isNotEmpty) 'label': label,
        'npub': npub,
        'nsec': nsec,
        'nickname': nickname,
        'createdAt': createdAt,
      };

  factory RestorableIdentity.ofProfile(IwiProfile p) => RestorableIdentity(
        callsign: p.callsign,
        licenceCallsign: p.licenceCallsign,
        licenceCallsigns: p.heldLicences,
        label: p.label,
        npub: p.npub,
        nsec: p.nsec,
        nickname: p.nickname,
        createdAt: p.createdAt,
      );

  factory RestorableIdentity.fromJson(Map<String, dynamic> j) => RestorableIdentity(
        callsign: (j['callsign'] as String?) ?? '',
        licenceCallsign: (j['licenceCallsign'] as String?) ?? '',
        licenceCallsigns: [
          for (final c in (j['licenceCallsigns'] as List?) ?? const [])
            if (c is String && c.trim().isNotEmpty) c.trim().toUpperCase(),
        ],
        label: (j['label'] as String?) ?? '',
        npub: (j['npub'] as String?) ?? '',
        nsec: (j['nsec'] as String?) ?? '',
        nickname: (j['nickname'] as String?) ?? '',
        createdAt: (j['createdAt'] as num?)?.toInt() ??
            DateTime.now().millisecondsSinceEpoch,
      );
}

/// Thrown by [IdentityBackup.readBackup] when the file is encrypted and the
/// passphrase is missing or wrong (or the file is corrupt).
class BadPassphrase implements Exception {
  final String message;
  const BadPassphrase(this.message);
  @override
  String toString() => message;
}

class IdentityBackup {
  IdentityBackup._();
  static final IdentityBackup instance = IdentityBackup._();

  static const String _fileName = 'identity-backup.json';
  static const String _oldPrefix = 'identity-backup-old-';
  static const int _kdfIters = 120000;

  /// Tests: the directory to use, and whether it counts as shared storage.
  @visibleForTesting
  String? debugDir;
  @visibleForTesting
  bool? debugShared;

  /// What the file held when it was last read or written in this run, so a
  /// profile save derives no second key, and a change of passphrase still
  /// knows what the old one protected. Only a write uses it: reading always
  /// asks the file, so a wrong passphrase is always refused.
  String? _knownRaw;
  List<RestorableIdentity> _known = const [];

  bool get _isAndroid => platform.platformName() == 'android';

  /// True where the backup lives in storage other apps can read (Android
  /// shared storage): there it is written only when a passphrase is set.
  bool get requiresPassphrase => debugShared ?? _isAndroid;

  /// Directory for the backup, or null when it isn't reachable (e.g. Android
  /// all-files-access not granted yet). Creates it when [create] is true.
  Future<String?> backupDir({bool create = false}) async {
    if (debugDir != null) return debugDir;
    if (_isAndroid) {
      if (!await CoreHost.hasAllFilesAccess()) {
        return null;
      }
      for (final root in const ['/storage/emulated/0', '/sdcard']) {
        if (!await fs.directory(root).exists()) continue;
        final d = fs.directory('$root/XPRS');
        if (await d.exists()) return d.path;
        if (create) {
          try {
            await d.create(recursive: true);
            return d.path;
          } catch (_) {
            return null;
          }
        }
      }
      return null;
    }
    final home = platform.homeDir();
    if (home == null || home.isEmpty) return null;
    final d = fs.directory('$home/.config/xprs');
    if (create && !await d.exists()) {
      try {
        await d.create(recursive: true);
      } catch (_) {
        return null;
      }
    }
    return d.path;
  }

  Future<File?> _file({bool create = false}) async {
    final dir = await backupDir(create: create);
    if (dir == null) return null;
    return fs.file('$dir/$_fileName');
  }

  /// Human-readable path of the backup file (for the UI), or null if unreachable.
  Future<String?> backupPath() async => (await _file())?.path;

  /// True when a backup file exists and is reachable.
  Future<bool> backupExists() async {
    final f = await _file();
    return f != null && await f.exists();
  }

  /// True when the existing backup is passphrase-encrypted.
  Future<bool> isEncrypted() async {
    final f = await _file();
    if (f == null || !await f.exists()) return false;
    try {
      final raw = jsonDecode(await f.readAsString());
      return raw is Map && raw['encrypted'] == true;
    } catch (_) {
      return false;
    }
  }

  /// Mirror the identity subset of [profiles] to the survives-uninstall file,
  /// beside the identities already in it. [forget] names (by npub) the ones
  /// deleted for good, the only entries ever taken out.
  /// Best-effort: never throws. A missing permission / unreachable path is a
  /// silent no-op so profile saves are never blocked.
  ///
  /// Called through ProfileService.backUpIdentities, which knows what was
  /// deleted.
  Future<void> backupAll(List<IwiProfile> profiles,
      {String passphrase = '', Set<String> forget = const {}}) {
    // One write at a time: two at start-up shared the .tmp, and the second
    // rename found it gone (server 1.2.0 on the Pi, 2026-12-10).
    final run =
        _writing.then((_) => _backupAll(profiles, passphrase, forget));
    _writing = run;
    return run;
  }

  Future<void> _writing = Future<void>.value();

  Future<void> _backupAll(List<IwiProfile> profiles, String passphrase,
      Set<String> forget) async {
    try {
      if (profiles.isEmpty) return;
      if (requiresPassphrase && passphrase.isEmpty) {
        await _removePlaintext({for (final p in profiles) p.npub, ...forget});
        return;
      }
      final f = await _file(create: true);
      if (f == null) return;

      // A locked encrypted profile carries no key in memory: its entry in the
      // file stays as it is, like that of an identity not on this device.
      final identities = [
        for (final p in profiles)
          if (p.nsec.isNotEmpty) RestorableIdentity.ofProfile(p),
      ];
      final have = {for (final i in identities) i.npub};

      String? before;
      var opened = true;
      if (await f.exists()) {
        // A file that is there and cannot be read ends this write: nothing
        // is replaced unseen.
        before = await f.readAsString();
        try {
          final held = before == _knownRaw
              ? _known
              : await _identitiesIn(before, passphrase);
          for (final e in held) {
            if (!have.contains(e.npub) && !forget.contains(e.npub)) {
              identities.add(e);
            }
          }
        } on BadPassphrase {
          opened = false;
        }
      }
      if (identities.isEmpty) return;
      final list = [for (final i in identities) i.toJson()];
      final Map<String, dynamic> payload = passphrase.isNotEmpty
          ? await _encrypt(jsonEncode({'profiles': list}), passphrase)
          : {'encrypted': false, 'profiles': list};
      payload['version'] = 1;
      payload['savedAt'] = DateTime.now().toUtc().toIso8601String();
      final raw = jsonEncode(payload);
      if (before != null && !opened) await _keepOld(f, before);
      final tmp = fs.file('${f.path}.tmp');
      await tmp.writeAsString(raw, flush: true);
      await tmp.rename(f.path);
      _knownRaw = raw;
      _known = identities;
    } catch (e) {
      LogService.instance.add('IdentityBackup: backup failed: $e');
    }
  }

  /// Copy a backup this passphrase does not open beside the new one: it may
  /// hold the only copy of somebody's keys. Named by its content, so the same
  /// file is kept once.
  Future<void> _keepOld(File f, String raw) async {
    final id = crypto.sha256.convert(utf8.encode(raw)).toString();
    final old = fs.file('${f.parent.path}/$_oldPrefix${id.substring(0, 12)}.json');
    await old.writeAsString(raw, flush: true);
    LogService.instance.add('IdentityBackup: kept the earlier backup as ${old.path}');
  }

  /// Delete a plaintext backup an older build left in shared storage, once
  /// every identity in it is in [accounted] (on this device, or deleted by
  /// the person). One that still holds another identity stays until it is
  /// restored or a passphrase is set, which writes them all encrypted. An
  /// encrypted file is kept: it exposes nothing and may be the only copy.
  Future<void> _removePlaintext(Set<String> accounted) async {
    final f = await _file();
    if (f == null || !await f.exists() || await isEncrypted()) return;
    try {
      final held = await _identitiesIn(await f.readAsString(), '');
      if (held.any((e) => !accounted.contains(e.npub))) return;
      await f.delete();
      LogService.instance.add('IdentityBackup: removed plaintext backup ${f.path}');
    } catch (e) {
      LogService.instance.add('IdentityBackup: could not remove ${f.path}: $e');
    }
  }

  /// Read the backed-up identities, those of earlier backups kept beside the
  /// file included. Returns [] when there is no backup. Throws
  /// [BadPassphrase] when [passphrase] (wrong or missing) opens none of them.
  Future<List<RestorableIdentity>> readBackup({String passphrase = ''}) async {
    final f = await _file();
    if (f == null || !await f.exists()) return const [];
    final found = <String, RestorableIdentity>{};
    BadPassphrase? refused;
    var opened = false;
    final files = <File>[f];
    await for (final e in f.parent.list()) {
      if (e is File && e.basename.startsWith(_oldPrefix)) files.add(e);
    }
    for (final file in files) {
      try {
        final text = await file.readAsString();
        final held = await _identitiesIn(text, passphrase);
        for (final i in held) {
          found.putIfAbsent(i.npub, () => i);
        }
        if (file.path == f.path) {
          _knownRaw = text;
          _known = held;
        }
        opened = true;
      } on BadPassphrase catch (e) {
        refused ??= e;
      }
    }
    if (!opened && refused != null) throw refused;
    return found.values.toList();
  }

  /// The identities in the text of one backup file. Throws [BadPassphrase]
  /// when it is corrupt or [passphrase] does not open it.
  Future<List<RestorableIdentity>> _identitiesIn(
      String text, String passphrase) async {
    final List<dynamic> entries;
    try {
      final raw = (jsonDecode(text) as Map).cast<String, dynamic>();
      if (raw['encrypted'] == true) {
        if (passphrase.isEmpty) {
          throw BadPassphrase(tr('profile.backup.restore.protected'));
        }
        final inner = jsonDecode(await _decrypt(raw, passphrase)) as Map;
        entries = inner['profiles'] as List;
      } else {
        entries = raw['profiles'] as List;
      }
    } on BadPassphrase {
      rethrow;
    } catch (_) {
      throw BadPassphrase(tr('profile.backup.restore.corrupt'));
    }
    return [
      for (final m in entries.whereType<Map>())
        RestorableIdentity.fromJson(m.cast<String, dynamic>()),
    ];
  }

  // ── crypto: AES-256-GCM with a PBKDF2-HMAC-SHA256 key ────────────────────
  // PBKDF2 at this iteration count is long pure-Dart work, and backupAll runs
  // on every boot and profile save, so both
  // directions go through offThread() (a worker isolate; inline on web).
  Future<Map<String, dynamic>> _encrypt(String plaintext, String passphrase) =>
      offThread(_encryptJob, [plaintext, passphrase, _randomBytes(16)]);

  Future<String> _decrypt(Map<String, dynamic> raw, String passphrase) async {
    try {
      return await offThread(_decryptJob, [Map<String, dynamic>.of(raw), passphrase]);
    } catch (_) {
      throw BadPassphrase(tr('profile.backup.restore.wrong'));
    }
  }

  List<int> _randomBytes(int n) {
    final r = Random.secure();
    return List<int>.generate(n, (_) => r.nextInt(256));
  }
}

Future<SecretKey> _deriveKey(String passphrase, List<int> salt, int iters) {
  final pbkdf2 = Pbkdf2(
    macAlgorithm: Hmac.sha256(),
    iterations: iters,
    bits: 256,
  );
  return pbkdf2.deriveKey(
    secretKey: SecretKey(utf8.encode(passphrase)),
    nonce: salt,
  );
}

/// offThread() entry point: [plaintext, passphrase, salt].
Future<Map<String, dynamic>> _encryptJob(List<Object> args) async {
  final plaintext = args[0] as String;
  final salt = args[2] as List<int>;
  final key = await _deriveKey(
      args[1] as String, salt, IdentityBackup._kdfIters);
  final algo = AesGcm.with256bits();
  final nonce = algo.newNonce();
  final box = await algo.encrypt(
    utf8.encode(plaintext),
    secretKey: key,
    nonce: nonce,
  );
  return {
    'encrypted': true,
    'kdf': {
      'algo': 'pbkdf2-hmac-sha256',
      'iters': IdentityBackup._kdfIters,
      'salt': base64Encode(salt),
    },
    'iv': base64Encode(nonce),
    'mac': base64Encode(box.mac.bytes),
    'ct': base64Encode(box.cipherText),
  };
}

/// offThread() entry point: [raw backup map, passphrase]. Throws on a wrong
/// passphrase or a corrupt file.
Future<String> _decryptJob(List<Object> args) async {
  final raw = args[0] as Map<String, dynamic>;
  final kdf = (raw['kdf'] as Map).cast<String, dynamic>();
  final salt = base64Decode(kdf['salt'] as String);
  final iters = (kdf['iters'] as num?)?.toInt() ?? IdentityBackup._kdfIters;
  final key = await _deriveKey(args[1] as String, salt, iters);
  final algo = AesGcm.with256bits();
  final box = SecretBox(
    base64Decode(raw['ct'] as String),
    nonce: base64Decode(raw['iv'] as String),
    mac: Mac(base64Decode(raw['mac'] as String)),
  );
  final clear = await algo.decrypt(box, secretKey: key);
  return utf8.decode(clear);
}
