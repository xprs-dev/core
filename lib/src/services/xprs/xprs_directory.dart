/*
 * xprs_directory — who keeps what, exchanged between archivers (XPRS.md 12.9).
 *
 * Archivers never exchange content; what they exchange is a DIRECTORY: which
 * callsigns each is archiving or receiving from, and when it last heard each.
 * A text listing in the 7.7.2 family, one line per callsign, sorted:
 *
 *   XDIR1
 *   CT1ABC-9 2026-08-17_13:40:11
 *   X1BOA3 2026-08-17_14:02:36
 *
 * It is an ordinary content-addressed file, named in the archiver's signed
 * `t:service … file:<ref>.xdir` announcement, fetched with `cmd:file` and
 * verified against its reference like anything else. An unchanged directory
 * has an unchanged hash, so a quiet peer costs nothing to poll; a consumer
 * keeps POINTERS (callsign, which archiver, how fresh), never the content.
 *
 * Three pieces, each with its sends injected so the whole thing runs on a
 * bench (the pattern of XprsMailbox and XprsForwarder):
 *
 *   XprsDirectory          compose / parse, pure.
 *   XprsDirectoryAnnouncer WHEN to publish: a public archiver, on the minute
 *                          sweep, looking every ten minutes: announced when
 *                          the text or the offer (`serve:`, `dial:`, `room:`,
 *                          `size:`) changed, and every hour regardless
 *                          (13.0.5). Stores the bytes, holds the file, signs
 *                          and airs the announcement, deposits it with the
 *                          station's archivers (12.9: the announcement is one
 *                          of the four things that cross).
 *   XprsDirectoryConsumer  WHAT to do with one heard: from an archiver this
 *                          station named or adopted, fetch the file once per
 *                          (archiver, digest), parse it, keep the pointers.
 *
 * `count:` on the announcement stays what 13.0.1 made it: RECORDS held,
 * never callsigns; how many callsigns the directory lists is learned by
 * fetching it.
 */
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:reticulum/reticulum.dart' show MediaRef;

import '../../platform/off_thread.dart';
import '../log_service.dart';
import 'xprs_gossip.dart';
import 'xprs_hosting.dart';
import 'xprs_packet.dart';
import 'xprs_primary.dart';
import 'xprs_sig.dart';
import 'xprs_vocab.dart';

/// One directory line: a callsign and when the archiver last heard it.
class XprsDirectoryEntry {
  const XprsDirectoryEntry(this.call, this.tsMs);
  final String call;
  final int tsMs;

  @override
  bool operator ==(Object other) =>
      other is XprsDirectoryEntry && other.call == call && other.tsMs == tsMs;
  @override
  int get hashCode => Object.hash(call, tsMs);
  @override
  String toString() => '$call ${xprsNowTs(tsMs)}';
}

/// One holder line: the key an archiver heard holding an issued callsign,
/// and when it first and last heard it do so.
class XprsHolderLine {
  const XprsHolderLine(this.call, this.npub, this.sinceMs, this.lastMs);
  final String call;
  final String npub;
  final int sinceMs;
  final int lastMs;
}

class XprsDirectory {
  XprsDirectory._();

  static const String magic = 'XDIR1';
  static const String ext = 'xdir';

  /// The line that names the archiver's groups index (12.9.7).
  static const String indexLine = 'XGRP1';

  /// The digest of the groups index a listing names, or null.
  static String? indexShaIn(String text) {
    for (final raw in const LineSplitter().convert(text)) {
      final line = raw.trim();
      if (!line.startsWith('$indexLine file:')) continue;
      return shaOfRef(line.substring(indexLine.length + 6).trim());
    }
    return null;
  }

  /// The line that says who holds a callsign (6.4.2), as this archive
  /// witnessed it: the word `XKEY1`, the callsign, the npub, when it first
  /// heard that key hold it and when it last did. An older reader skips the
  /// line, as it skips [indexLine]. The lines live in a keys file of their
  /// own, which the directory names as `XKEY1 file:<ref>` (12.9); a
  /// directory of an older archive still carries some inline.
  static const String keyLine = 'XKEY1';

  /// Holder lines a keys file carries, and a reader takes, at most.
  static const int maxHolders = 50000;

  /// The keys file's extension (7.7) and the largest one a reader takes:
  /// fifty thousand lines of about 120 bytes.
  static const String keysExt = 'xkey';
  static const int keysMaxBytes = 8 << 20;

  /// The keys file: one [keyLine] line per holder, sorted by callsign, the
  /// last hearing written to the day so the digest moves only when a holder
  /// changes or a day passes.
  static String composeKeys(Iterable<XprsHolderLine> holders) {
    const day = 24 * 60 * 60 * 1000;
    final hs = holders.take(maxHolders).toList()
      ..sort((x, y) => x.call.compareTo(y.call));
    final b = StringBuffer('$keyLine\n');
    for (final h in hs) {
      b.write('$keyLine ${h.call} ${h.npub} ${xprsNowTs(h.sinceMs)} '
          '${xprsNowTs(h.lastMs - h.lastMs % day)}\n');
    }
    return b.toString();
  }

  /// The digest of the keys file a listing names, or null.
  static String? keysShaIn(String text) {
    for (final raw in const LineSplitter().convert(text)) {
      final line = raw.trim();
      if (!line.startsWith('$keyLine file:')) continue;
      return shaOfRef(line.substring(keyLine.length + 6).trim());
    }
    return null;
  }

  /// The `file:` value of a keys file with digest [shaHex].
  static String? keysRefOf(String shaHex) {
    final b64 = MediaRef.hexToB64u(shaHex);
    return b64 == null ? null : '$b64.$keysExt';
  }

  /// The holders a listing names. Lines that do not parse are skipped.
  static List<XprsHolderLine> holdersIn(String text) {
    final out = <XprsHolderLine>[];
    for (final raw in const LineSplitter().convert(text)) {
      final line = raw.trim();
      if (!line.startsWith('$keyLine ')) continue;
      final f = line.split(RegExp(r'\s+'));
      if (f.length != 5) continue;
      final since = xprsParseTs(f[3]), last = xprsParseTs(f[4]);
      if (since == null || last == null || !f[2].startsWith('npub1')) continue;
      out.add(XprsHolderLine(f[1].toUpperCase(), f[2], since, last));
      if (out.length >= maxHolders) break;
    }
    return out;
  }

  /// The largest listing a consumer reads: ten thousand callsigns are about
  /// 280 kB (12.9), so a megabyte is a bound nobody honest reaches, and a
  /// file past it is not a directory.
  static const int maxBytes = 1 << 20;

  /// The listing: header, then one line per callsign, sorted by callsign;
  /// a callsign named twice keeps its freshest time. Lines end in `\n`.
  /// [indexRef]: the `file:` value of this archiver's groups index
  /// (12.9.7), named on a line an older reader skips.
  static String compose(Iterable<XprsDirectoryEntry> entries,
      {String? indexRef, String? keysRef}) {
    final best = <String, int>{};
    for (final e in entries) {
      final c = e.call.trim().toUpperCase();
      if (c.isEmpty || c.contains(' ')) continue;
      final was = best[c];
      if (was == null || e.tsMs > was) best[c] = e.tsMs;
    }
    final calls = best.keys.toList()..sort();
    final b = StringBuffer('$magic\n');
    if (indexRef != null && indexRef.isNotEmpty) {
      b.write('$indexLine file:$indexRef\n');
    }
    // Who holds each callsign is a file of its own (composeKeys), named
    // here; its digest moves only when a holder changes or a day passes.
    if (keysRef != null && keysRef.isNotEmpty) {
      b.write('$keyLine file:$keysRef\n');
    }
    for (final c in calls) {
      b.write('$c ${xprsNowTs(best[c]!)}\n');
    }
    return b.toString();
  }

  /// The entries of a listing, or null when the text is not one. A line
  /// that does not parse is skipped rather than failing the file: a
  /// directory line is a claim priced like a false `hears:`, one wasted
  /// redirect per reader (12.9).
  static List<XprsDirectoryEntry>? parse(String text) {
    final lines = const LineSplitter().convert(text);
    if (lines.isEmpty || lines.first.trim() != magic) return null;
    final out = <XprsDirectoryEntry>[];
    for (final raw in lines.skip(1)) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      final sp = line.indexOf(' ');
      if (sp <= 0) continue;
      final call = line.substring(0, sp).trim().toUpperCase();
      final ts = xprsParseTs(line.substring(sp + 1).trim());
      if (call.isEmpty || ts == null) continue;
      out.add(XprsDirectoryEntry(call, ts));
    }
    return out;
  }

  /// The SHA-256 of [text]'s UTF-8 bytes, lowercase hex: the file's identity.
  static String shaOf(String text) =>
      crypto.sha256.convert(utf8.encode(text)).toString();

  /// The `file:` value of a listing with digest [shaHex]: 43 base64url
  /// characters, a dot, `xdir` (7.7).
  static String? refOf(String shaHex) {
    final b64 = MediaRef.hexToB64u(shaHex);
    return b64 == null ? null : '$b64.$ext';
  }

  /// Does this announcement name a directory an archiver publishes?
  static bool announces(XprsPacket p) =>
      p.type == 'service' &&
      (p['serve'] ?? '').split(',').map((s) => s.trim()).contains('archive') &&
      (p['file'] ?? '').trim().endsWith('.$ext') &&
      shaOfRef(p['file']) != null;

  /// The SHA-256 (lowercase hex) a `file:` value names, in either of 7.7's
  /// two forms, or null. (The same reading as xprs_files' `xprsFileSha`,
  /// kept here so this leaf imports nothing of the file lanes.)
  static String? shaOfRef(String? ref) {
    final v = (ref ?? '').trim();
    if (v.isEmpty) return null;
    final dot = v.lastIndexOf('.');
    final head = dot > 0 ? v.substring(0, dot) : v;
    if (head.length == 64 && RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(head)) {
      return head.toLowerCase();
    }
    return MediaRef.b64uToHex(head);
  }
}

/// Publishes this station's directory, looking every ten minutes: when it or
/// the offer changed, and hourly regardless (13.0.5). Every side effect is a seam, so the decision runs without a
/// station.
/// The fields of `t:service` that take turns from one announcement to the
/// next (an archiver's place and what keeps it going), where a reader keeps
/// each from the newest announcement that carried it. `acc:` travels with
/// `pos:`. Everything else is on every announcement and read from the newest.
const List<String> kXprsServiceFragments = [
  'pos', 'source', 'backup', 'uplink', 'plan', 'bw',
];

class XprsDirectoryAnnouncer {
  XprsDirectoryAnnouncer._();
  static final XprsDirectoryAnnouncer instance = XprsDirectoryAnnouncer._();

  /// How often the listing is recomposed at most. The sweep that calls
  /// [tick] runs every minute; the gate is here so the cadence is one fact.
  static Duration every = const Duration(minutes: 10);

  // ── injected by the core (mesh_service) ───────────────────────────────────

  /// Whether this station is a public archiver right now (12: only one puts
  /// `serve:archive` on the air, and only one has a directory to offer).
  bool Function()? isPublic;

  /// The listing's lines: who was heard, when (XprsArchive.directoryEntries).
  List<XprsDirectoryEntry> Function()? entries;

  /// Records held (13.0.1), for `count:`.
  int Function()? count;

  String Function()? selfCallsign;
  BigInt? Function()? signingKey;

  /// The station's `serve:` claim (`archive`, `archive,files`), `dial:` and
  /// `room:` as the observation carries them (13.0.2). Null leaves one out.
  String Function()? serve;
  String? Function()? dial;
  String? Function()? room;

  /// `size:`, the free space this archiver still offers others, already
  /// stepped (13.0.5).
  String? Function()? size;

  /// Where the station is (15.1 `pos:`, with `acc:`), cut to what its owner
  /// shares and with the hidden digits left out, or null when not shared.
  /// The announcement is what a far station hears of an archiver, so a
  /// list can say how far each one is (13.0.4).
  ({String pos, int acc})? Function()? place;

  /// What keeps it going (13.0.4 `source:`, `backup:`, `uplink:`, `plan:`).
  /// These and the place take turns on the announcement (see [tick]).
  List<MapEntry<String, String>> Function()? conditions;

  /// An unchanged announcement still goes out this often, so a reader can
  /// tell a quiet archiver from a gone one (13.0.5: stale after three hours).
  static Duration heartbeat = const Duration(hours: 1);

  /// Keep [bytes] in the file store under [shaHex] and offer them to anyone
  /// asking for that digest (XprsFileServer.hold). The previous listing's
  /// digest is given so the host can stop offering it.
  void Function(Uint8List bytes, String shaHex, String? previousSha)? store;

  /// The `file:` value of this archiver's groups index (12.9.7), or null.
  /// Asked when the listing is composed; the host keeps the file.
  String? Function()? indexRef;

  /// The `file:` value of this archive's keys file (who holds each
  /// callsign, as THIS station heard it, 6.4.2), or null. The host keeps
  /// the file, as it keeps the groups index.
  String? Function()? keysRef;

  /// Air a signed wire on the bearers, and leave a copy with the archivers.
  Future<void> Function(String wire)? air;
  void Function(String wire)? deposit;

  int _lastMs = 0;
  String? _lastSha;
  int _pubMs = 0;
  String? _lastOffer;
  int _fragNext = 0, _fragsLeft = 0;
  int published = 0, unchanged = 0;

  /// The digest of the listing last published, or null.
  String? get lastSha => _lastSha;

  /// Called from the minute sweep. Returns the wire aired, or null when
  /// nothing was due, nothing changed, or this station is not a public
  /// archiver.
  Future<String?> tick({int? nowMs, bool force = false}) async {
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    if (!(isPublic?.call() ?? false)) return null;
    if (!force && _lastMs != 0 && now - _lastMs < every.inMilliseconds) {
      return null;
    }
    _lastMs = now;
    final self = (selfCallsign?.call() ?? '').trim().toUpperCase();
    if (self.isEmpty) return null;
    final text = XprsDirectory.compose(entries?.call() ?? const [],
        indexRef: indexRef?.call(), keysRef: keysRef?.call());
    final sha = XprsDirectory.shaOf(text);
    // An unchanged directory has an unchanged hash (12.9).
    final changed = sha != _lastSha;
    if (changed) {
      final ref = XprsDirectory.refOf(sha);
      if (ref == null) return null;
      store?.call(Uint8List.fromList(utf8.encode(text)), sha, _lastSha);
      _lastSha = sha;
    } else {
      unchanged++;
    }
    final ref = XprsDirectory.refOf(_lastSha!);
    if (ref == null) return null;

    // 13.0.5: announced again when what it offers changed, and every hour
    // regardless; `count:` alone moves with every record, so it rides the
    // next announcement rather than causing one.
    final sv = serve?.call() ?? 'archive';
    final d = dial?.call();
    final r = room?.call();
    final sz = size?.call();
    final at = place?.call();
    final cond = conditions?.call() ?? const <MapEntry<String, String>>[];
    // The facts that take turns (kXprsServiceFragments): each a group of
    // fields that travel together, the place first.
    final frags = <List<MapEntry<String, String>>>[
      if (at != null)
        [
          MapEntry('pos', at.pos),
          if (at.acc > 0) MapEntry('acc', '${at.acc}'),
        ],
      for (final c in cond) [c],
    ];
    final fragKey = frags.map((f) => f.map((e) => e.value).join(' ')).join('|');
    final offer = '$sv|${d ?? ''}|${r ?? ''}|${sz ?? ''}|$fragKey';
    if (offer != _lastOffer) _fragsLeft = frags.length;
    // A new offer (or a start) sends its facts slice after slice on this
    // sweep until each went out once; after that, the hourly heartbeat.
    if (!changed &&
        offer == _lastOffer &&
        _fragsLeft <= 0 &&
        now - _pubMs < heartbeat.inMilliseconds) {
      return null;
    }

    final n = count?.call();
    final key = signingKey?.call();
    XprsPacket build(List<MapEntry<String, String>> extra) {
      var p = XprsPacket.of({
        't': 'service',
        'f': self,
        'serve': sv,
        'count': n?.toString(),
        'file': ref,
        'dial': d,
        'room': r,
        'size': sz,
        for (final e in extra) e.key: e.value,
        'ts': xprsNowTs(now),
      });
      if (key != null) p = xprsSign(p, key);
      return p;
    }

    // Every announcement is whole; the facts beside it take turns, as many
    // as fit, from where the last one stopped. A reader keeps each from the
    // newest announcement that carried it (13.0.5, as 6.3.2 for identities),
    // so the archiver's profile builds up over a few announcements.
    var p = build(const []);
    var sent = 0;
    if (frags.isNotEmpty) {
      final start = _fragNext % frags.length;
      final extra = <MapEntry<String, String>>[];
      for (var k = 0; k < frags.length; k++) {
        final f = frags[(start + k) % frags.length];
        final q = build([...extra, ...f]);
        if (!q.fits) break;
        extra.addAll(f);
        p = q;
        sent++;
      }
      _fragNext = (start + (sent == 0 ? 1 : sent)) % frags.length;
      _fragsLeft -= sent == 0 ? 1 : sent;
    }
    if (!p.fits) {
      // Silence here once hid a whole directory: say it.
      LogService.instance.add('XPRS: t:service does not fit 250 bytes, '
          'not announced (${p.encode().length} bytes)');
      return null;
    }
    final wire = p.encode();
    _pubMs = now;
    _lastOffer = offer;
    published++;
    await air?.call(wire);
    deposit?.call(wire);
    LogService.instance.add(
        'XPRS: directory published (${text.split('\n').length - 2} '
        'callsign(s), ${sha.substring(0, 8)}) — 12.9');
    return wire;
  }

  void debugReset() {
    _lastMs = 0;
    _lastSha = null;
    _pubMs = 0;
    _lastOffer = null;
    _fragNext = _fragsLeft = 0;
    published = unchanged = 0;
    isPublic = null;
    entries = null;
    count = null;
    selfCallsign = null;
    signingKey = null;
    indexRef = null;
    keysRef = null;
    serve = null;
    dial = null;
    room = null;
    size = null;
    place = null;
    conditions = null;
    store = null;
    air = null;
    deposit = null;
  }
}

/// Takes another archiver's directory announcement: fetched once per
/// (archiver, digest), parsed, kept as pointers in the gossip table.
class XprsDirectoryConsumer {
  XprsDirectoryConsumer._();
  static final XprsDirectoryConsumer instance = XprsDirectoryConsumer._();

  /// The archivers this station named or adopted (12.3): the only ones
  /// whose directory it reads. Another archiver's listing is a claim this
  /// station did not ask for.
  List<String> Function()? named;

  /// Fetch the listing's text from [archiver] over the cheap lane
  /// (XprsFileFetch), or null. Injected: the bench has no lane.
  Future<String?> Function(String archiver, String shaHex)? fetchText;

  /// Where the pointers go. Default: the gossip table.
  void Function(String archiver, List<XprsDirectoryEntry> entries)? store;

  /// The listing named the archiver's groups index (12.9.7).
  void Function(String archiver, String shaHex)? onIndex;

  /// The archive said who holds callsigns (6.4.2), in its keys file or
  /// inline: its testimony, for a station that has heard nothing of its
  /// own. [primary]: the archive is hub1, checked against hub1's key.
  void Function(String archiver, List<XprsHolderLine> holders, bool primary)?
      onHolders;

  /// (archiver, digest) pairs already fetched. Bounded; a restart forgets,
  /// which costs one re-fetch of an unchanged file per archiver.
  final Map<String, int> _seen = {};
  static const int _seenMax = 256;

  int fetched = 0, failed = 0, ignored = 0;

  /// Stations that said, in a `t:service` of their own, that they archive
  /// (`serve:archive`, 24), and when it was last heard. This is the claim
  /// that makes a station an archiver; a Reticulum relay announcement only
  /// says the machine is on mains power with an uplink, which a station that
  /// keeps nothing for others is too. Bounded.
  final Map<String, int> _claims = {};
  static const int _claimsMax = 256;

  /// When [callsign] last claimed to archive, or null if it never did.
  int? archiveClaimMs(String callsign) =>
      _claims[callsign.trim().toUpperCase().split('-').first];

  /// A `t:service` heard on any lane. Cheap when it is not a directory
  /// announcement, or not from an archiver we lean on: two string checks
  /// and a set lookup, no I/O.
  void offer(XprsPacket p) {
    final from = (p['f'] ?? '').trim().toUpperCase().split('-').first;
    if (from.isEmpty) return;
    if (p.type == 'service' && xprsServices(p).contains('archive')) {
      _claims.remove(from);
      if (_claims.length >= _claimsMax) _claims.remove(_claims.keys.first);
      _claims[from] = DateTime.now().millisecondsSinceEpoch;
    }
    // A device that is no archive says what it hosts (12.9.2): for whoever
    // answers for those callsigns, not one more directory to read.
    if (XprsHosting.isHosting(p)) {
      XprsHosting.instance.heard(p);
      return;
    }
    if (!XprsDirectory.announces(p)) return;
    final mine = (named?.call() ?? const <String>[])
        .map((c) => c.trim().toUpperCase().split('-').first);
    if (!mine.contains(from)) {
      ignored++;
      return;
    }
    // hub1 counts first (6.4.2), so what claims to be hub1 must be signed
    // by hub1's key: one curve operation per announcement, for one station.
    final primary = xprsIsPrimary(from);
    if (primary && xprsVerifyUnder(p, xprsPrimaryPub()) != XprsSigState.verified) {
      ignored++;
      return;
    }
    final sha = XprsDirectory.shaOfRef(p['file']);
    if (sha == null) return;
    final key = '$from|$sha';
    if (_seen.containsKey(key)) {
      // The listing is read; its keys file may still be waiting for a
      // link that allows it (mayFetchKeys).
      _tryKeys(from);
      return;
    }
    if (_seen.length >= _seenMax) _seen.remove(_seen.keys.first);
    _seen[key] = DateTime.now().millisecondsSinceEpoch;
    final fetch = fetchText;
    if (fetch == null) return;
    unawaited(() async {
      try {
        final text = await fetch(from, sha);
        if (text == null) {
          failed++;
          _seen.remove(key); // the next announcement may try again
          return;
        }
        final read = await offThread(_readListing, text);
        if (read.sha != sha) {
          failed++;
          return; // not the bytes the announcement named
        }
        final entries = read.entries;
        if (entries == null) {
          failed++;
          return;
        }
        fetched++;
        final st = store;
        st != null ? st(from, entries) : await _keepPointers(from, entries);
        final idx = read.index;
        if (idx != null) onIndex?.call(from, idx);
        // Inline holder lines: an archive from before the keys file.
        if (read.held.isNotEmpty) await _tell(from, read.held, primary);
        final keys = read.keys;
        if (keys != null && _keysRead[from] != keys) {
          if (_keysPending.length >= _seenMax && !_keysPending.containsKey(from)) {
            _keysPending.remove(_keysPending.keys.first);
          }
          _keysPending[from] = (sha: keys, primary: primary);
          _tryKeys(from);
        }
        LogService.instance.add(
            'XPRS: directory of $from read (${entries.length} callsign(s)) — 12.9');
      } catch (e) {
        failed++;
        LogService.instance.add('XPRS: directory of $from failed: $e');
      }
    }());
  }

  // ── The keys file (6.4.2, 12.9) ─────────────────────────────────────────

  /// Whether the keys file of [archiver] may be fetched now. A phone on
  /// mobile data waits for Wi-Fi: the file names every holder the archive
  /// heard, which is a download, not a lookup. Null: always.
  bool Function(String archiver, bool primary)? mayFetchKeys;

  /// Fetch a keys file's text by digest (XprsFileFetch, as [fetchText]).
  Future<String?> Function(String archiver, String shaHex)? fetchKeys;

  /// archiver -> the keys file its newest listing names, not read yet.
  final Map<String, ({String sha, bool primary})> _keysPending = {};

  /// archiver -> the digest of the keys file last read from it.
  final Map<String, String> _keysRead = {};
  final Set<String> _keysInFlight = {};

  int keysFetched = 0, keysFailed = 0, keysWaiting = 0;

  void _tryKeys(String from) {
    final want = _keysPending[from];
    final fetch = fetchKeys;
    if (want == null || fetch == null || _keysInFlight.contains(from)) return;
    if (!(mayFetchKeys?.call(from, want.primary) ?? true)) {
      keysWaiting++;
      return;
    }
    _keysInFlight.add(from);
    unawaited(() async {
      try {
        final text = await fetch(from, want.sha);
        final read = text == null ? null : await offThread(_readKeys, text);
        if (read == null || read.sha != want.sha) {
          keysFailed++;
          return; // the next announcement tries again
        }
        _keysPending.remove(from);
        if (_keysRead.length >= _seenMax && !_keysRead.containsKey(from)) {
          _keysRead.remove(_keysRead.keys.first);
        }
        _keysRead[from] = want.sha;
        final held = read.held;
        keysFetched++;
        await _tell(from, held, want.primary);
        LogService.instance.add('XPRS: keys of $from read (${held.length} '
            'holder(s)${want.primary ? ', primary' : ''}) — 6.4.2');
      } catch (e) {
        keysFailed++;
        LogService.instance.add('XPRS: keys of $from failed: $e');
      } finally {
        _keysInFlight.remove(from);
      }
    }());
  }

  /// The listing of a large archive names tens of thousands of callsigns, and
  /// reading it held the thread that draws for 232 ms (TANK2, 2026-12-28): it
  /// is hashed and taken apart on another, and told on in pieces with a turn
  /// of the event loop between them.
  static ({String sha, List<XprsDirectoryEntry>? entries, String? index,
      String? keys, List<XprsHolderLine> held}) _readListing(String text) => (
        sha: XprsDirectory.shaOf(text),
        entries: XprsDirectory.parse(text),
        index: XprsDirectory.indexShaIn(text),
        keys: XprsDirectory.keysShaIn(text),
        held: XprsDirectory.holdersIn(text),
      );

  static ({String sha, List<XprsHolderLine> held}) _readKeys(String text) =>
      (sha: XprsDirectory.shaOf(text), held: XprsDirectory.holdersIn(text));

  /// Holder lines told at once.
  static const int _tellAtOnce = 100;

  Future<void> _tell(
      String from, List<XprsHolderLine> held, bool primary) async {
    for (var i = 0; i < held.length; i += _tellAtOnce) {
      if (i > 0) await Future<void>.delayed(Duration.zero);
      onHolders?.call(from,
          held.sublist(i, i + _tellAtOnce > held.length ? held.length : i + _tellAtOnce), primary);
    }
  }

  /// A few lines a transaction and a turn of the event loop after each: the
  /// 3,002 lines of hub1 in one held the thread that draws for 206 ms on TANK2
  /// (stall gate, 2026-12-29).
  static const int _pointersAtOnce = 50;
  static Future<void> _keepPointers(String archiver, List<XprsDirectoryEntry> entries) async {
    for (var i = 0; i < entries.length; i += _pointersAtOnce) {
      final to = i + _pointersAtOnce;
      XprsGossip.instance.notePointers(archiver, [
        for (final e in entries.sublist(i, to > entries.length ? entries.length : to)) (e.call, e.tsMs)
      ]);
      await Future<void>.delayed(Duration.zero);
    }
  }

  void debugReset() {
    _seen.clear();
    _claims.clear();
    _keysPending.clear();
    _keysRead.clear();
    _keysInFlight.clear();
    fetched = failed = ignored = 0;
    keysFetched = keysFailed = keysWaiting = 0;
    named = null;
    fetchText = null;
    fetchKeys = null;
    mayFetchKeys = null;
    store = null;
    onIndex = null;
    onHolders = null;
  }
}
