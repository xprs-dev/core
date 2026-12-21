// =============================================================================
// app_release_mirror.dart — the Linux servers (and any always-on archive)
// keep the newest app releases from xprs.dev, and every other device updates
// from them over Reticulum instead of the web (docs/updates.md 4, 5).
//
// The web stays the way a release ENTERS: a server reads the xprs.dev feed
// at start, every hour and when an uplink comes up, as before, so a new
// release reaches the servers within the hour without anybody copying files
// by hand. What changes is where everybody else gets the bytes:
//
//   1. [AppReleaseMirror] downloads every artifact of the newest releases it
//      does not hold, checks it against the feed's SHA-256, keeps the two
//      newest versions of each channel and deletes the rest. It serves the
//      files by digest (XprsFileServer: Reticulum pieces, HTTP ranges,
//      Bluetooth) and says, signed as itself, that it holds each one: a
//      `t:file f:<station> file: size: name:<asset> tag:update` record
//      (XPRS.md 7.7.1, 12.9.2), kept in its own archive and left with its
//      archives. No new wire word: the asset name carries the version.
//   2. [AppReleaseFinder] is the other side, on a phone or a desktop: it asks
//      the archives it knows `cmd:history kind:file only:<archive>` (12.6),
//      reads the update records they hold, and fetches the bytes by digest
//      from those holders (XprsFileCatalog.fetch: pieces from several at
//      once, to disk, resumable). The xprs.dev feed is still read when the
//      device can reach it; whichever names the newer version wins.
//
// Trust is the publisher's signature, carried unchanged, as for the
// firmware (firmware_mirror.dart). The feed carries one `t:file tag:update`
// description per file, signed by the project's publisher key (X1WATT,
// kXprsFirmwarePublisherKey) by the firmware repository's signer and
// secret (its app-releases.yml), copied into the feed by the site's sync
// (app docs/updates.md 4.1). A server believes a file of the feed only
// when a description verifies and names its digest, size and name; it keeps
// those descriptions in its archive and leaves them with its archives,
// beside its own record that it holds the bytes. So:
//
//   3. A server also learns from the other servers: each pass it asks the
//      archives for the publisher's descriptions and the holders' records,
//      and fetches a newer signed release from a server that holds it,
//      verifying the digest the signature names. A release reaches every
//      server even when only one of them could read xprs.dev, or when one
//      was given the files by hand: the signature is what counts, never
//      where the bytes came from. The two newest per channel are kept.
//   4. A phone or a desktop believes a version from the archives when the
//      publisher signed it. Android still checks the APK's signing key
//      before installing; a release no signature names (servers before
//      this, a feed written without the key) is offered on Android only.
//
// A record of a holder says where bytes are, never what they are.
//
// Memory (performance.md 8.9): downloads stream to disk, hashes run on a
// worker, pruning reads names, nothing reads a whole file.
// =============================================================================
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:hex/hex.dart';
import 'package:http/http.dart' as http;

import '../../platform/core_host.dart';
import '../../platform/fs.dart';
import '../../profile/device_identity.dart';
import '../../profile/profile_service.dart';
import '../../profile/storage_paths.dart' show xprsRootStorage;
import '../background_service.dart';
import '../flash/flash_catalog_io.dart' show flashSha256OfFile;
import '../folders/disk_folder.dart' show DiskFolderSource;
import '../log_service.dart';
import '../preferences_service.dart';
import '../reticulum/rns_service.dart';
import '../xprs/xprs_archive.dart';
import '../xprs/xprs_archivers_known.dart';
import '../xprs/xprs_fetch.dart';
import '../xprs/xprs_file_catalog.dart';
import '../xprs/xprs_files.dart';
import '../xprs/xprs_folder.dart';
import '../xprs/xprs_fw_folder.dart'
    show kXprsFirmwarePublisher, kXprsFirmwarePublisherKey;
import '../xprs/xprs_history_server.dart';
import '../xprs/xprs_packet.dart';
import '../xprs/xprs_publisher.dart';
import '../xprs/xprs_sig.dart';
import '../xprs/xprs_vocab.dart' show xprsNowTs;
import 'update_models.dart';

/// The `tag:` of an update record: a value of an existing key (7.7.1).
const String kAppUpdateTag = 'update';

/// Who signs the releases: the project's publisher, the key that signs the
/// firmware folder (one key, pinned in every build).
const String kAppReleasePublisher = kXprsFirmwarePublisher;
const String kAppReleasePublisherKey = kXprsFirmwarePublisherKey;

/// The key descriptions must verify against (hex, x-only); a test signs
/// with a key of its own.
String appReleasePublisherKeyHex = kAppReleasePublisherKey;

Uint8List get _publisherPub =>
    Uint8List.fromList(HEX.decode(appReleasePublisherKeyHex));

/// The publisher's description of one release file, if [wire] is one: a
/// `t:file f:<publisher> tag:update` naming a release asset, verified
/// against [pub]. Pure.
XprsPacket? appReleaseDescription(String wire, Uint8List pub) {
  final p = XprsPacket.parse(wire);
  if (p == null || p.type != 'file' || p['d'] != null || p['kind'] != null) {
    return null;
  }
  if ((p['f'] ?? '').toUpperCase() != kAppReleasePublisher) return null;
  if ((p['tag'] ?? '') != kAppUpdateTag) return null;
  if (versionFromAssetName(p['name'] ?? '') == null) return null;
  if (xprsFileShaOf(p['file'] ?? '') == null) return null;
  if (xprsVerify(p, pub) != XprsSigState.verified) return null;
  return p;
}

/// The files of [r] the publisher signed, digest -> signed wire, from a
/// feed document's `wires` (written beside `assets` by the site's sync).
/// A wire counts when it verifies against [pub] and names one of [r]'s
/// assets by the same digest, size and name. Pure.
Map<String, String> appReleaseSignedAssets(
    Map<String, dynamic> doc, ReleaseInfo r, Uint8List pub) {
  final wires = doc['wires'];
  if (wires is! List) return const {};
  final bySha = {for (final a in r.assets) a.sha256.toLowerCase(): a};
  final out = <String, String>{};
  for (final w in wires) {
    if (w is! String) continue;
    final p = appReleaseDescription(w, pub);
    if (p == null) continue;
    final sha = xprsFileShaOf(p['file'] ?? '')!;
    final a = bySha[sha];
    if (a == null || xprsBytesOf(p['size']) != a.size || p['name'] != a.name) {
      continue;
    }
    out[sha] = w;
  }
  return out;
}

/// One artifact this station holds.
class HeldArtifact {
  HeldArtifact(
      {required this.name,
      required this.shaHex,
      required this.size,
      required this.path,
      this.saidMs = 0,
      this.wire = ''});
  final String name;
  final String shaHex;
  final int size;
  final String path;

  /// The publisher's signed description of it, '' when none was seen.
  String wire;

  /// When its record was last left with the archives.
  int saidMs;

  String get version => versionFromAssetName(name) ?? '';
  String get ext {
    final n = name.toLowerCase();
    if (n.endsWith('.tar.gz')) return 'gz';
    final dot = n.lastIndexOf('.');
    return dot < 0 ? 'bin' : n.substring(dot + 1);
  }

  Map<String, Object?> toJson() => {
        'sha256': shaHex,
        'size': size,
        'said': saidMs,
        if (wire.isNotEmpty) 'wire': wire,
      };
}

/// Which versions stay: the [keep] newest of each channel (a stable and a
/// beta are judged apart, so a run of betas never pushes the stable out).
/// Pure, for the tests.
Set<String> appReleaseVersionsToKeep(Iterable<String> versions, {int keep = 2}) {
  final stable = <String>[], beta = <String>[];
  for (final v in versions.toSet()) {
    if (v.isEmpty) continue;
    (isBetaVersion(v) ? beta : stable).add(v);
  }
  int newestFirst(String a, String b) => compareSemver(b, a);
  stable.sort(newestFirst);
  beta.sort(newestFirst);
  return {...stable.take(keep), ...beta.take(keep)};
}

class AppReleaseMirror extends BackgroundService {
  AppReleaseMirror._()
      : super(
          id: 'update.mirror',
          name: 'Update mirror',
          interval: pollInterval,
          description: 'Keeps the newest XPRS releases from xprs.dev and '
              'offers them over Reticulum, so devices update from here.',
        );
  static final AppReleaseMirror instance = AppReleaseMirror._();

  /// The feed is read every hour: a release reaches the servers within the
  /// hour (the firmware mirror's cadence on an always-on archive). One small
  /// document an hour on a machine that is always on costs nothing.
  static const Duration pollInterval = Duration(hours: 1);

  /// Versions kept per channel.
  static const int keepPerChannel = 2;

  /// A holder record is said again after this, before archives forget it
  /// (12.9.2: soft state).
  static const Duration sayEvery = Duration(hours: 20);

  static const String defaultFeedBase = 'https://xprs.dev/updates';

  /// On for a server whatever the preferences say (its host sets it).
  bool always = false;

  /// On when asked for, on for every always-on archive, and on a server.
  bool get enabled {
    if (always) return true;
    final p = PreferencesService.instanceSync;
    if (p == null) return false;
    return p.updateMirrorEnabled || p.xprsAlwaysOn;
  }

  String feedBase = defaultFeedBase;

  // ── seams ──────────────────────────────────────────────────────────────
  Future<String?> Function(String url)? fetchText;
  Future<bool> Function(String url, String path)? download;
  Future<String> Function(String path)? hashFile;
  Future<String> Function()? dirOf;
  void Function(HeldArtifact a)? hold;

  /// Signs and keeps this station's records; returns the wires to deposit.
  List<String> Function(List<HeldArtifact> said)? sign;

  /// Keeps a publisher's description in this station's archive, so it
  /// answers `cmd:history kind:file only:<publisher>`.
  void Function(String wire)? keepWire;

  /// The signed releases the other archives know (AppReleaseFinder).
  Future<List<ReleaseInfo>> Function()? learn;

  /// [a]'s bytes into [dir] from the servers that hold it; the path.
  Future<String?> Function(ReleaseAsset a, String dir)? fetchFrom;
  void Function(List<String> wires)? deposit;
  int Function()? nowMs;

  // ── state, for /api/update/mirror ──────────────────────────────────────
  final Map<String, HeldArtifact> held = {}; // name -> artifact
  int ticks = 0, downloaded = 0, refused = 0, failed = 0, said = 0, pruned = 0;

  /// Files fetched from another server because the publisher signed them.
  int learned = 0;
  String? lastError;
  DateTime? lastTick;
  bool _ticking = false;
  bool _feedMissed = false;
  StreamSubscription<void>? _upSub;
  DiskFolderSource? _served;

  int get _now => (nowMs ?? () => DateTime.now().millisecondsSinceEpoch)();

  /// The path of a held artifact with digest [shaHex], or null.
  String? pathForSha(String shaHex) {
    final s = shaHex.toLowerCase();
    for (final a in held.values) {
      if (a.shaHex == s) return a.path;
    }
    return null;
  }

  bool holds(String shaHex) => pathForSha(shaHex) != null;

  @override
  Future<void> onStart() async {
    if (!enabled) return;
    try {
      await restore();
    } catch (e) {
      lastError = 'restore: $e';
    }
    unawaited(_read());
    // A read that found no web is tried again when an uplink comes up,
    // never on a clock of its own (architecture.md, "Change arrives as an
    // event").
    _upSub ??= RnsService.instance.uplinkUps.listen((_) {
      if (_feedMissed) unawaited(_read());
    });
  }

  @override
  Future<void> onStop() async {
    await _upSub?.cancel();
    _upSub = null;
  }

  @override
  Future<void> onTick() => _read();

  /// One read of the feed now, as at start (the switches apply: off, or
  /// updates over Reticulum only, and nothing is read).
  Future<void> readNow() => _read();

  Future<void> _read() async {
    if (!enabled || _ticking) return;
    // A device set to update over Reticulum only never reads xprs.dev; it
    // still serves what it holds and learns from the other archives. A
    // server ([always]) reads the feed: that is how a release enters.
    final web = always ||
        !(PreferencesService.instanceSync?.updateReticulumOnly ?? false);
    _ticking = true;
    try {
      await tick(web: web);
    } finally {
      _ticking = false;
    }
  }

  static const String _digestFile = '.digests.json';

  /// Serve what is on disk at once, without the web: the digests were
  /// written by this station after it verified each file.
  Future<int> restore() async {
    final dir = await (dirOf ?? _defaultDir)();
    final f = fs.file('$dir/$_digestFile');
    if (!await f.exists()) return 0;
    Map<String, dynamic> doc;
    try {
      doc = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
    } catch (_) {
      return 0;
    }
    var n = 0;
    for (final e in doc.entries) {
      final v = e.value;
      if (v is! Map) continue;
      final path = '$dir/${e.key}';
      final size = (v['size'] as num?)?.toInt() ?? 0;
      final file = fs.file(path);
      if (!await file.exists() || await file.length() != size) continue;
      final a = HeldArtifact(
          name: e.key,
          shaHex: '${v['sha256']}'.toLowerCase(),
          size: size,
          path: path,
          saidMs: (v['said'] as num?)?.toInt() ?? 0,
          wire: '${v['wire'] ?? ''}');
      if (a.wire.isNotEmpty &&
          appReleaseDescription(a.wire, _publisherPub) == null) {
        a.wire = '';
      }
      if (a.version.isEmpty || a.shaHex.length != 64) continue;
      held[a.name] = a;
      (hold ?? _hold)(a);
      n++;
    }
    if (n > 0) {
      LogService.instance.add('update mirror: serving $n file(s) from disk');
      if (hold == null) await _serveDir(dir);
    }
    return n;
  }

  Future<void> _saveDigests(String dir) async {
    try {
      await fs.file('$dir/$_digestFile').writeAsString(
          jsonEncode({for (final a in held.values) a.name: a.toJson()}));
    } catch (_) {}
  }

  /// One pass: read the feed (unless [web] is false), learn what the other
  /// archives hold that the publisher signed, fetch what is missing of the
  /// versions kept, delete the rest, serve, and say what is held.
  Future<void> tick({bool web = true}) async {
    ticks++;
    lastTick = DateTime.now();
    final dir = await (dirOf ?? _defaultDir)();
    final pub = _publisherPub;
    final releases = <ReleaseInfo>[];
    final signedOf = <String, Map<String, String>>{}; // version -> sha -> wire
    final unsigned = <String>{}; // versions whose feed carries no wires
    var reached = false;
    for (final ch in web ? const ['stable.json', 'beta.json'] : const <String>[]) {
      final text = await (fetchText ?? _fetchText)('$feedBase/$ch');
      if (text == null) continue;
      reached = true;
      try {
        final doc = jsonDecode(text) as Map<String, dynamic>;
        final r = ReleaseInfo.fromFeed(doc, baseUrl: feedBase);
        if (r.version.isEmpty) continue;
        releases.add(r);
        // A feed written with the key carries `wires`: then only what they
        // sign is fetched. One written without (before the key, or a sync
        // without the secret) is believed as before, on the web's word.
        if (doc['wires'] is List) {
          (signedOf[r.version] ??= {})
              .addAll(appReleaseSignedAssets(doc, r, pub));
        } else {
          unsigned.add(r.version);
        }
      } catch (_) {}
    }
    var problem = false;
    _feedMissed = web && !reached;
    if (_feedMissed) {
      lastError = 'feed unreachable';
      problem = true;
    }
    // What the other servers hold and the publisher signed.
    var found = <ReleaseInfo>[];
    try {
      found = await (learn ??
          () => AppReleaseFinder.instance.releases(signedOnly: true))();
    } catch (_) {}
    final keep = appReleaseVersionsToKeep([
      for (final a in held.values) a.version,
      for (final r in releases) r.version,
      for (final r in found) r.version,
    ], keep: keepPerChannel);
    // A held file the publisher signed gets the signature now (said again).
    for (final a in held.values) {
      final w = signedOf[a.version]?[a.shaHex] ??
          [
            for (final r in found)
              for (final x in r.assets)
                if (x.sha256 == a.shaHex && x.name == a.name) x.signedWire
          ].firstOrNull;
      if (w != null && w.isNotEmpty && a.wire != w) {
        a.wire = w;
        a.saidMs = 0;
      }
    }
    // Fetch what a kept version lacks, from the web.
    for (final r in releases) {
      if (!keep.contains(r.version)) continue;
      final signed = signedOf[r.version] ?? const <String, String>{};
      for (final a in r.assets) {
        final sha = a.sha256.toLowerCase();
        if (sha.length != 64 || a.size <= 0 || a.url.isEmpty) continue;
        if (!_safeName(a.name)) continue;
        if (held[a.name]?.shaHex == sha) continue;
        if (!unsigned.contains(r.version) && !signed.containsKey(sha)) {
          // The feed signs its files and this one is not among them.
          refused++;
          problem = true;
          lastError = 'not signed: ${a.name}';
          continue;
        }
        final path = '$dir/${a.name}';
        final tmp = '$path.part';
        final ok = await (download ?? _download)(a.url, tmp);
        if (!ok) {
          failed++;
          problem = true;
          lastError = 'download failed: ${a.name}';
          await _delete(tmp);
          continue;
        }
        final got = await (hashFile ?? _hash)(tmp);
        if (got != sha) {
          refused++;
          problem = true;
          lastError = 'digest mismatch: ${a.name}';
          await _delete(tmp);
          continue;
        }
        await fs.file(tmp).rename(path);
        downloaded++;
        final h = HeldArtifact(
            name: a.name,
            shaHex: sha,
            size: a.size,
            path: path,
            wire: signed[sha] ?? '');
        held[a.name] = h;
        (hold ?? _hold)(h);
        LogService.instance
            .add('update mirror: holding ${a.name} (${a.size} B)');
      }
    }
    // Fetch what a kept version lacks from the servers that hold it: only
    // what the publisher signed, checked against the digest it names.
    for (final r in found) {
      if (!keep.contains(r.version)) continue;
      for (final a in r.assets) {
        final sha = a.sha256.toLowerCase();
        if (!a.signed || sha.length != 64 || a.size <= 0) continue;
        if (!_safeName(a.name) || held[a.name]?.shaHex == sha) continue;
        String? got;
        try {
          got = await (fetchFrom ??
              (a, d) => AppReleaseFinder.instance.fetch(a, destDir: d))(a, dir);
        } catch (_) {}
        if (got == null) {
          failed++;
          problem = true;
          lastError = 'no server gave ${a.name}';
          continue;
        }
        final path = '$dir/${a.name}';
        if (await (hashFile ?? _hash)(got) != sha) {
          refused++;
          problem = true;
          lastError = 'digest mismatch: ${a.name}';
          await _delete(got);
          continue;
        }
        if (got != path) await fs.file(got).rename(path);
        learned++;
        final h = HeldArtifact(
            name: a.name, shaHex: sha, size: a.size, path: path, wire: a.signedWire);
        held[a.name] = h;
        (hold ?? _hold)(h);
        LogService.instance
            .add('update mirror: holding ${a.name} (${a.size} B), from a server');
      }
    }
    // Delete what no kept version names, and leftovers.
    final gone = [
      for (final a in held.values)
        if (!keep.contains(a.version)) a
    ];
    for (final a in gone) {
      held.remove(a.name);
      XprsFileServer.instance.drop(a.shaHex);
      await _delete(a.path);
      pruned++;
      LogService.instance.add('update mirror: deleted ${a.name}');
    }
    try {
      await for (final e in fs.directory(dir).list()) {
        final n = e.uri.pathSegments.last;
        if (n == _digestFile || held.containsKey(n)) continue;
        if (n.endsWith('.part')) {
          await e.delete();
        }
      }
    } catch (_) {}
    if (hold == null) await _serveDir(dir);
    // Say what is held: each record once, again before archives forget it.
    final now = _now;
    final due = [
      for (final a in held.values)
        if (now - a.saidMs >= sayEvery.inMilliseconds) a
    ];
    if (due.isNotEmpty) {
      // The publisher's descriptions, unchanged (12.9.1: a signed original
      // may be relayed by anyone), and this station's record that it holds
      // the bytes.
      final signed = [
        for (final a in due)
          if (a.wire.isNotEmpty) a.wire
      ];
      for (final w in signed) {
        (keepWire ?? (w) => XprsFileCatalog.instance.keep(w, pub))(w);
      }
      final wires = [...signed, ...(sign ?? _sign)(due)];
      if (wires.isNotEmpty) {
        (deposit ?? _deposit)(wires);
        for (final a in due) {
          a.saidMs = now;
        }
        said += due.length;
      }
    }
    await _saveDigests(dir);
    if (!problem) lastError = null;
  }

  Map<String, dynamic> statusJson() => {
        'enabled': enabled,
        'running': isRunning,
        'feed': feedBase,
        'ticks': ticks,
        'lastTick': lastTick?.toIso8601String(),
        'held': {for (final a in held.values) a.name: a.toJson()},
        'versions': appReleaseVersionsToKeep([for (final a in held.values) a.version],
                keep: keepPerChannel)
            .toList(),
        'downloaded': downloaded,
        'refused': refused,
        'failed': failed,
        'said': said,
        'pruned': pruned,
        'learned': learned,
        'signed': held.values.where((a) => a.wire.isNotEmpty).length,
        'error': lastError,
      };

  static bool _safeName(String n) =>
      versionFromAssetName(n) != null && !n.contains('/') && !n.contains('..');

  // ── device defaults ────────────────────────────────────────────────────
  static Future<String?> _fetchText(String url) async {
    try {
      final r = await http.get(Uri.parse(url)).timeout(const Duration(seconds: 30));
      return r.statusCode == 200 ? r.body : null;
    } catch (_) {
      return null;
    }
  }

  /// Streams [url] into [path]: the bytes go socket to disk, never whole in
  /// memory.
  static Future<bool> _download(String url, String path) async {
    final client = http.Client();
    try {
      final resp = await client
          .send(http.Request('GET', Uri.parse(url)))
          .timeout(const Duration(seconds: 60));
      if (resp.statusCode != 200) return false;
      final sink = fs.file(path).openWrite();
      await resp.stream.pipe(sink);
      return true;
    } catch (_) {
      return false;
    } finally {
      client.close();
    }
  }

  static Future<String> _hash(String path) =>
      BackgroundService.runOffThread(() => flashSha256OfFile(path));

  static Future<void> _delete(String path) async {
    try {
      final f = fs.file(path);
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }

  /// `<support>/updates` on a phone or a desktop, `<xprs data>/updates` on
  /// a server.
  static Future<String> _defaultDir() async {
    final base = await CoreHost.appSupportDir() ?? xprsRootStorage().basePath;
    final d = fs.directory('$base/updates');
    await d.create(recursive: true);
    return d.path;
  }

  static void _hold(HeldArtifact a) {
    XprsFileServer.instance.hold(XprsHeldFile(
        path: a.path, shaHex: a.shaHex, size: a.size, name: a.name, ext: a.ext));
    // A provider record with the piece list, so a downloader takes pieces
    // from every holder at once (RnsService._pieceListFor reads it off disk).
    final sha = Uint8List.fromList(HEX.decode(a.shaHex));
    unawaited(RnsService.instance.dhtPublish(sha).catchError((_) => 0));
  }

  Future<void> _serveDir(String dir) async {
    var s = _served;
    if (s == null) {
      s = DiskFolderSource(dir);
      _served = s;
      await s.scanAsync();
      RnsService.instance.addFileSource(s);
    } else {
      await s.scanAsync();
    }
  }

  /// This station's own record for each of [said], signed as the device
  /// that holds the bytes (its X3; a server whose profile is its X3 signs
  /// with its profile), kept in its own archive so it answers a
  /// `cmd:history kind:file only:<itself>`.
  static List<String> _sign(List<HeldArtifact> said) {
    final dev = DeviceIdentity.instance;
    final key = dev.ready ? dev.scalar : xprsProfileScalar();
    final self = dev.ready
        ? dev.callsign
        : (ProfileService.instance.activeProfile?.callsign ?? '');
    if (key == null || self.isEmpty) return const [];
    final ts = xprsNowTs();
    final out = <String>[];
    for (final a in said) {
      final p = xprsDescribeMember(
          self: self,
          entry: XprsFolderEntry(shaHex: a.shaHex, size: a.size, name: a.name),
          ts: ts,
          key: key,
          tag: kAppUpdateTag);
      if (p == null || p['name'] == null) continue;
      XprsArchive.instance.admit(p, bearer: 'rns', own: true);
      out.add(p.encode());
    }
    return out;
  }

  static void _deposit(List<String> wires) {
    final pub = XprsPublisher.instance;
    // The key binding first: an archive checks a record against it.
    pub.depositArchivers(
        [?pub.deviceIdentityWire(), ?pub.deviceReticulumWire(), ...wires],
        what: 'update');
  }
}

/// What every host starts, the app and the server alike. A server passes
/// [always]: it mirrors whatever its preferences say.
void startAppReleaseMirror({bool always = false, String? feedBase}) {
  final m = AppReleaseMirror.instance;
  m.always = always;
  if (feedBase != null && feedBase.isNotEmpty) m.feedBase = feedBase;
  final server = XprsHistoryServer.instance;
  final before = server.freelyServed;
  // A device asks for 60 MB and must not be refused as a heavy asker.
  server.freelyServed = (sha) => m.holds(sha) || (before?.call(sha) ?? false);
  if (m.enabled) unawaited(m.start());
}

// =============================================================================
// The device side
// =============================================================================

/// Releases as the archives know them, and the bytes from their holders.
class AppReleaseFinder {
  AppReleaseFinder._();
  static final AppReleaseFinder instance = AppReleaseFinder._();

  /// How many archives one look asks.
  static int maxStations = 4;

  /// How long one archive gets to answer the history ask.
  static Duration askWithin = const Duration(seconds: 25);

  // ── seams ──────────────────────────────────────────────────────────────
  List<String> Function()? stations;
  Future<void> Function(String station)? ask;
  List<XprsFileFound> Function(String station)? described;

  /// The publisher's verified update descriptions held here.
  List<XprsFileFound> Function()? signedDescribed;

  /// Asks [stations] for the publisher's descriptions.
  Future<void> Function(List<String> stations)? askPublisher;
  Future<String?> Function(XprsFileFound f, String destDir, List<String> first)?
      fetchFile;

  /// Who said they hold each digest, best first.
  final Map<String, List<String>> holdersOf = {};
  int looks = 0;
  String? lastLook;

  /// The archives to ask: the ones this station chose, then the always-on
  /// ones it knows, best equipped first. Never itself.
  static List<String> defaultStations() {
    final self = _bare(XprsArchive.instance.selfCallsign);
    final dev = DeviceIdentity.instance.ready
        ? DeviceIdentity.instance.callsign.toUpperCase()
        : '';
    final out = <String>[];
    void add(String c) {
      final v = _bare(c);
      if (v.isEmpty || v == self || v == dev || out.contains(v)) return;
      out.add(v);
    }

    for (final c in PreferencesService.instanceSync?.xprsArchivers ??
        const <String>[]) {
      add(c);
    }
    final known = xprsKnownArchivers().where((k) => !k.stale).toList()
      ..sort((a, b) {
        final m = b.markCount.compareTo(a.markCount);
        return m != 0 ? m : b.announcedMs.compareTo(a.announcedMs);
      });
    for (final k in known) {
      add(k.callsign);
    }
    return out;
  }

  /// The update records [station] holds, verified against its key.
  static List<XprsFileFound> defaultDescribed(String station) {
    final hex = RnsService.instance.pubkeyForCallsign(station);
    if (hex == null || hex.length != 64) return const [];
    return XprsFileCatalog.instance.described(
        station, Uint8List.fromList(HEX.decode(hex)),
        tag: kAppUpdateTag, name: (n) => versionFromAssetName(n) != null);
  }

  /// The publisher's update descriptions this station holds, verified.
  static List<XprsFileFound> defaultSignedDescribed() =>
      XprsFileCatalog.instance.described(kAppReleasePublisher, _publisherPub,
          tag: kAppUpdateTag, name: (n) => versionFromAssetName(n) != null);

  /// Every release the archives know of, newest first: one look at each
  /// archive (asked at once, each for [askWithin] at most), for the
  /// holders' records and for the publisher's signed descriptions. With
  /// [signedOnly], only files the publisher signed (a server, a desktop).
  Future<List<ReleaseInfo>> releases({bool signedOnly = false}) async {
    looks++;
    final list = (stations ?? defaultStations)().take(maxStations).toList();
    await Future.wait([
      for (final s in list)
        (ask ??
                (s) => XprsFetch.instance
                    .requestFiles(s, reason: 'updates', first: [s])
                    .then((_) {}))(s)
            .timeout(askWithin, onTimeout: () {})
            .catchError((_) {}),
    ]);
    // Then the publisher's descriptions, after: two asks of ours at one
    // archive at once and the second supersedes the replay of the first
    // (XprsHistoryServer, architecture.md "Two askers, one gate").
    if (list.isNotEmpty) {
      await (askPublisher ??
              (l) => XprsFetch.instance
                  .requestFiles(kAppReleasePublisher, reason: 'updates', first: l)
                  .then((_) {}))(list)
          .timeout(askWithin, onTimeout: () {})
          .catchError((_) {});
    }
    final signed = <String, XprsFileFound>{};
    for (final f in (signedDescribed ?? defaultSignedDescribed)()) {
      signed.putIfAbsent(f.shaHex, () => f);
    }
    final byVersion = <String, Map<String, ReleaseAsset>>{};
    holdersOf.clear();
    void add(String name, int size, String sha) {
      final v = versionFromAssetName(name);
      if (v == null) return;
      final w = signed[sha];
      // A holder's record must agree with the signature it claims.
      final ok = w != null && w.name == name && w.size == size;
      if (signedOnly && !ok) return;
      final had = byVersion[v]?[sha];
      if (had != null && had.signed) return;
      (byVersion[v] ??= {})[sha] = ReleaseAsset(
          name: name,
          url: '',
          size: size,
          sha256: sha,
          signedWire: ok ? w.wire : '');
    }

    for (final s in list) {
      for (final f in (described ?? defaultDescribed)(s)) {
        add(f.name, f.size, f.shaHex);
        if (versionFromAssetName(f.name) == null) continue;
        final h = holdersOf[f.shaHex] ??= [];
        if (!h.contains(s)) h.add(s);
      }
    }
    // A signed file no holder named here yet: the archives still name its
    // holders when it is fetched (m:try).
    for (final f in signed.values) {
      add(f.name, f.size, f.shaHex);
    }
    final out = [
      for (final e in byVersion.entries)
        ReleaseInfo(
            version: e.key,
            tagName: 'v${e.key}',
            name: 'XPRS ${e.key}',
            isPrerelease: isBetaVersion(e.key),
            assets: e.value.values.toList())
    ]..sort((a, b) => compareSemver(b.version, a.version));
    lastLook = '${list.length} archive(s), ${out.length} version(s), '
        '${holdersOf.length} file(s), ${signed.length} signed';
    LogService.instance.add('updates: asked $lastLook');
    return out;
  }

  /// The newest release of a channel among [found].
  static ReleaseInfo? newest(List<ReleaseInfo> found, {required bool prereleaseOk}) {
    ReleaseInfo? best;
    for (final r in found) {
      if (!prereleaseOk && r.isPrerelease) continue;
      if (best == null || compareSemver(r.version, best.version) > 0) best = r;
    }
    return best;
  }

  /// [asset]'s bytes into [destDir] from the stations that said they hold
  /// it, then the holders the archives name (`m:try`); the path once it
  /// arrived and matches its digest, else null.
  Future<String?> fetch(ReleaseAsset asset, {required String destDir}) async {
    final sha = asset.sha256.toLowerCase();
    if (sha.length != 64 || asset.size <= 0) return null;
    final first = [...?holdersOf[sha]];
    final asked = first.isNotEmpty
        ? first.first
        : ((stations ?? defaultStations)().firstOrNull ?? '');
    if (asked.isEmpty) return null;
    final f = XprsFileFound(
        publisher: asked,
        name: asset.name,
        tag: kAppUpdateTag,
        shaHex: sha,
        size: asset.size,
        tsMs: 0,
        wire: '');
    final got = await (fetchFile ??
        (f, d, first) => XprsFileCatalog.instance.fetch(f,
            destDir: d,
            first: first,
            // A holder that does not answer in a minute is left for the
            // next one; the transfer itself is sized to the file.
            acceptWithin: const Duration(seconds: 60),
            timeout: Duration(
                seconds: 600 + asset.size ~/ (20 * 1024))))(f, destDir, first);
    return got;
  }
}

/// The bare callsign of [c] (no SSID), upper case.
String _bare(String c) => c.trim().toUpperCase().split('-').first;
