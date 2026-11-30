/*
 * mesh_bulk_spool — disk spool for the MSP bulk file lane (docs/mesh.md §6b).
 *
 * Two kinds of entry, both content-addressed by SHA-256:
 *
 *  - Origin entries ("archive"): the file lives in the shared MediaArchive
 *    (it was attached in chat and got a file:<sha>.<ext> token); the spool
 *    holds only a meta record saying "move it to <target>". Bytes are read
 *    straight out of the archive.
 *  - Relay/inbound entries: a growing <shaHex>.part file + <shaHex>.json
 *    meta. The .part length IS the resume offset — a transfer interrupted by
 *    a politeness cycle, link loss or app restart resumes exactly there.
 *
 * Custody: when the final target verifies the file (FILE_OK), it lands in
 * its MediaArchive and the chat bubble renders. An intermediate hop keeps
 * the completed .part only until IT hands the file downstream, then deletes
 * the payload and keeps a 7-day handover record (MeshStore.bulk_handover)
 * for dup suppression.
 *
 * Quota (default 200 MB, separate from the message store): forwarded-and-
 * done entries evict first, then the oldest stalled partials. Entries with
 * a live transfer are never evicted (guarded by [_activeSha]).
 */
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

import 'package:reticulum/reticulum.dart';
import '../log_service.dart';
import 'mesh_beacon.dart';
import 'mesh_session.dart';
import 'mesh_store.dart';
import 'mesh_table.dart';

class MeshBulkSpool {
  MeshBulkSpool._();
  static final MeshBulkSpool instance = MeshBulkSpool._();

  String? _dir;
  MediaArchive? _archive;
  int quotaBytes = 200 * 1024 * 1024;
  static const int defaultTtlS = 7 * 24 * 3600;

  /// sha-hex of transfers currently in a live session (eviction guard).
  final Set<String> _activeSha = {};

  // One-blob read cache for the active outbound transfer (archive reads are
  // whole-BLOB; caching avoids re-reading the zx store for every chunk).
  String? _cacheSha;
  Uint8List? _cacheBytes;

  bool get ready => _dir != null;

  void init(String dir, MediaArchive archive) {
    _dir = dir;
    _archive = archive;
    Directory(dir).createSync(recursive: true);
  }

  void _log(String m) => LogService.instance.add('MeshBulk: $m');

  // --- sha helpers (MSP carries raw 32B; archive keys are b64url43) ---------

  static String shaHex(Uint8List sha) =>
      sha.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  static Uint8List hexSha(String hex) {
    final b = Uint8List(32);
    for (var i = 0; i < 32; i++) {
      b[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return b;
  }

  static String shaB64u(Uint8List sha) =>
      base64Url.encode(sha).replaceAll('=', '');

  String _partPath(String hex) => '$_dir/$hex.part';
  String _metaPath(String hex) => '$_dir/$hex.json';

  Map<String, dynamic>? _meta(String hex) {
    try {
      final f = File(_metaPath(hex));
      if (!f.existsSync()) return null;
      return jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }

  void _saveMeta(String hex, Map<String, dynamic> m) {
    File(_metaPath(hex)).writeAsStringSync(jsonEncode(m));
  }

  List<MapEntry<String, Map<String, dynamic>>> _metas() {
    final d = _dir;
    if (d == null) return const [];
    final out = <MapEntry<String, Map<String, dynamic>>>[];
    try {
      for (final f in Directory(d).listSync()) {
        if (f is! File || !f.path.endsWith('.json')) continue;
        final hex = f.path.split('/').last.replaceAll('.json', '');
        final m = _meta(hex);
        if (m != null) out.add(MapEntry(hex, m));
      }
    } catch (_) {}
    return out;
  }

  /// An ORIGIN entry holds no payload of its own in the spool: the bytes live
  /// in the MediaArchive (`archive`) or in a file somebody else owns (`file`).
  /// Handover and eviction must never delete either.
  /// Everyone a file of ours is owed to: the first asker, then those who
  /// asked while it was still waiting. One entry a file kept one target, so a
  /// second asker replaced the first, who had been answered `202` and then
  /// never received anything.
  static List<String> _targetsOf(Map<String, dynamic> m) => [
        if ((m['target'] as String? ?? '').isNotEmpty)
          (m['target'] as String).toUpperCase(),
        for (final t in (m['also'] as List? ?? const []))
          if ('$t'.isNotEmpty) '$t'.toUpperCase(),
      ];

  /// Add [target] to an origin entry still owed to somebody else. False when
  /// the entry is not one to add to (not ours, or already delivered).
  bool _alsoFor(String hex, Map<String, dynamic> existing, String target) {
    if (!_isOrigin(existing) || existing['state'] != 'ready') return false;
    existing['also'] = [
      ...(existing['also'] as List? ?? const []),
      target.toUpperCase(),
    ];
    _saveMeta(hex, existing);
    _log('queued ${existing['name']} -> $target as well');
    return true;
  }

  static bool _isOrigin(Map<String, dynamic> m) {
    final src = m['src'] as String? ?? '';
    return src == 'archive' || src == 'file';
  }

  /// Claim an inbound file the instant it verifies, before it is archived.
  ///
  /// Return the absolute path the file now lives at (the spool renames it
  /// there), or null to let the normal MediaArchive path run. This exists
  /// because archiving reads the whole file into memory and stores it as a
  /// zx blob — right for a photo in a chat bubble, wrong for a 56 MB app
  /// update on the phone that is receiving it (docs/performance.md 8.7).
  String? Function(String shaHex, String partPath, Map<String, dynamic> meta)?
      inboundClaim;

  /// Our own callsign, so an inbound completed inside [offered] knows whether
  /// it is the final target. Set at init beside the other hooks.
  String Function()? selfCallsign;

  /// A file addressed to us arrived and verified. [path] is where it landed.
  void Function(String shaHex, String path)? onInboundComplete;

  /// A file WE were serving was verified by the peer (its FILE_OK). The XPRS
  /// side airs its closing `code:200` from here — the receipt the spec makes
  /// conditional on the receiver's own hash check, not on transmission.
  void Function(String shaHex, String peer)? onOriginHandedOver;

  /// Is there a spool entry for this digest at all (any state, any target)?
  bool holds(String shaHex) => _meta(shaHex.toLowerCase()) != null;

  // --- outbound (chat attachment origin) ------------------------------------

  /// Queue a MediaArchive blob for mesh delivery to [target]. Called from the
  /// outbound air tap when a 1:1 we sent carries a file: token we host.
  bool enqueueFromArchive(String token, String target, String origin) {
    final a = _archive;
    if (!ready || a == null) return false;
    final data = a.get(token);
    if (data == null) return false;
    final sha = crypto.sha256.convert(data).bytes;
    final hex = shaHex(Uint8List.fromList(sha));
    final existing = _meta(hex);
    if (existing != null &&
        _targetsOf(existing).contains(target.toUpperCase())) {
      return false; // already queued
    }
    if (existing != null && _alsoFor(hex, existing, target)) return true;
    final dot = token.lastIndexOf('.');
    _saveMeta(hex, {
      'sha': hex,
      'size': data.length,
      'ext': dot > 0 ? token.substring(dot + 1) : '',
      'name': token.substring(5, dot > 0 ? dot : token.length),
      'origin': origin.toUpperCase(),
      'target': target.toUpperCase(),
      'src': 'archive',
      'token': token,
      'state': 'ready',
      'ttlUntil': DateTime.now().millisecondsSinceEpoch ~/ 1000 + defaultTtlS,
      'createdMs': DateTime.now().millisecondsSinceEpoch,
    });
    _log('queued $token (${data.length}B) -> $target');
    return true;
  }

  /// Queue a file already on disk for mesh delivery to [target], WITHOUT
  /// copying it or reading it into memory.
  ///
  /// [enqueueFromArchive] is the chat-attachment path: the bytes live in the
  /// MediaArchive as a zx blob, and serving one means holding the whole
  /// thing (see the `archive` branch of [readAt]). That is fine for a photo and
  /// wrong for an app update — an artifact is 47-61 MB and the station serving
  /// it is usually the one with the least RAM (docs/performance.md 8.7).
  ///
  /// So this variant records a path. [readAt] serves it with the same seek+read
  /// it already uses for a `.part`, and the file stays exactly where its owner
  /// put it — the update mirror's channel directory, for instance.
  ///
  /// [sha256Hex] must already be known and verified; nothing here hashes the
  /// file, because hashing 56 MB is the cost this exists to avoid.
  bool enqueueFromFile(
    String path,
    String sha256Hex,
    int size, {
    required String target,
    required String origin,
    String name = '',
    String ext = '',
    int? ttlS,
  }) {
    if (!ready) return false;
    final hex = sha256Hex.toLowerCase();
    if (hex.length != 64 || size <= 0) return false;
    if (!File(path).existsSync()) return false;
    final existing = _meta(hex);
    if (existing != null &&
        (existing['target'] as String?)?.toUpperCase() == target.toUpperCase()) {
      // Already known for this peer. If we thought it was delivered, the peer
      // asking again is evidence that it was not — re-arm rather than sit on a
      // `done` entry the scheduler will never look at again. (A handover
      // record from a previous attempt would also suppress it, so clear that
      // too.)
      if (existing['state'] != 'ready') {
        existing['state'] = 'ready';
        existing['ttlUntil'] = DateTime.now().millisecondsSinceEpoch ~/ 1000 +
            (ttlS ?? defaultTtlS);
        _saveMeta(hex, existing);
        MeshStore.instance.clearBulkHandover(hex, target.toUpperCase());
        _log('re-armed ${existing['name']} for $target (asked again)');
        return true;
      }
      return false; // already queued and ready
    }
    if (existing != null &&
        _targetsOf(existing).contains(target.toUpperCase())) {
      return false; // one of those it is already owed to
    }
    if (existing != null && _alsoFor(hex, existing, target)) return true;
    final base = name.isNotEmpty ? name : path.split(Platform.pathSeparator).last;
    final dot = base.lastIndexOf('.');
    _saveMeta(hex, {
      'sha': hex,
      'size': size,
      'ext': ext.isNotEmpty ? ext : (dot > 0 ? base.substring(dot + 1) : ''),
      'name': base,
      'origin': origin.toUpperCase(),
      'target': target.toUpperCase(),
      'src': 'file',
      'path': path,
      'state': 'ready',
      'ttlUntil': DateTime.now().millisecondsSinceEpoch ~/ 1000 +
          (ttlS ?? defaultTtlS),
      'createdMs': DateTime.now().millisecondsSinceEpoch,
    });
    _log('queued $base (${size}B, on disk) -> $target');
    return true;
  }

  /// A file whose bytes are read through [reader] (a collection's file,
  /// decoded in a worker). Bluetooth reads its windows synchronously, so the
  /// bytes are copied into the spool a part at a time first, then served like
  /// a custody copy (no `src`): the copy is dropped once handed over. This
  /// lane carries at most `XprsFileServer.maxServeBytes`, so the copy is
  /// bounded, and it counts against the spool's own budget like any part.
  ///
  /// [sha256Hex] is the holder's, already known; nothing here hashes it.
  Future<bool> enqueueFromReader(
    Future<Uint8List?> Function(int offset, int length) reader,
    String sha256Hex,
    int size, {
    required String target,
    required String origin,
    String name = '',
    String ext = '',
    int? ttlS,
  }) async {
    if (!ready) return false;
    final hex = sha256Hex.toLowerCase();
    if (hex.length != 64 || size <= 0) return false;
    if (_meta(hex) != null) return false; // already spooled: holds() says so
    final staging = File('${_partPath(hex)}.staging');
    const step = 1 << 20;
    try {
      final sink = staging.openWrite();
      try {
        for (var at = 0; at < size; at += step) {
          final n = size - at < step ? size - at : step;
          final b = await reader(at, n);
          if (b == null || b.length != n) {
            throw StateError('short read at $at');
          }
          sink.add(b);
        }
      } finally {
        await sink.close();
      }
      await staging.rename(_partPath(hex));
    } catch (e) {
      _log('stage $hex failed: $e');
      try {
        await staging.delete();
      } catch (_) {}
      return false;
    }
    if (_meta(hex) != null) return false; // spooled meanwhile
    final base = name.isNotEmpty ? name : hex;
    _saveMeta(hex, {
      'sha': hex,
      'size': size,
      'ext': ext,
      'name': base,
      'origin': origin.toUpperCase(),
      'target': target.toUpperCase(),
      'state': 'ready',
      'ttlUntil': DateTime.now().millisecondsSinceEpoch ~/ 1000 +
          (ttlS ?? defaultTtlS),
      'createdMs': DateTime.now().millisecondsSinceEpoch,
    });
    _log('staged $base (${size}B) -> $target');
    return true;
  }

  // --- scheduler / session queries -------------------------------------------

  /// Which of the stations [m] is owed to is reached through [peer] and has
  /// not had it yet: the peer itself, or one routed through it. Null if none.
  String? _owedVia(
      String hex, Map<String, dynamic> m, String peer, MeshTable? table) {
    for (final target in _targetsOf(m)) {
      var give = target == peer;
      if (!give && table != null) {
        final r = table.routes[meshHashHex(meshHash(target))];
        give = r != null && r.viaCallsign.toUpperCase() == peer;
      }
      if (give && !MeshStore.instance.bulkHandedOver(hex, target)) {
        return target;
      }
    }
    return null;
  }

  /// Next spooled file this session should move to [peer]: the target itself,
  /// or the route next hop, skipping files already handed over for their
  /// target and files that came FROM this peer.
  MeshBulkPending? nextFor(String peer, MeshTable? table) {
    final p = peer.toUpperCase();
    for (final e in _metas()) {
      final m = e.value;
      if (m['state'] != 'ready') continue;
      final origin = (m['origin'] as String? ?? '').toUpperCase();
      final from = (m['from'] as String? ?? '').toUpperCase();
      if (p == from || p == origin) continue;
      final target = _owedVia(e.key, m, p, table);
      if (target == null) continue;
      return MeshBulkPending(
        sha256: hexSha(e.key),
        size: (m['size'] as num).toInt(),
        ttlS: defaultTtlS,
        origin: origin,
        target: target,
        ext: m['ext'] as String? ?? '',
        name: m['name'] as String? ?? '',
      );
    }
    return null;
  }

  /// What the spool holds, for diagnostics. Names and counters only — never
  /// bytes, and never a directory walk per request beyond the meta files.
  Map<String, dynamic> statusJson() => {
        'ready': ready,
        'dir': _dir,
        'pending': ready ? pendingCount() : 0,
        'entries': !ready
            ? const <Map<String, dynamic>>[]
            : [
                for (final e in _metas())
                  {
                    'sha': e.key.substring(0, 8),
                    'name': e.value['name'],
                    'size': e.value['size'],
                    'src': e.value['src'],
                    'state': e.value['state'],
                    'target': e.value['target'],
                    'targets': _targetsOf(e.value),
                    'origin': e.value['origin'],
                    // For an inbound transfer the .part length IS the resume
                    // offset, so it is also the only honest progress figure.
                    'have': _haveBytes(e.key),
                  }
              ],
      };

  /// Byte progress of an inbound transfer: (bytes written, declared size), or
  /// null when none is in flight for [hex]. Kept in memory as chunks are
  /// written, so a progress bar that asks on every redraw reads no file: the
  /// figure used to be the `.part` length and a metadata file, read from disk
  /// on each call.
  ({int received, int total})? inboundProgress(String hex) =>
      _inbound[hex.toLowerCase()];

  /// Bytes of an inbound transfer already on disk (its resume offset).
  int _haveBytes(String hex) {
    try {
      final f = File(_partPath(hex));
      return f.existsSync() ? f.lengthSync() : 0;
    } catch (_) {
      return 0;
    }
  }

  /// Files we still owe delivery for (beacon pending trailer).
  int pendingCount() =>
      _metas().where((e) => e.value['state'] == 'ready').length;

  // --- inbound (receiver / relay) --------------------------------------------

  /// Bytes in hand of each file arriving on this lane, kept as they are
  /// written ([inboundProgress]). Bounded by the transfers in flight;
  /// cleared when one completes.
  final Map<String, ({int received, int total})> _inbound = {};

  /// Bytes were written for the inbound transfer of this sha256 (hex):
  /// [inboundProgress] moved. Wired by the core to MediaFetch.
  void Function(String hex)? onInboundBytes;

  /// Answer an inbound FILE_OFFER: resume offset from the .part on disk,
  /// accept-at-size when we already hold the full content.
  MeshBulkDecision offered(String peer, MspFileOffer o) {
    if (!ready) return const MeshBulkDecision.reject(MspFileReject.quota);
    final hex = shaHex(o.sha256);
    _inbound[hex] = (received: _inbound[hex]?.received ?? 0, total: o.size);
    // Already in the media archive (we are the target and have it)?
    if (_archive?.has('file:${shaB64u(o.sha256)}.${o.ext}') ?? false) {
      return MeshBulkDecision.accept(o.size);
    }
    final m = _meta(hex);
    if (m != null && m['state'] == 'ready') {
      return MeshBulkDecision.accept(o.size); // complete relay copy on disk
    }
    // Quota check for the remainder.
    if (_usedBytes() + o.size > quotaBytes) {
      _log('offer ${o.name} rejected: quota');
      return const MeshBulkDecision.reject(MspFileReject.quota);
    }
    final part = File(_partPath(hex));
    final have = part.existsSync() ? part.lengthSync() : 0;
    // Every byte already here from an earlier session. FINISH it rather than
    // answer "accept at size" and wait: the sender reads offset >= size as
    // "peer already has it" and declares custody handed over
    // (mesh_session.dart _onAccept), so a complete-but-unverified .part would
    // sit in the spool forever while the sender believed it delivered. Seen on
    // the bench: the receiver stuck at state 'rx' across three attempts while
    // the sender said 'done' each time.
    if (m != null && have >= o.size && o.size > 0) {
      if (verify(o.sha256)) {
        completeInbound(o.sha256, selfCallsign: selfCallsign?.call() ?? '');
        return MeshBulkDecision.accept(o.size);
      }
      // verify() deleted the poison partial; start this one over from zero.
      return MeshBulkDecision.accept(0);
    }
    if (m == null) {
      _saveMeta(hex, {
        'sha': hex,
        'size': o.size,
        'ext': o.ext,
        'name': o.name,
        'origin': o.origin.toUpperCase(),
        'target': o.target.toUpperCase(),
        'from': peer.toUpperCase(),
        'src': 'rx',
        'state': 'rx',
        'ttlUntil': DateTime.now().millisecondsSinceEpoch ~/ 1000 +
            (o.ttlS > 0 ? o.ttlS : defaultTtlS),
        'createdMs': DateTime.now().millisecondsSinceEpoch,
      });
    }
    _activeSha.add(hex);
    return MeshBulkDecision.accept(have > o.size ? o.size : have);
  }

  Uint8List readAt(Uint8List sha, int offset, int len) {
    final hex = shaHex(sha);
    try {
      final m = _meta(hex);
      if (m == null) return Uint8List(0);
      _activeSha.add(hex);
      // A file entry is served straight off disk, one window at a time. Never
      // cached whole: that is the point of this kind existing.
      if (m['src'] == 'file') {
        final path = m['path'] as String? ?? '';
        if (path.isEmpty) return Uint8List(0);
        final f = File(path);
        if (!f.existsSync()) return Uint8List(0);
        final raf = f.openSync();
        try {
          raf.setPositionSync(offset);
          return raf.readSync(len);
        } finally {
          raf.closeSync();
        }
      }
      if (m['src'] == 'archive') {
        if (_cacheSha != hex) {
          final bytes = _archive?.get(m['token'] as String? ?? '');
          if (bytes == null) return Uint8List(0);
          _cacheSha = hex;
          _cacheBytes = bytes;
        }
        final d = _cacheBytes!;
        if (offset >= d.length) return Uint8List(0);
        return Uint8List.sublistView(
            d, offset, (offset + len).clamp(0, d.length));
      }
      final raf = File(_partPath(hex)).openSync();
      try {
        raf.setPositionSync(offset);
        return raf.readSync(len);
      } finally {
        raf.closeSync();
      }
    } catch (e) {
      _log('read $hex@$offset failed: $e');
      return Uint8List(0);
    }
  }

  bool writeAt(Uint8List sha, int offset, Uint8List data) {
    final hex = shaHex(sha);
    try {
      final raf = File(_partPath(hex)).openSync(mode: FileMode.append);
      try {
        if (raf.lengthSync() != offset) {
          // Only contiguous appends are valid (the session resyncs on gaps).
          if (offset > raf.lengthSync()) return false;
          raf.truncateSync(offset); // overlap after resync: rewind
        }
        raf.setPositionSync(offset);
        raf.writeFromSync(data);
        final was = _inbound[hex];
        _inbound[hex] =
            (received: offset + data.length, total: was?.total ?? 0);
        onInboundBytes?.call(hex);
        return true;
      } finally {
        raf.closeSync();
      }
    } catch (e) {
      _log('write $hex@$offset failed: $e');
      return false;
    }
  }

  /// Full-file SHA-256 verify of the received .part.
  bool verify(Uint8List sha) {
    final hex = shaHex(sha);
    try {
      final f = File(_partPath(hex));
      if (!f.existsSync()) return false;
      // Chunked: an app update is 47-61 MB and readAsBytesSync would put all
      // of it on the heap of the phone receiving it (docs/performance.md 8.7).
      final ok = _sha256OfFile(f) == hex;
      if (!ok) {
        _log('verify FAILED for $hex — truncating for a clean retry');
        f.deleteSync(); // hash mismatch: partial is poison, start over
      }
      return ok;
    } catch (_) {
      return false;
    }
  }


  /// sha256 of [f], read in 64 KiB chunks, as lowercase hex.
  static String _sha256OfFile(File f) {
    final sink = _DigestSink();
    final input = crypto.sha256.startChunkedConversion(sink);
    final raf = f.openSync();
    try {
      const chunkSize = 1 << 16;
      while (true) {
        final chunk = raf.readSync(chunkSize);
        if (chunk.isEmpty) break;
        input.add(chunk);
      }
    } finally {
      raf.closeSync();
    }
    input.close();
    return shaHex(Uint8List.fromList(sink.value!.bytes));
  }

  /// A verified inbound completed. Final target → MediaArchive (+ the chat
  /// bubble renders on next media poll); relay → state ready for forwarding.
  void completeInbound(Uint8List sha, {required String selfCallsign}) {
    final hex = shaHex(sha);
    _activeSha.remove(hex);
    _inbound.remove(hex);
    final m = _meta(hex);
    if (m == null) return;
    final target = (m['target'] as String? ?? '').toUpperCase();
    // Without the device suffix on either side: a holder addresses the file
    // to the asker's bare `f:`, and a device that answers as X1SELF-2 is
    // still the X1SELF that asked. Compared exactly, the file was kept as
    // relay custody and the fetch that asked for it waited for its timeout.
    if (NostrCrypto.bareCallsign(target) ==
        NostrCrypto.bareCallsign(selfCallsign)) {
      // Somebody may want this file as a file. Ask before archiving it, since
      // archiving is the expensive, memory-hungry answer.
      try {
        final claimed = inboundClaim?.call(hex, _partPath(hex), m);
        if (claimed != null) {
          m['state'] = 'done';
          _saveMeta(hex, m);
          _log('received ${m['name']} -> $claimed (claimed)');
          onInboundComplete?.call(hex, claimed);
          return;
        }
      } catch (e) {
        _log('inbound claim of $hex failed: $e');
      }
      try {
        final bytes = File(_partPath(hex)).readAsBytesSync();
        final token = _archive?.putBytes(bytes, m['ext'] as String? ?? 'bin',
            name: m['name'] as String?);
        _log('received ${m['name']} (${bytes.length}B) -> archive $token');
        File(_partPath(hex)).deleteSync();
        m['state'] = 'done';
        _saveMeta(hex, m);
        onInboundComplete?.call(hex, token ?? '');
      } catch (e) {
        _log('archive of $hex failed: $e');
      }
      return;
    }
    m['state'] = 'ready'; // we are a custodian now — forward when possible
    _saveMeta(hex, m);
    _log('holding ${m['name']} for $target (custody)');
  }

  /// Downstream FILE_OK — the next hop holds it now.
  void handedOver(Uint8List sha, String peer) {
    final hex = shaHex(sha);
    _activeSha.remove(hex);
    _cacheSha = null;
    _cacheBytes = null;
    final m = _meta(hex);
    if (m == null) return;
    // The one of its targets this peer took it for: the peer itself, else
    // (handed to a next hop) the first one still waiting.
    final waiting = [
      for (final t in _targetsOf(m))
        if (!MeshStore.instance.bulkHandedOver(hex, t)) t
    ];
    final target = _owedVia(hex, m, peer.toUpperCase(), null) ??
        (waiting.isNotEmpty
            ? waiting.first
            : (m['target'] as String? ?? '').toUpperCase());
    MeshStore.instance.recordBulkHandover(hex, target, peer);
    onOriginHandedOver?.call(hex, peer);
    if (_isOrigin(m)) {
      // Origin: the payload is ours and lives elsewhere (the archive blob, or
      // a file on disk that its owner manages). Record the handover and keep
      // the entry; never touch the source. Done once everyone it is owed to
      // has it.
      if (_targetsOf(m)
          .every((t) => MeshStore.instance.bulkHandedOver(hex, t))) {
        m['state'] = 'done';
      }
      _saveMeta(hex, m);
    } else {
      // Intermediate hop: payload custody moved on — drop our copy.
      try {
        File(_partPath(hex)).deleteSync();
      } catch (_) {}
      try {
        File(_metaPath(hex)).deleteSync();
      } catch (_) {}
      _log('handed ${m['name']} to $peer — spool copy dropped');
    }
  }

  /// Transfer ended without custody moving (link drop / politeness cycle).
  void transferEnded(Uint8List sha) {
    final hex = shaHex(sha);
    _activeSha.remove(hex);
    if (_cacheSha == hex) {
      _cacheSha = null;
      _cacheBytes = null;
    }
  }

  // --- housekeeping -----------------------------------------------------------

  int _usedBytes() {
    final d = _dir;
    if (d == null) return 0;
    var total = 0;
    try {
      for (final f in Directory(d).listSync()) {
        if (f is File && f.path.endsWith('.part')) total += f.lengthSync();
      }
    } catch (_) {}
    return total;
  }

  /// TTL + quota sweep. Never touches entries with a live transfer.
  void sweep() {
    if (!ready) return;
    final nowS = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final entries = _metas();
    for (final e in entries) {
      final ttl = (e.value['ttlUntil'] as num?)?.toInt() ?? 0;
      final done = e.value['state'] == 'done';
      if (_activeSha.contains(e.key)) continue;
      if (ttl < nowS || done && !_isOrigin(e.value)) {
        try {
          File(_partPath(e.key)).deleteSync();
        } catch (_) {}
        if (ttl < nowS) {
          try {
            File(_metaPath(e.key)).deleteSync();
          } catch (_) {}
        }
      }
    }
    var used = _usedBytes();
    if (used <= quotaBytes) return;
    // Oldest stalled partials go first (ready relay copies are custody —
    // they only leave via handover or TTL unless quota forces it).
    final victims = _metas()
      ..sort((a, b) => ((a.value['createdMs'] as num?) ?? 0)
          .compareTo((b.value['createdMs'] as num?) ?? 0));
    for (final phase in ['rx', 'ready']) {
      for (final e in victims) {
        if (used <= quotaBytes) return;
        if (e.value['state'] != phase || _activeSha.contains(e.key)) continue;
        try {
          final f = File(_partPath(e.key));
          if (f.existsSync()) {
            used -= f.lengthSync();
            f.deleteSync();
          }
          File(_metaPath(e.key)).deleteSync();
          _log('quota evicted ${e.value['name']}');
        } catch (_) {}
      }
    }
  }

  /// Snapshot for the Bluetooth wapp transfers view.
  List<Map<String, dynamic>> transfersJson() {
    final out = <Map<String, dynamic>>[];
    for (final e in _metas()) {
      final m = e.value;
      final part = File(_partPath(e.key));
      final have = part.existsSync()
          ? part.lengthSync()
          : (m['src'] == 'archive' ? (m['size'] as num?)?.toInt() ?? 0 : 0);
      out.add({
        'sha': e.key.substring(0, 12),
        'name': m['name'],
        'target': m['target'],
        'origin': m['origin'],
        'size': m['size'],
        'have': have,
        'state': m['state'],
        'active': _activeSha.contains(e.key),
      });
    }
    return out;
  }
}

class _DigestSink implements Sink<crypto.Digest> {
  crypto.Digest? value;
  @override
  void add(crypto.Digest data) => value = data;
  @override
  void close() {}
}
