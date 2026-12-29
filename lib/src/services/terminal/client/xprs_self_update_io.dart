/*
 * The `xprs` command keeps itself up to date (app/docs/plan-ssh.md, F;
 * updates.md 5.4), where nothing else does: in Termux, installed by hand
 * from one package. The desktop program carries its own copy and updates it.
 *
 * Nothing new travels: the archives hold the app releases and the
 * publisher's signed `t:file tag:update` descriptions (AppReleaseMirror).
 * This asks one for the descriptions over a Reticulum link, takes the newest
 * Termux package it can verify, reads it in parts into a file that a broken
 * line goes on from, and hands it to [install] when no session is open.
 *
 * Who signed counts, never who handed it over: a description must verify
 * against the pinned key, the bytes must hash to the digest it names, and
 * the version must be newer than this one.
 */
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:hex/hex.dart';

import '../../../util/this_program_io.dart';
import '../../station/station_api.dart';
import '../../updates/app_release_signed.dart';
import '../../updates/update_models.dart';
import '../../xprs/xprs_folder.dart' show xprsBytesOf, xprsFileShaOf;
import '../../xprs/xprs_packet.dart';
import 'xprs_rns_line_io.dart';

/// A version that can be fetched.
class XprsUpdate {
  final String version, ref, sha;
  final int size;
  const XprsUpdate(this.version, this.ref, this.sha, this.size);

  Map<String, Object> toJson() =>
      {'version': version, 'ref': ref, 'sha': sha, 'size': size};

  static XprsUpdate? fromJson(Object? j) =>
      j is Map && j['version'] is String && j['ref'] is String &&
              j['sha'] is String && j['size'] is int
          ? XprsUpdate(j['version'], j['ref'], j['sha'], j['size'])
          : null;

  /// No package of the command is near this; a larger one is not fetched.
  static const int maxSize = 32 << 20;

  /// A version without the number of a rebuild of it (`1.17.33-4`): a rebuild
  /// was put there by hand and is never replaced by its own release.
  static String base(String v) => v.replaceFirst(RegExp(r'-\d+$'), '');

  static bool newer(String v, String than) =>
      compareSemver(base(v), base(than)) > 0;

  /// The newest package among [wires] that [pub] signed and that is newer
  /// than [current]. Signatures are checked last: few names get that far.
  static XprsUpdate? pick(Iterable<String> wires, String current, Uint8List pub) {
    XprsUpdate? best;
    for (final w in wires) {
      final name = XprsPacket.parse(w)?['name'] ?? '';
      if (!name.endsWith(kTermuxSuffix)) continue;
      final v = versionFromAssetName(name);
      if (v == null || !newer(v, best?.version ?? current)) continue;
      final p = appReleaseDescription(w, pub);
      if (p == null) continue;
      final size = xprsBytesOf(p['size']);
      if (size <= 0 || size > maxSize) continue;
      best = XprsUpdate(v, p['file']!, xprsFileShaOf(p['file']!)!, size);
    }
    return best;
  }
}

class XprsSelfUpdate {
  /// The version that runs.
  final String version;

  /// Where what is known and the file are kept.
  final String dir;

  /// Installs the package at a path; null when done, else why not.
  final Future<String?> Function(String path) install;

  /// The hub whose archive is asked.
  final Uri hub;
  final Uint8List _pub;
  final int Function() _nowMs;

  XprsSelfUpdate(
      {required this.version,
      required this.dir,
      required this.install,
      Uri? hub,
      String publisherKeyHex = kAppReleasePublisherKey,
      int Function()? nowMs})
      : hub = hub ?? Uri.parse('wss://xprs.chat/rns'),
        _pub = Uint8List.fromList(HEX.decode(publisherKeyHex)),
        _nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  /// The one for the package this program was installed from ([package], set
  /// when it was compiled), or null where it does not update itself.
  static XprsSelfUpdate? of(String package, String version, String dir) {
    final prefix = Platform.environment['PREFIX'] ?? '';
    if (package != 'termux' ||
        version.isEmpty ||
        !prefix.endsWith('/com.termux/files/usr') ||
        !ThisProgram.now.folder.startsWith('$prefix/')) {
      return null;
    }
    return XprsSelfUpdate(
        version: version, dir: dir, install: (path) => _dpkg(prefix, path));
  }

  static Future<String?> _dpkg(String prefix, String path) async {
    try {
      final r = await Process.run('$prefix/bin/dpkg', ['-i', path]);
      if (r.exitCode == 0) return null;
      final said = '${r.stderr}'.trim().split('\n').last.trim();
      return said.isEmpty ? 'dpkg ended with ${r.exitCode}' : said;
    } on ProcessException catch (e) {
      return e.message;
    }
  }

  // ---- what is known ----

  static const int everyMs = 24 * 3600 * 1000;
  File get _state => File('$dir${Platform.pathSeparator}update.json');
  File get _file => File('$dir${Platform.pathSeparator}update.deb');
  File get _part => File('${_file.path}.part');

  Future<Map<String, dynamic>> _read() async {
    try {
      return (jsonDecode(await _state.readAsString()) as Map)
          .cast<String, dynamic>();
    } catch (_) {
      return {}; // none yet, or not readable: as new
    }
  }

  Future<void> _keep(Map<String, Object?> change) async {
    final j = await _read()
      ..addAll(change)
      ..removeWhere((_, v) => v == null);
    await _state.parent.create(recursive: true);
    final part = File('${_state.path}.new');
    await part.writeAsString(jsonEncode(j), flush: true);
    await part.rename(_state.path);
  }

  Future<bool> get auto async => (await _read())['auto'] != false;
  Future<void> setAuto(bool on) => _keep({'auto': on ? null : false});

  // ---- looking and fetching ----

  /// Once a day: look, and have a newer version ready for [finish]. Quiet: a
  /// failure is tried again at the next start.
  Future<void> inBackground() async {
    try {
      final j = await _read();
      if (j['auto'] == false) return;
      final ago = _nowMs() - ((j['at'] as num?)?.toInt() ?? 0);
      if (ago >= 0 && ago < everyMs) return;
      await _link((visit) async {
        final u = await _look(visit);
        if (u != null) await _fetch(visit, u);
        await _keep({'at': _nowMs(), 'ready': u?.toJson()});
      });
    } on Object {
      // No network, or an archive without an answer.
    }
  }

  /// Looks now and fetches what is newer; null: this is the newest. Throws
  /// an [XprsRnsFault] with the reason.
  Future<XprsUpdate?> now({void Function(String what)? doing}) async {
    XprsUpdate? u;
    await _link((visit) async {
      u = await _look(visit);
      final x = u;
      if (x != null) {
        await _fetch(visit, x,
            progress: (p) => doing?.call('Downloading XPRS ${x.version}, $p%'));
      }
      await _keep({'at': _nowMs(), 'ready': x?.toJson()});
    });
    return u;
  }

  Future<void> _link(Future<void> Function(StationVisit visit) work) async {
    final l = await XprsRnsLink.open(hub);
    try {
      await work(StationVisit(
          l.call,
          stationLinkCarrier(l.link, timeout: const Duration(seconds: 45))));
    } finally {
      l.close();
    }
  }

  /// How far back descriptions are read: a page is 200 of the publisher's.
  static const int _pages = 3;

  Future<XprsUpdate?> _look(StationVisit visit) async {
    var until = 0;
    for (var page = 0; page < _pages; page++) {
      final r = await visit.call('GET', '/api/xprs/history', {
        'call': kAppReleasePublisher,
        'kind': 'file',
        'limit': '200',
        if (until > 0) 'until': '$until',
      });
      final rows = r?.json['rows'];
      if (r == null || !r.ok || rows is! List) {
        throw XprsRnsFault('${hub.host} did not say which versions it has');
      }
      final found = XprsUpdate.pick(
          [for (final x in rows) if (x is Map) '${x['wire'] ?? ''}'],
          version, _pub);
      if (found != null) return found;
      final times = [
        for (final x in rows) if (x is Map && x['ts'] is int) x['ts'] as int
      ];
      if (times.isEmpty) return null;
      until = times.reduce((a, b) => a < b ? a : b) - 1;
    }
    return null;
  }

  Future<void> _fetch(StationVisit visit, XprsUpdate u,
      {void Function(int percent)? progress}) async {
    if (await _whole(_file, u)) return;
    // A part belongs to one digest: another version starts anew.
    final j = await _read();
    if (j['part'] != u.sha) {
      if (await _part.exists()) await _part.delete();
      await _keep({'part': u.sha});
    }
    final had = await _part.exists() ? await _part.length() : 0;
    final out = await _part.open(mode: FileMode.writeOnlyAppend);
    final int status;
    try {
      status = had >= u.size
          ? 200
          : await visit.fileParts(u.ref, (part, at, size) async {
              if (size != u.size || at + part.length > u.size) {
                throw XprsRnsFault('${hub.host} has another file under this name');
              }
              await out.writeFrom(part);
              progress?.call((at + part.length) * 100 ~/ u.size);
            }, from: had, part: 128 * 1024);
    } finally {
      await out.close();
    }
    if (status != 200) {
      throw XprsRnsFault(status == 0
          ? 'the connection broke; the next try goes on from there'
          : '${hub.host} did not give the file ($status)');
    }
    if (!await _whole(_part, u)) {
      await _part.delete();
      throw const XprsRnsFault('the file did not arrive complete');
    }
    await _part.rename(_file.path);
  }

  static Future<bool> _whole(File f, XprsUpdate u) async {
    if (!await f.exists() || await f.length() != u.size) return false;
    return '${await crypto.sha256.bind(f.openRead()).first}' == u.sha;
  }

  // ---- installing ----

  /// Installs what is ready. With no session open: the package replaces the
  /// files of this program. What to tell the person, or null: nothing was
  /// ready.
  Future<({bool ok, String say})?> finish() async {
    final j = await _read();
    final u = XprsUpdate.fromJson(j['ready']);
    if (u == null) return null;
    // Whatever comes of it, once: a package that cannot be installed is not
    // tried at every start, but found again by the next look.
    await _keep({'ready': null, 'part': null});
    if (!XprsUpdate.newer(u.version, version) || !await _whole(_file, u)) {
      return null;
    }
    final why = await install(_file.path);
    if (await _file.exists()) await _file.delete();
    return why == null
        ? (ok: true, say: 'XPRS ${u.version} is installed. It starts next time.')
        : (ok: false, say: 'XPRS ${u.version} could not be installed: $why');
  }
}
