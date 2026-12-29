// =============================================================================
// firmware_mirror.dart — every XPRS station that is not a board (a phone,
// the desktop, a Linux server) keeps the released station firmware and
// offers it on the mesh, so a board on a roof updates itself from whatever
// station is near it or reachable over Reticulum, and never from the web.
//
// One implementation for all of them: the app and the server both start
// [FirmwareMirrorService.instance]. A server is the best holder there is
// (always on, always on the internet, on the hubs): while this lived in
// the app only phones held images, and a board whose archives kept the
// descriptions but not the bytes found nobody to fetch from (2026-12-19,
// X3K9Y4 could not fetch 0.7.14).
//
// The chain (firmware/docs/plan-firmware-folders.md): a release puts the
// images on GitHub and, through the maintainer's app, publishes them as a
// folder the format can find -- an XFL1 listing and one signed `t:file`
// description per image (XPRS.md 7.7.3), signed by the project's firmware
// publisher key, written beside the images into docs/firmware.json. This
// service, on EVERY app:
//
//   1. reads that document over HTTPS (the one place the web is used);
//   2. believes a description only when it verifies against the publisher's
//      key, and a member only when a verified description names its digest
//      and size;
//   3. downloads each image it does not hold yet, verifies the digest, and
//      keeps the newest set (about 1.5 MB a board) under the support
//      directory;
//   4. serves them by digest over Reticulum (the same `xprs/files` lane the
//      owner folders use) and Bluetooth (`cmd:file`), so a station's
//      GET_FILE lands on bytes;
//   5. re-airs the publisher's signed descriptions on the local bearers,
//      the signed bytes unchanged with this station added to `via:` (4.9,
//      outside the signature), and deposits them with this station's
//      archivers (12.9.1: a signed original may be relayed by anyone), so
//      the archivers near every station hold the answer to
//      `cmd:history kind:file only:<publisher>`. The `via:` is how a board
//      that hears a description learns who holds the bytes: it asks the
//      stations named there for the image (firmware xfw.c, holder order).
//
// It signs nothing: the trust is the publisher's signature on each
// description, carried unchanged. It needs nobody to do anything: on by
// default, six-hourly, a few megabytes once per release.
//
// Pure where it can be: FirmwareFeed.parse is a function of the document and
// the key; the service's fetch, download, hold, air and deposit are injected,
// so the whole tick runs under test with no network.
// =============================================================================
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:file/file.dart' show Directory;
import 'package:hex/hex.dart';
import 'package:http/http.dart' as http;

import '../../platform/core_host.dart';
import '../../platform/fs.dart';
import '../../profile/storage_paths.dart' show xprsRootStorage;
import '../background_service.dart';
import '../flash/flash_catalog_io.dart' show flashSha256OfFile;
import '../folders/disk_folder.dart' show DiskFolderSource;
import '../log_service.dart';
import '../preferences_service.dart';
import '../reticulum/rns_service.dart';
import '../xprs/xprs_file_catalog.dart';
import '../xprs/xprs_files.dart';
import '../xprs/xprs_history_server.dart';
import '../xprs/xprs_folder.dart';
import '../xprs/xprs_fw_folder.dart'
    show kXprsFirmwarePublisher, kXprsFirmwarePublisherKey;
import '../xprs/xprs_packet.dart';
import '../xprs/xprs_publisher.dart';
import '../xprs/xprs_sig.dart';

// kXprsFirmwarePublisherKey lives in the core (xprs_fw_folder.dart).

/// One image of a channel, as the document and a verified description agree.
class FirmwareMember {
  const FirmwareMember(
      {required this.name,
      required this.shaHex,
      required this.size,
      required this.url,
      required this.wire});
  final String name; // <board>-<version>.bin
  final String shaHex;
  final int size;
  final String url;
  /// The publisher's signed `t:file` naming this member, verbatim.
  final String wire;
}

class FirmwareChannel {
  const FirmwareChannel(
      {required this.name, required this.wires, required this.members});
  final String name; // stable | beta
  /// Every wire of the channel that verified: the folder and its members.
  final List<String> wires;
  final List<FirmwareMember> members;
}

/// docs/firmware.json read with the publisher's key in hand.
class FirmwareFeed {
  const FirmwareFeed(this.channels, {this.dropped = 0});
  final List<FirmwareChannel> channels;
  /// Wires or members the document offered and this reader refused.
  final int dropped;

  /// A document to channels. Nothing is believed on the document's say-so:
  /// a wire is kept when it is a `t:file` that verifies against
  /// [publisherPub]; a member when a kept wire names its digest and size.
  static FirmwareFeed parse(Map<String, dynamic> doc, Uint8List publisherPub) {
    final out = <FirmwareChannel>[];
    var dropped = 0;
    for (final e in doc.entries) {
      final v = e.value;
      if (v is! Map || v['wires'] is! List) continue;
      final kept = <String>[];
      final bySha = <String, XprsPacket>{};
      for (final w in v['wires'] as List) {
        final p = w is String ? XprsPacket.parse(w) : null;
        if (p == null ||
            p.type != 'file' ||
            xprsVerify(p, publisherPub) != XprsSigState.verified) {
          dropped++;
          continue;
        }
        kept.add(w as String);
        final sha = xprsFileShaOf(p['file'] ?? '');
        if (sha != null && p['kind'] != 'folder') bySha[sha] = p;
      }
      final members = <FirmwareMember>[];
      for (final m in (v['members'] as List?) ?? const []) {
        if (m is! Map) continue;
        final sha = '${m['sha256'] ?? ''}'.toLowerCase();
        final size = (m['size'] as num?)?.toInt() ?? 0;
        final url = '${m['url'] ?? ''}';
        final desc = bySha[sha];
        if (desc == null ||
            xprsBytesOf(desc['size']) != size ||
            size <= 0 ||
            url.isEmpty) {
          dropped++;
          continue;
        }
        final name = desc['name'] ?? '${m['name'] ?? ''}';
        if (name.isEmpty || name.contains('/') || name.contains('..')) {
          dropped++;
          continue;
        }
        members.add(FirmwareMember(
            name: name, shaHex: sha, size: size, url: url, wire: desc.encode()));
      }
      if (kept.isNotEmpty) {
        out.add(FirmwareChannel(name: e.key, wires: kept, members: members));
      }
    }
    return FirmwareFeed(out, dropped: dropped);
  }
}

class FirmwareMirrorService extends BackgroundService {
  FirmwareMirrorService._()
      : super(
          id: 'firmware.mirror',
          name: 'Firmware mirror',
          interval: pollInterval,
          description: 'Keeps the released station firmware and offers it '
              'over Reticulum and Bluetooth, so stations update from here.',
        );
  static final FirmwareMirrorService instance = FirmwareMirrorService._();

  /// The clock ticks hourly; a phone or a desktop reads the feed every six
  /// hours (a release is rare, and what a tick produces is bytes a station
  /// asks for later), an always-on archive every hour. The archive is the
  /// holder boards on the internet find, and at six hours a release took up
  /// to six hours to reach a board through it (2026-12-19: the n5 server
  /// had to be restarted for X3K9Y4 to see 0.7.15 at once). One small
  /// document an hour on a machine that is always on costs nothing.
  static const Duration pollInterval = Duration(hours: 1);
  static const Duration personalEvery = Duration(hours: 6);

  /// Whether this tick reads the feed: always on an always-on archive,
  /// otherwise when [personalEvery] has passed since the last read.
  bool dueAt(DateTime now, {required bool alwaysOn}) =>
      alwaysOn ||
      lastTick == null ||
      now.difference(lastTick!) >= personalEvery - const Duration(minutes: 5);
  static const String feedUrl = 'https://xprs.dev/firmware/docs/firmware.json';

  // ── seams ──────────────────────────────────────────────────────────────
  /// The document's text, or null when the web is out of reach.
  Future<String?> Function(String url)? fetchText;
  /// Bytes of [url] into the file at [path]; true when it completed.
  Future<bool> Function(String url, String path)? download;
  /// sha256 hex of a file.
  Future<String> Function(String path)? hashFile;
  /// Where the images live (a directory path). Default: `<support>/firmware`.
  Future<String> Function()? dirOf;
  /// Offer a file by digest (both lanes).
  void Function(FirmwareMember m, String path)? hold;
  /// Put a wire on the local bearers, verbatim.
  Future<void> Function(String wire)? air;
  /// Leave wires with this station's archivers.
  void Function(List<String> wires)? deposit;
  /// Keeps a verified description in this station's archive (tests).
  void Function(String wire)? keep;
  /// The key descriptions must verify against (hex, x-only).
  String publisherKeyHex = kXprsFirmwarePublisherKey;

  bool get enabled =>
      PreferencesService.instanceSync?.firmwareMirrorEnabled ?? true;

  // ── state, for /api/firmware/mirror ────────────────────────────────────
  int ticks = 0, downloaded = 0, verifiedOk = 0, refused = 0, aired = 0, failed = 0;
  String? lastError;
  DateTime? lastTick;
  final Map<String, String> held = {}; // name -> sha
  DiskFolderSource? _source;
  bool _ticking = false;

  /// Serve the images already on disk as soon as the app starts, without the
  /// web. Holding used to happen only inside [tick], six hours apart and only
  /// once the feed was read: after a restart the mirror answered every
  /// `cmd:file` 404 ("not held") while it had the bytes, and a mirror that
  /// had lost the web never served again (bench 2026-12-06: TANK2 asked the
  /// C61 for the P1 image it held and every holder came back empty).
  @override
  Future<void> onStart() async {
    if (!enabled) return;
    try {
      await restore();
    } catch (e) {
      lastError = 'restore: $e';
    }
    // The first read at start, not six hours later: a server installed
    // today, or a phone that was off through a release, held nothing new
    // until its first period ended. One small document per start.
    unawaited(_read());
    // A read that found no web is tried again when an uplink comes up,
    // never on a clock of its own (architecture.md, "Change arrives as an
    // event").
    _upSub ??= RnsService.instance.uplinkUps.listen((_) {
      if (lastError == 'feed unreachable') unawaited(_read());
    });
  }

  StreamSubscription<void>? _upSub;

  /// The publisher's verified descriptions this station keeps (tests).
  List<XprsFileFound> Function()? kept;

  /// Hold every image on disk that a kept, verified description names with
  /// the same size and digest; the number held. The descriptions are the
  /// ones [tick] keeps in this station's archive, so this needs no web.
  Future<int> restore() async {
    final dir = await (dirOf ?? _defaultDir)();
    final described = kept?.call() ??
        XprsFileCatalog.instance.described(kXprsFirmwarePublisher,
            Uint8List.fromList(HEX.decode(publisherKeyHex)));
    var n = 0;
    for (final f in described) {
      if (held[f.name] == f.shaHex) continue;
      final path = '$dir/${f.name}';
      final file = fs.file(path);
      if (!await file.exists() || await file.length() != f.size) continue;
      if (await (hashFile ?? _hash)(path) != f.shaHex) continue;
      held[f.name] = f.shaHex;
      (hold ?? _hold)(
          FirmwareMember(
              name: f.name, shaHex: f.shaHex, size: f.size, url: '', wire: f.wire),
          path);
      n++;
    }
    if (n > 0) {
      LogService.instance.add('firmware mirror: serving $n image(s) from disk');
      if (hold == null) await _serveDir(dir);
    }
    return n;
  }

  @override
  Future<void> onTick() async {
    if (!dueAt(DateTime.now(),
        alwaysOn: PreferencesService.instanceSync?.xprsAlwaysOn ?? false)) {
      return;
    }
    await _read();
  }

  /// One read of the feed now, as at start (the switches apply: off, or
  /// updates over Reticulum only, and nothing is read).
  Future<void> readNow() => _read();

  /// One read now, whatever the clock says (start, an uplink back).
  Future<void> _read() async {
    if (!enabled || _ticking) return;
    // Updates over Reticulum only: no web read. What is on disk is still
    // held and served (restore).
    if (PreferencesService.instanceSync?.updateReticulumOnly ?? false) return;
    _ticking = true;
    try {
      await tick();
    } finally {
      _ticking = false;
    }
  }

  /// One pass: read, verify, fetch what is missing, prune, serve, re-air.
  Future<void> tick() async {
    ticks++;
    lastTick = DateTime.now();
    final text = await (fetchText ?? _fetchText)(feedUrl);
    if (text == null) {
      lastError = 'feed unreachable';
      return;
    }
    Map<String, dynamic> doc;
    try {
      doc = jsonDecode(text) as Map<String, dynamic>;
    } catch (e) {
      lastError = 'feed unreadable';
      return;
    }
    final key = Uint8List.fromList(HEX.decode(publisherKeyHex));
    // The signatures first, on the crypto worker: forty of them one after
    // another held the thread that draws for 400 ms (2026-12-29).
    await Future.wait([
      for (final v in doc.values)
        if (v is Map && v['wires'] is List)
          for (final w in v['wires'] as List)
            if (w is String)
              if (XprsPacket.parse(w) case final p?) xprsWarmVerdict(p, key),
    ]);
    final feed = FirmwareFeed.parse(doc, key);
    refused += feed.dropped;
    if (feed.channels.isEmpty) {
      lastError = 'nothing in the feed verified';
      return;
    }
    final dirPath = await (dirOf ?? _defaultDir)();
    final dir = fs.directory(dirPath);
    final wanted = <String, FirmwareMember>{};
    for (final c in feed.channels) {
      for (final m in c.members) {
        wanted[m.name] = m;
      }
    }
    // Fetch what is not here or not what it should be.
    for (final m in wanted.values) {
      final path = '${dir.path}/${m.name}';
      final f = fs.file(path);
      if (await f.exists() && held[m.name] == m.shaHex) continue;
      if (await f.exists() && await f.length() == m.size) {
        final sha = await (hashFile ?? _hash)(path);
        if (sha == m.shaHex) {
          held[m.name] = sha;
          continue;
        }
      }
      final tmp = '$path.part';
      final ok = await (download ?? _download)(m.url, tmp);
      if (!ok) {
        failed++;
        lastError = 'download failed: ${m.name}';
        try {
          await fs.file(tmp).delete();
        } catch (_) {}
        continue;
      }
      downloaded++;
      final sha = await (hashFile ?? _hash)(tmp);
      if (sha != m.shaHex) {
        refused++;
        lastError = 'digest mismatch: ${m.name}';
        try {
          await fs.file(tmp).delete();
        } catch (_) {}
        continue;
      }
      await fs.file(tmp).rename(path);
      held[m.name] = sha;
      verifiedOk++;
      LogService.instance.add('firmware mirror: holding ${m.name} (${m.size} B)');
    }
    // Prune what no channel names any more: one set per board, the newest.
    try {
      await for (final e in dir.list()) {
        if (e is Directory) continue;
        final n = e.uri.pathSegments.last;
        if (n.endsWith('.part') || !wanted.containsKey(n)) {
          held.remove(n);
          await e.delete();
        }
      }
    } catch (_) {}
    // Serve, on both lanes, and say so.
    final have = <FirmwareMember>[
      for (final m in wanted.values)
        if (held[m.name] == m.shaHex) m
    ];
    for (final m in have) {
      (hold ?? _hold)(m, '${dir.path}/${m.name}');
    }
    if (hold == null) await _serveDir(dir.path);
    final wires = <String>{for (final c in feed.channels) ...c.wires}.toList();
    // Kept in this station's own archive as well, so it answers a neighbour's
    // `cmd:history kind:file only:<publisher>` with the descriptions of what
    // it holds (XprsFileCatalog, 12.9.2): a phone with no web finds the
    // firmware through the phone that mirrors it.
    final pubKey = Uint8List.fromList(HEX.decode(publisherKeyHex));
    for (final w in wires) {
      (keep ?? (w) => XprsFileCatalog.instance.keep(w, pubKey))(w);
    }
    for (final w in wires) {
      await (air ?? _air)(w);
      aired++;
    }
    (deposit ?? _deposit)(wires);
    // A download that failed this tick stays visible until a tick in which
    // nothing failed: the next tick tries it again.
    if (lastError != null && !lastError!.startsWith('download failed') &&
        !lastError!.startsWith('digest mismatch')) {
      lastError = null;
    }
  }

  Map<String, dynamic> statusJson() => {
        'enabled': enabled,
        'running': isRunning,
        'ticks': ticks,
        'lastTick': lastTick?.toIso8601String(),
        'held': held,
        'downloaded': downloaded,
        'verified': verifiedOk,
        'refused': refused,
        'aired': aired,
        'failed': failed,
        'error': lastError,
      };

  // ── device defaults ────────────────────────────────────────────────────
  static Future<String?> _fetchText(String url) async {
    try {
      final r = await http.get(Uri.parse(url)).timeout(const Duration(seconds: 30));
      return r.statusCode == 200 ? r.body : null;
    } catch (_) {
      return null;
    }
  }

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

  /// `<support>/firmware` on a phone or the desktop (where it always was),
  /// `<xprs data>/firmware` on a server, which has no support directory.
  static Future<String> _defaultDir() async {
    final base = await CoreHost.appSupportDir() ?? xprsRootStorage().basePath;
    final d = fs.directory('$base/firmware');
    await d.create(recursive: true);
    return d.path;
  }

  static void _hold(FirmwareMember m, String path) {
    final dot = m.name.lastIndexOf('.');
    XprsFileServer.instance.hold(XprsHeldFile(
        path: path,
        shaHex: m.shaHex,
        size: m.size,
        name: m.name,
        ext: dot > 0 ? m.name.substring(dot + 1) : 'bin'));
  }

  Future<void> _serveDir(String dir) async {
    var s = _source;
    if (s == null) {
      s = DiskFolderSource(dir);
      _source = s;
      await s.scanAsync();
      RnsService.instance.addFileSource(s);
    } else {
      await s.scanAsync();
    }
  }

  /// The publisher's signed bytes, with this station named in `via:` so a
  /// board that hears them knows whom to ask for the image.
  static Future<void> _air(String w) => XprsPublisher.instance
      .publishWire(XprsPublisher.instance.relayedBy(w), verbatim: true)
      .then((_) {});

  static void _deposit(List<String> wires) =>
      XprsPublisher.instance.depositArchivers(wires, what: 'firmware');
}

/// What every host starts, the app and the server alike: the mirror, and
/// what it holds served to any board past the history budget (a board asks
/// for 1.5 MB and must not be refused as a heavy asker).
void startFirmwareMirror() {
  XprsHistoryServer.instance.freelyServed =
      (sha) => FirmwareMirrorService.instance.held.values.contains(sha);
  if (FirmwareMirrorService.instance.enabled) {
    unawaited(FirmwareMirrorService.instance.start());
  }
}
