/*
 * xprs_file_catalog — the files a publisher described, found and fetched
 * without the web (XPRS.md 7.7.3, 12.6, 12.9.2).
 *
 * A publisher signs one `t:file` description per file (`file:<digest>
 * size: tag: name:`), and anybody may carry a signed original (12.9.1). So
 * a station with no internet learns what a publisher offers by asking the
 * archivers `cmd:history kind:file only:<publisher>` (XprsFetch), believes a
 * description only when it verifies against the publisher's key, and fetches
 * the bytes by digest from whoever holds them (XprsFileFetch: the archiver
 * that answered, the holders the file index knows, the chosen archivers, and
 * every `m:try` they name). A neighbour that is no public archiver answers
 * too, with the descriptions of files it holds the bytes of
 * (XprsHistoryServer), which is how a phone on Bluetooth gets a file from
 * the phone beside it that mirrors it from the web.
 *
 * One door for every kind of published file: firmware images and their
 * approvals, app updates, maps, wapps. The caller names the publisher, its
 * key and what it wants (a `tag:`, a name test); nothing here knows what a
 * file is for.
 *
 * Mirrors call [keep] for the descriptions of files they hold, so the
 * station's own archive has them to serve.
 */
library;

import 'dart:typed_data';

import '../log_service.dart';
import '../preferences_service.dart';
import 'xprs_archive.dart';
import 'package:reticulum/reticulum.dart' show Tier;
import 'xprs_fetch.dart';
import 'xprs_files.dart';
import 'xprs_folder.dart' show xprsBytesOf, xprsFileShaOf;
import 'xprs_packet.dart';
import 'xprs_sig.dart';
import 'xprs_vocab.dart' show xprsParseTs;

/// One file a publisher described, as its verified description says.
class XprsFileFound {
  const XprsFileFound({
    required this.publisher,
    required this.name,
    required this.tag,
    required this.shaHex,
    required this.size,
    required this.tsMs,
    required this.wire,
  });

  /// What [p] describes, or null when it is no description of a file for
  /// everybody. Says nothing about the signature.
  static XprsFileFound? of(XprsPacket p) {
    if (p.type != 'file' || p['d'] != null || p['kind'] != null) return null;
    final sha = xprsFileShaOf(p['file'] ?? '');
    final size = xprsBytesOf(p['size']);
    final n = p['name'] ?? '';
    if (sha == null || size <= 0 || n.isEmpty) return null;
    return XprsFileFound(
        publisher: (p['f'] ?? '').toUpperCase(),
        name: n,
        tag: p['tag'] ?? '',
        shaHex: sha,
        size: size,
        tsMs: xprsParseTs(p['ts']) ?? 0,
        wire: p.encode());
  }

  final String publisher;
  final String name;
  final String tag;
  final String shaHex;
  final int size;
  final int tsMs;
  /// The publisher's signed description, verbatim.
  final String wire;

  /// The extension the name carries (`bin`, `txt`): what a fetch stores it as.
  String get ext {
    final dot = name.lastIndexOf('.');
    return dot < 0 ? '' : name.substring(dot + 1);
  }

  @override
  String toString() => '$publisher $name ($size B, ${shaHex.substring(0, 8)})';
}

class XprsFileCatalog {
  XprsFileCatalog._();
  static final XprsFileCatalog instance = XprsFileCatalog._();

  /// For tests: a catalog of its own.
  XprsFileCatalog.forTest();

  /// How many descriptions one read considers. A publisher's release is a
  /// dozen files per channel.
  static const int readLimit = 200;

  // Seams for tests; the defaults are the device.
  List<Map<String, dynamic>> Function(String publisher)? rowsOf;
  Future<bool> Function(String publisher, List<String> first)? ask;
  Future<String?> Function(XprsFileFound f, String holder, String? destDir,
      Duration timeout)? fetchFrom;
  List<String> Function(String shaHex)? holdersOf;
  List<String> Function()? archivers;
  String Function()? selfCallsign;

  /// A station that holds [wire]'s file keeps the publisher's description in
  /// its own archive, so it can say what the bytes are to whoever asks
  /// (XprsHistoryServer serves it with the bytes). [key] is the publisher's
  /// x-only key: a description that does not verify is not kept.
  bool keep(String wire, Uint8List key) {
    final p = XprsPacket.parse(wire);
    if (p == null || p.type != 'file' || p['d'] != null) return false;
    if (xprsVerify(p, key) != XprsSigState.verified) return false;
    XprsArchive.instance.admit(p, bearer: 'rns', tier: Tier.followed);
    return true;
  }

  /// The signatures of what [described] would check, worked out on the crypto
  /// worker: forty descriptions checked here held the thread that draws for
  /// 1.4 s on TANK2 (stall gate, 2026-12-29). [described] is a lookup after it.
  Future<void> warm(String publisher, Uint8List key,
      {String? tag, bool Function(String name)? name}) async {
    await describedLater(publisher, key, tag: tag, name: name);
  }

  /// [described], for whoever can wait: read by the reading thread of the
  /// archive, checked on the crypto worker, and looked through in slices of
  /// 8 ms. Read here, twice for each archive, the look for updates held the
  /// thread that draws for 106 ms (TANK2, app performance.md 8.69).
  Future<List<XprsFileFound>> describedLater(String publisher, Uint8List key,
      {String? tag, bool Function(String name)? name}) async {
    final call = publisher.trim().toUpperCase();
    final rows = rowsOf?.call(call) ??
        await XprsArchive.instance.askLater(
            XprsArchiveAsk(only: call, types: const ['file'], limit: readLimit));
    final out = <XprsFileFound>[];
    final seen = <String>{};
    final slice = Stopwatch()..start();
    for (final r in rows) {
      if (slice.elapsedMilliseconds >= 8) {
        await Future<void>.delayed(Duration.zero);
        slice.reset();
      }
      final p = XprsPacket.parse('${r['wire'] ?? ''}');
      final f = p == null ? null : XprsFileFound.of(p);
      if (p == null || f == null || f.publisher != call) continue;
      if (tag != null && f.tag != tag) continue;
      if (name != null && !name(f.name)) continue;
      await xprsWarmVerdict(p, key);
      if (xprsVerify(p, key) != XprsSigState.verified) continue;
      if (!seen.add('${f.shaHex} ${f.name}')) continue;
      out.add(f);
    }
    return out..sort((a, b) => b.tsMs.compareTo(a.tsMs));
  }

  /// The verified descriptions held here from [publisher], newest first,
  /// filtered by [tag] and [name].
  List<XprsFileFound> described(String publisher, Uint8List key,
      {String? tag, bool Function(String name)? name}) {
    final call = publisher.trim().toUpperCase();
    final rows = rowsOf?.call(call) ??
        XprsArchive.instance
            .query(only: call, types: const ['file'], limit: readLimit);
    final out = <XprsFileFound>[];
    final seen = <String>{};
    for (final r in rows) {
      final p = XprsPacket.parse('${r['wire'] ?? ''}');
      final f = p == null ? null : XprsFileFound.of(p);
      if (p == null || f == null || f.publisher != call) continue;
      if (tag != null && f.tag != tag) continue;
      if (name != null && !name(f.name)) continue;
      if (xprsVerify(p, key) != XprsSigState.verified) continue;
      if (!seen.add('${f.shaHex} ${f.name}')) continue;
      out.add(f);
    }
    out.sort((a, b) => b.tsMs.compareTo(a.tsMs));
    return out;
  }

  /// Ask the archivers what [publisher] described; completes when they
  /// answered or gave up.
  Future<bool> refresh(String publisher, {List<String> first = const []}) =>
      (ask ??
          ((p, f) => XprsFetch.instance
              .requestFiles(p, reason: 'file catalog', first: f)))(
          publisher, first);

  /// The newest file [publisher] described matching [tag] and [name].
  /// Asks the archivers (and [first], stations to ask before them) when
  /// nothing here matches, or always when [fresh]; null when nobody knows.
  Future<XprsFileFound?> newest(String publisher, Uint8List key,
      {String? tag,
      bool Function(String name)? name,
      bool fresh = false,
      List<String> first = const []}) async {
    var found = await describedLater(publisher, key, tag: tag, name: name);
    if (found.isEmpty || fresh) {
      await refresh(publisher, first: first);
      found = await describedLater(publisher, key, tag: tag, name: name);
    }
    return found.isEmpty ? null : found.first;
  }

  /// The stations to ask for [f]'s bytes, best first: the archiver that
  /// described it to us, the holders the file index knows, the chosen
  /// archivers. Never ourselves.
  List<String> holders(XprsFileFound f, {List<String> first = const []}) {
    final self = (selfCallsign?.call() ?? XprsArchive.instance.selfCallsign)
        .trim()
        .toUpperCase()
        .split('-')
        .first;
    final out = <String>[];
    void add(String? c) {
      final v = (c ?? '').trim().toUpperCase().split('-').first;
      if (v.isEmpty || v == self || out.contains(v)) return;
      out.add(v);
    }

    first.forEach(add);
    add(XprsFetch.instance.lastAnswered(f.publisher));
    for (final h in holdersOf?.call(f.shaHex) ??
        XprsFileServer.instance.holderIndex?.call(f.shaHex) ??
        const <String>[]) {
      // The publisher's own description is noted as a holder record; the
      // publisher is asked last, after the stations that mirror it.
      if (h.toUpperCase() != f.publisher) add(h);
    }
    for (final a in archivers?.call() ??
        PreferencesService.instanceSync?.xprsArchivers ??
        const <String>[]) {
      add(a);
    }
    add(f.publisher);
    return out;
  }

  /// How long a holder gets to say it has the file before the next one is
  /// asked. A holder index names stations heard of, not stations in reach:
  /// on the bench one out of range held the whole 30-minute transfer timeout
  /// while the phone beside it had the file. Two of XprsFileFetch's re-airs,
  /// so one ask lost on Bluetooth does not skip a holder that is here.
  static const Duration holderAcceptWithin = Duration(seconds: 100);

  /// Fetch [f]'s bytes from the first holder that has them; the local path
  /// once they arrived and match the digest, else null.
  Future<String?> fetch(XprsFileFound f,
      {String? destDir,
      List<String> first = const [],
      Duration timeout = const Duration(minutes: 30),
      Duration acceptWithin = holderAcceptWithin}) async {
    final self = (selfCallsign?.call() ?? XprsArchive.instance.selfCallsign)
        .trim()
        .toUpperCase()
        .split('-')
        .first;
    for (final h in holders(f, first: first)) {
      LogService.instance.add('XPRS files: asking $h for $f');
      final path = await (fetchFrom?.call(f, h, destDir, timeout) ??
          XprsFileFetch.instance.fetch(
              archiver: h,
              shaHex: f.shaHex,
              selfCallsign: self,
              ext: f.ext,
              destDir: destDir,
              exactSize: f.size,
              timeout: timeout,
              acceptWithin: acceptWithin));
      if (path != null) return path;
    }
    LogService.instance.add('XPRS files: nobody gave $f');
    return null;
  }
}
