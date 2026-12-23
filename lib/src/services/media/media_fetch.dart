/*
 * media_fetch — the one door the core opens to get the bytes behind a file:
 * reference, whoever wants them.
 *
 * A `file:<sha>.<ext>` reference is location-independent (XPRS.md §7.7): the
 * bytes may be a packet-lane away over a public hub, a bulk transfer over a
 * link, or on a torrent swarm, and any holder satisfies the reference. Which
 * lane to take is a transport decision, and transport decisions are the core's
 * (docs/architecture.md §3). So every caller — the chat render, a wapp's
 * `hal_media_fetch`, the remote API, a tap on a thumbnail — asks HERE, and this
 * decides:
 *
 *   1. Already held?            → done, re-use (the cheapest answer).
 *   2. Packet-lane sized (≤32 kB, or unknown)? → ask the holder for the whole
 *      file over §7.7.6, which is the ONLY lane that crosses a public hub, and
 *      race the internet ladder.
 *   3. Larger, and a link or an internet path reaches the holder, within the
 *      operator's ceiling → the bulk lane (cmd:file) racing the internet ladder.
 *   4. Larger, reachable only over a shared radio (BLE/LoRa) → WAIT for a tap:
 *      a photo over BLE jams the channel for everyone (operator's rule).
 *
 * Progress is unified across the three lanes into one reading, and completion —
 * whichever lane wins — is one event, because every lane ends in
 * [MediaArchive.putBytes] and [MediaArchive.onPut] is the single place that
 * fires. A wapp learns the state through `hal_media_state` and the `core.media`
 * topic; the host UI listens to [events]. Neither polls.
 *
 * This names no wapp and holds no bytes of its own (docs/architecture.md).
 */
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart';
import '../event_bus.dart';
import '../preferences_service.dart';
import '../receive/core_state.dart';
import '../reticulum/rns_service.dart';
import '../station/station_visits.dart';
import '../xprs/xprs_file_acl.dart';
import '../xprs/xprs_files.dart';
import '../mesh/mesh_bulk_spool.dart';
import '../xprs/xprs_inline_file.dart';
import '../xprs/xprs_lan.dart';
import '../xprs/xprs_packet.dart';
import '../xprs/xprs_publisher.dart';
import '../xprs/xprs_vocab.dart';
import 'media_ref_index.dart';

/// The largest file a conversation will take into the archive.
///
/// Attaching copies the bytes into a database blob, so the ceiling is what a
/// phone can hold in memory once, for one deliberate user action. Anything
/// bigger is shared from a folder, where the bulk lane streams it off disk
/// (docs/performance.md §8.9).
const int kMediaPutMaxBytes = 16 * 1024 * 1024;

/// Where the bytes of a referenced file are, right now.
enum MediaState { absent, seeking, fetching, ready, failed }

/// What lane [MediaFetch.decide] chose for a request.
enum MediaLane { packet, bulkAndInternet, internetOnly, wait }

/// A reading of one file's fetch, for a progress bar.
///
/// Every number is read from what this station already holds: bytes written,
/// pieces verified, answers received. Reading it sends nothing, so a screen
/// may ask as often as it redraws without touching the link (the progress of
/// a transfer must never cost the transfer its airtime).
class MediaProgress {
  const MediaProgress(this.state,
      {this.received = 0,
      this.total = 0,
      this.lane,
      this.holders = 0,
      this.holding = 0});
  final MediaState state;

  /// Bytes in hand and bytes in all, or pieces of pieces on the `pieces`
  /// lane: a ratio either way. [total] is 0 while unknown.
  final int received;
  final int total;

  /// The lane the bytes are arriving on: `visit`, `packet`, `bulk`,
  /// `internet`; null while nothing has arrived.
  final String? lane;

  /// Holders asked for the file, and how many of them said they hold it.
  final int holders;
  final int holding;
}

/// Fired when a file's fetch state moves (host-side listeners; the wapp side
/// is the coalesced `core.media` topic instead).
class MediaEvent extends AppEvent {
  MediaEvent(this.sha, this.state);
  final String sha; // 43-char base64url
  final MediaState state;
}

class MediaFetch {
  MediaFetch._();
  static final MediaFetch instance = MediaFetch._();

  /// The device's shared archive (bytes + `has`/`getMeta`). Injected by the
  /// core so this file needs no path knowledge and tests pass a temp one.
  MediaArchive? Function()? archive;

  /// This station's callsign, for the `f:` on a `cmd:file` ask. Injected.
  String Function()? selfCallsign;

  /// The internet resolution ladder (RNS content fetch → LAN Blossom → I2P →
  /// torrent, re-seed on success). Injected so the core does not reach into
  /// the wapp layer where the ladder currently lives. Returns true when the
  /// bytes are in the archive afterwards.
  Future<bool> Function(String sha, String ext, {String? from})? internetResolve;

  final Map<String, Completer<bool>> _inflight = {};

  /// Who a file in flight was asked of ([want]'s `from`), for as long as it
  /// is in flight.
  final Expando<Set<String>> _askedOf = Expando();
  final Map<String, MediaState> _state = {};

  final _events = StreamController<MediaEvent>.broadcast();
  Stream<MediaEvent> get events => _events.stream;

  int served = 0; // re-use hits
  int fetched = 0; // downloads that completed

  // ---- files a station listed on a visit (services/station) ---------------
  //
  // A room's listing names its files; the station that listed them is where
  // they are fetched, over the visit's own link, with the visit's session
  // (which is what opens a private room's files). Bounded: the newest
  // [_stationCap] hashes, since a listing can be any length.

  static const int _stationCap = 4000;
  final Map<String, String> _stationOf = {};
  final Map<String, (int, int)> _visitBytes = {};
  final Set<String> _visiting = {};
  int visitFetched = 0, visitFailed = 0;

  /// [station] listed the file [sha] (43-char base64url) on a visit.
  void noteStationFile(String sha, String station) {
    if (_stationOf.remove(sha) == null && _stationOf.length >= _stationCap) {
      _stationOf.remove(_stationOf.keys.first);
    }
    _stationOf[sha] = station;
  }

  /// Read [ref] from [station] over the visit, a part at a time into the
  /// archive (never whole on the heap), going on from what a stopped fetch
  /// left only within this run. The archive checks the hash; its onPut is
  /// what completes the want.
  Future<void> _runVisit(MediaRef ref, String station) async {
    final sha = ref.sha256;
    if (!_visiting.add(sha)) return;
    HostedUpload? w;
    var ok = false;
    try {
      final v = await StationVisits.instance.to(station);
      final a = archive?.call();
      if (v == null || a == null) return;
      w = await a.beginHostedAsync(ref.ext, originPubHex: '', tier: 2);
      if (w == null) return;
      final st = await v.fileParts('$sha.${ref.ext}', (part, offset, size) async {
        await w!.add(part);
        _visitBytes[sha] = (offset + part.length, size);
        if (_state[sha] != MediaState.ready) {
          _state[sha] = MediaState.fetching;
          _emit(sha, MediaState.fetching);
        }
      });
      if (st == 200) ok = await w.finish(expectKey: sha) != null;
    } catch (_) {
      // Counted below; the want's own timeout is not waited for.
    } finally {
      if (!ok) unawaited(w?.abort());
      _visiting.remove(sha);
      _visitBytes.remove(sha);
      if (ok) {
        visitFetched++;
      } else {
        visitFailed++;
        final waiter = _inflight.remove(sha);
        _state[sha] = MediaState.failed;
        _emit(sha, MediaState.failed);
        if (waiter != null && !waiter.isCompleted) waiter.complete(false);
      }
    }
  }

  /// The archive's [MediaArchive.onPut] target: bytes landed for [sha],
  /// whichever lane brought them. Completes any waiter and tells listeners.
  /// The core wires `mediaArchive.onPut = MediaFetch.instance.notePut`.
  void notePut(String sha, int size, String ext) {
    _state[sha] = MediaState.ready;
    final w = _inflight.remove(sha);
    if (w != null && !w.isCompleted) {
      fetched++;
      w.complete(true);
    }
    _emit(sha, MediaState.ready);
  }

  /// The lane for a file of [size] bytes, given whether a link/internet path
  /// reaches the holder ([link]), whether the only way to it is a shared radio
  /// ([bleOnly]), the operator's auto ceiling ([maxMb], 0 = never auto), and
  /// whether the user asked for it explicitly ([userTapped]). Pure; the whole
  /// policy in one testable place.
  static MediaLane decide({
    required int? size,
    required bool link,
    required bool bleOnly,
    required int maxMb,
    required bool userTapped,
  }) {
    if (size != null && size <= kInlineMaxBytes) return MediaLane.packet;
    // Unknown size, and a person asked for it over a link: the lanes that
    // carry any size. Left on the packet lane, a file over its cap was
    // refused there (403) and nothing else was tried, so a tap on a picture
    // whose size the message did not state fetched nothing. ([_runLanes]
    // sends the packet-lane ask too: for a small file it answers first.)
    if (size == null && userTapped && link) return MediaLane.bulkAndInternet;
    // Unknown size and nobody asked, or no link: treated as packet-lane
    // sized. The holder's 202/404 to a `have:AA` ask bounds it (the server
    // refuses `have:` above the cap), so a wrong guess costs one small ask,
    // never a large unasked transfer.
    if (size == null) return MediaLane.packet;
    final withinCeiling = maxMb > 0 && size <= maxMb * 1024 * 1024;
    if (userTapped) {
      return link ? MediaLane.bulkAndInternet : MediaLane.internetOnly;
    }
    // A shared radio is the only way there: never spend it on a large file
    // unasked — it jams the channel for everyone.
    if (bleOnly) return MediaLane.wait;
    if (link && withinCeiling) return MediaLane.bulkAndInternet;
    if (!link && withinCeiling) return MediaLane.internetOnly;
    return MediaLane.wait;
  }

  /// Get the bytes for [ref], for a message [from] a callsign, of [size] bytes
  /// (null unknown). [userTapped] lifts the auto-fetch ceilings. Completes true
  /// when the file is in the archive. Idempotent per sha: a second call while
  /// the first is in flight returns the same future, and one already held
  /// returns at once.
  Future<bool> want(MediaRef ref, {String? from, int? size, bool userTapped = false}) {
    final a = archive?.call();
    if (a == null) return Future.value(false);
    // Somebody of another network has no device here to ask.
    if (from != null && from.contains('@')) from = null;
    final sha = ref.sha256;
    if (a.has(sha)) {
      _state[sha] = MediaState.ready;
      served++;
      return Future.value(true);
    }
    final existing = _inflight[sha];
    if (existing != null) {
      // One request per hash, and one completer — but a PERSON tapping again
      // is not a duplicate, it is "try again". The asks are idempotent (a
      // `cmd:file` the holder already answered costs one packet) and the
      // holder may have become reachable, or the file may have been advertised,
      // since the first attempt. Without this the first tap owned the hash for
      // half an hour and every later tap was silently dropped on the floor.
      //
      // And a holder not named before is one more source, whoever asks: the
      // first ask may have named one that cannot answer, and everybody who
      // came after waited for it (a mail asked of its writer's address, so
      // that its gateway was never asked, 2026-12-23).
      final named = (from ?? '').trim().toUpperCase();
      final another =
          named.isNotEmpty && (_askedOf[existing] ??= {}).add(named);
      if (userTapped) {
        _runLanes(ref, from, size, userTapped: true);
      } else if (another) {
        final lane = _laneFor(from, size, userTapped: false);
        if (lane != MediaLane.wait) {
          _runLanes(ref, from, size, userTapped: false, lane: lane);
        }
      }
      return existing.future;
    }

    // Fill an unknown size and an unknown holder from what the message said
    // (the index), so the lane choice is right even when the caller did not
    // pass them. A tap on a thumbnail knows the hash and rarely knows who
    // shared it; without this, the one lane that can always answer — asking
    // the sender — was the one lane a tap could not use.
    final said = MediaRefIndex.instance.describe(sha);
    size ??= said?.size;
    if ((from == null || from.isEmpty) && (said?.from ?? '').isNotEmpty) {
      from = said!.from;
    }

    final station = _stationOf[sha];
    if (station != null) from = station;
    final lane = _laneFor(from, size,
        userTapped: userTapped, visited: station != null);

    if (lane == MediaLane.wait) {
      _state[sha] = MediaState.absent;
      return Future.value(false);
    }

    final done = Completer<bool>();
    _inflight[sha] = done;
    _askedOf[done] = {(from ?? '').trim().toUpperCase()};
    _state[sha] = MediaState.seeking;
    _emit(sha, MediaState.seeking);

    // Every lane below lands bytes via putBytes → onPut, which is what
    // completes `done`. A lane that fails on its own (404, ladder false) does
    // NOT complete it — a slower lane may still win — so a timeout guards the
    // whole request.
    _runLanes(ref, from, size, userTapped: userTapped, lane: lane);

    Timer(const Duration(minutes: 30), () {
      final w = _inflight.remove(sha);
      if (w != null && !w.isCompleted) {
        _state[sha] = a.has(sha) ? MediaState.ready : MediaState.failed;
        _emit(sha, _state[sha]!);
        w.complete(a.has(sha));
      }
    });
    return done.future;
  }

  /// [decide] for what reaches [from] now.
  MediaLane _laneFor(String? from, int? size,
      {required bool userTapped, bool visited = false}) {
    final link = visited ||
        (from != null && from.isNotEmpty &&
            RnsService.instance.filesReachable(from)) ||
        XprsLan.instance.peerCount > 0 ||
        _archiverReachable(from);
    final lanes = (from == null || from.isEmpty)
        ? const <String>{}
        : XprsPublisher.instance.reachableLanes(from);
    final bleOnly = lanes.contains('ble5') && !lanes.contains('reticulum') &&
        XprsLan.instance.peerCount == 0;
    return decide(
        size: size,
        link: link,
        bleOnly: bleOnly,
        maxMb: PreferencesService.instanceSync?.mediaAutoMaxMb ?? 10,
        userTapped: userTapped);
  }

  /// Set every lane [decide] chose going. Separate from [want] because a
  /// person tapping a picture that is already being fetched is asking for
  /// another attempt, not for a second transfer: the asks repeat, the
  /// completer does not.
  void _runLanes(MediaRef ref, String? from, int? size,
      {required bool userTapped, MediaLane? lane}) {
    final chosen = lane ??
        decide(
            size: size ?? MediaRefIndex.instance.describe(ref.sha256)?.size,
            link: (from != null && from.isNotEmpty &&
                    RnsService.instance.filesReachable(from)) ||
                XprsLan.instance.peerCount > 0 ||
                _archiverReachable(from),
            bleOnly: false,
            maxMb: PreferencesService.instanceSync?.mediaAutoMaxMb ?? 10,
            userTapped: userTapped);
    // Not here, and the person tapped it: the connector on this device that
    // brought its message (a bridge whose network still holds it) fetches
    // it again. It answers through the store, as every lane does.
    if (userTapped) _askConnector(ref);
    final station = _stationOf[ref.sha256];
    if (station != null) {
      // Listed by a station on a visit: its own link carries it, and its
      // session is what a private room's file needs. No other lane asks.
      if (chosen != MediaLane.wait) unawaited(_runVisit(ref, station));
      return;
    }
    // A public file whose sender declared archivers: asked of them first,
    // the sender's own device last (archiver.md, "Attachments of public
    // messages"). A phone is metered and asleep; its archivers are not.
    final via = senderArchivers(ref, from);
    if (via.first.isNotEmpty && chosen != MediaLane.wait) {
      _runFromArchivers(ref, from!, via.first, via.last, chosen);
      return;
    }
    switch (chosen) {
      case MediaLane.packet:
        _askPacketLane(ref, from);
        _runInternet(ref, from);
      case MediaLane.bulkAndInternet:
        // Size unknown: it may be small, and then the packet lane is the
        // quickest answer and the only one a holder without a session gives.
        if ((size ?? MediaRefIndex.instance.describe(ref.sha256)?.size) ==
            null) {
          _askPacketLane(ref, from);
        }
        _askBulkLane(ref, from);
        _runInternet(ref, from);
      case MediaLane.internetOnly:
        _runInternet(ref, from);
      case MediaLane.wait:
        break;
    }
  }

  /// The archivers [from] declared (`t:mailbox hold:`), in its order, split
  /// into the ones to ask first and the ones on a metered link, asked last
  /// (xprsArchiversByLink). Set by the host.
  ({List<String> first, List<String> last}) Function(String call)?
      archiversOf;

  static const _none = (first: <String>[], last: <String>[]);

  /// This station's own chosen archivers, split the same way: asked for a
  /// public file whose sender's archivers are not known here (their
  /// `t:mailbox` never reached this station). They hold it when the sender
  /// chose them too, and otherwise name who does (12.9.2, `404 m:try`).
  /// Set by the host.
  ({List<String> first, List<String> last}) Function()? ownArchivers;

  /// The archivers to ask [ref] of before its sender [from]: the sender's
  /// declared archivers, at most [askArchivers] of those to ask first, when
  /// the file is public, and the metered ones to ask with the sender. Empty
  /// for a private file (it goes person to person, under its audience),
  /// for an unknown sender, and when neither the sender's archivers nor
  /// this station's own ([ownArchivers]) are known.
  ({List<String> first, List<String> last}) senderArchivers(
      MediaRef ref, String? from) {
    final sender = (from ?? '').trim().toUpperCase();
    final listOf = archiversOf;
    if (sender.isEmpty || listOf == null) return _none;
    if (!XprsFileAcl.instance.isOpen(ref.sha256Hex)) return _none;
    final self = selfCallsign?.call().trim().toUpperCase() ?? '';
    bool keep(String c) => c.isNotEmpty && c != sender && c != self;
    var split = listOf(sender);
    if (split.first.isEmpty && split.last.isEmpty) {
      split = ownArchivers?.call() ?? split;
    }
    return (
      first: split.first.where(keep).take(askArchivers).toList(),
      last: split.last.where(keep).toList(),
    );
  }

  /// The lanes of [chosen], asked of the sender's archivers [via]: the
  /// first of them on the packet lane and the internet lane, all of them
  /// on the bulk lane with [from] as the last resort (XprsFileFetch); and
  /// [from] itself on the packet and internet lanes only when none of them
  /// delivered within [XprsFileFetch.lastResortGrace].
  void _runFromArchivers(MediaRef ref, String from, List<String> via,
      List<String> metered, MediaLane chosen) {
    final self = selfCallsign?.call().trim().toUpperCase() ?? '';
    final small = chosen == MediaLane.packet;
    if (small) _askPacketLane(ref, via.first);
    if (self.isNotEmpty && chosen != MediaLane.internetOnly) {
      final a = archive?.call();
      final last = <String>{
        ...metered,
        from,
        if (a != null)
          for (final h in xprsKnownHolders(a, ref.sha256Hex))
            if (h != self && !via.contains(h)) h,
      }.toList();
      unawaited(XprsFileFetch.instance.fetch(
        archiver: via.first,
        shaHex: ref.sha256Hex,
        selfCallsign: self,
        ext: ref.ext,
        lastResort: last,
      ));
      for (final c in via.skip(1)) {
        unawaited(XprsFileFetch.instance.fetch(
            archiver: c, shaHex: ref.sha256Hex, selfCallsign: self,
            ext: ref.ext));
      }
    }
    _runInternet(ref, via.first);
    // The sender itself, once its archivers had their turn: a one-shot
    // deadline, nothing if the bytes came meanwhile.
    final sha = ref.sha256;
    Timer(XprsFileFetch.lastResortGrace, () {
      if (archive?.call()?.has(sha) ?? true) return;
      if (!_inflight.containsKey(sha)) return;
      if (small) _askPacketLane(ref, from);
      _runInternet(ref, from);
    });
  }

  /// Ask the holder to send the whole file over the packet lane: a `cmd:file`
  /// carrying `have:AA` (an all-zero map = "I have nothing, send everything",
  /// §7.7.6/§8.1). Signed by the publisher, which the holder's audience gate
  /// requires. No-op without a holder callsign or a self callsign.
  void _askPacketLane(MediaRef ref, String? from) {
    final self = selfCallsign?.call().trim().toUpperCase() ?? '';
    final dest = (from ?? '').trim().toUpperCase();
    if (self.isEmpty || dest.isEmpty) return;
    final wire = XprsPacket.of({
      't': 'command', 'f': self, 'd': dest, 'ts': xprsNowTs(),
      'cmd': 'file', 'file': ref.token.substring(5), 'have': 'AA',
    }).encode();
    unawaited(XprsPublisher.instance.publishWire(wire));
  }

  /// The bulk lane: a directed `cmd:file` that XprsFileFetch brackets, racing
  /// its own internet middle. Needs a holder callsign.
  /// The archivers this station would ask, in its choosing order: asked who
  /// holds a file when no holder is known. Set by the host.
  List<String> Function()? archivers;

  /// How many of them one fetch asks.
  static int askArchivers = 3;

  /// No holder named, and an archiver to ask is reachable over a link: the
  /// archivers will name the holders (12.9.2), so the lanes that carry any
  /// size are open.
  bool _archiverReachable(String? from) {
    if ((from ?? '').trim().isNotEmpty) return false;
    for (final c in (archivers?.call() ?? const <String>[]).take(askArchivers)) {
      if (RnsService.instance.filesReachable(c)) return true;
    }
    return false;
  }

  void _askBulkLane(MediaRef ref, String? from) {
    final self = selfCallsign?.call().trim().toUpperCase() ?? '';
    if (self.isEmpty) return;
    // The station that named the file, then every station known to hold it
    // (spec 12.9.2): one fetch, and each of them a source. Asking only the
    // sender left a file unfetchable whenever its sender was away, with
    // other holders in reach.
    final a = archive?.call();
    final holders = <String>[
      if ((from ?? '').trim().isNotEmpty) from!.trim().toUpperCase(),
      if (a != null)
        for (final h in xprsKnownHolders(a, ref.sha256Hex))
          if (h != self) h,
    ];
    // Nobody known to hold it: the archivers are the index (12.9.2). Each
    // one asked answers with the holders it knows (`404 m:try`), and the
    // fetch follows them; an archiver holding the bytes itself serves them.
    if (holders.isEmpty) {
      for (final c in archivers?.call() ?? const <String>[]) {
        if (c != self && holders.length < askArchivers) holders.add(c);
      }
    }
    for (final dest in holders.toSet()) {
      unawaited(XprsFileFetch.instance.fetch(
        archiver: dest,
        shaHex: ref.sha256Hex,
        selfCallsign: self,
        ext: ref.ext,
      ));
    }
  }

  void _runInternet(MediaRef ref, String? from) {
    final r = internetResolve;
    if (r == null) return;
    final sha = ref.sha256;
    if (_state[sha] == MediaState.seeking) {
      _state[sha] = MediaState.fetching;
      _emit(sha, MediaState.fetching);
    }
    unawaited(r(ref.sha256, ref.ext, from: from).catchError((_) => false));
  }

  /// A reading for [shaOrRef] (43-char base64url, hex, a token, or `<sha>.<ext>`).
  MediaProgress progress(String shaOrRef) {
    final sha = _shaOf(shaOrRef);
    final a = archive?.call();
    if (a != null && a.has(sha)) return const MediaProgress(MediaState.ready);
    final hex = sha.length == 64 ? sha : (MediaRef.b64uToHex(sha) ?? '');
    final h = hex.isEmpty ? null : XprsFileFetch.instance.holdersOf(hex);
    final holders = h?.asked ?? 0, holding = h?.accepted ?? 0;
    // Byte progress, first lane that reports.
    final visit = _visitBytes[sha];
    if (visit != null) {
      return MediaProgress(MediaState.fetching,
          received: visit.$1, total: visit.$2, lane: 'visit');
    }
    final inline = XprsInlineAsm.instance.progressOf(sha);
    if (inline != null) {
      return MediaProgress(MediaState.fetching,
          received: inline.received,
          total: inline.total,
          lane: 'packet',
          holders: holders,
          holding: holding);
    }
    // The bulk lane (a Bluetooth session): bytes written so far.
    final bulk =
        hex.isEmpty ? null : MeshBulkSpool.instance.inboundProgress(hex);
    if (bulk != null && bulk.received > 0) {
      return MediaProgress(MediaState.fetching,
          received: bulk.received,
          total: bulk.total,
          lane: 'bulk',
          holders: holders,
          holding: holding);
    }
    final shaBytes = _sha32(sha);
    if (shaBytes != null) {
      final rns = RnsService.instance.fileFetchProgress(shaBytes);
      if (rns != null && rns.received > 0) {
        final total = rns.total > 0 ? rns.total : (MediaRefIndex.instance.describe(sha)?.size ?? 0);
        return MediaProgress(MediaState.fetching,
            received: rns.received,
            total: total,
            lane: 'internet',
            holders: holders,
            holding: holding);
      }
    }
    final st = _state[sha] ?? MediaState.absent;
    return MediaProgress(st,
        total: MediaRefIndex.instance.describe(sha)?.size ?? 0,
        holders: holders,
        holding: holding);
  }

  /// What the message said about a hash (size, name, the original a preview
  /// stands for). Thin pass-through to the index, so callers have one place.
  MediaRefInfo? describe(String sha) => MediaRefIndex.instance.describe(sha);

  /// The file message [msgId] says it carries without naming it (size,
  /// name, and the file once described), or null.
  MediaAttachment? attachmentOf(String msgId) =>
      MediaRefIndex.instance.attachmentOf(msgId);

  /// The file of message [msgId], when the message carries one it does not
  /// name yet. Described already: the file, through [want]. Otherwise, on a
  /// person's tap only, from the connector on this device that brought the
  /// message ([XprsFileServer.fileOfMessage]); its bytes are reported under
  /// [msgId] ([progress], [events]) and the file it answers is the result.
  Future<MediaRef?> wantOfMessage(String msgId, {bool userTapped = false}) async {
    final known = attachmentOf(msgId)?.file;
    if (known != null) {
      return await want(known, userTapped: userTapped) ? known : null;
    }
    if (!userTapped) return null;
    final going = _messageInflight[msgId];
    if (going != null) return going;
    final get = XprsFileServer.instance.fileOfMessage(msgId);
    if (get == null) {
      _state[msgId] = MediaState.failed;
      _emit(msgId, MediaState.failed);
      return null;
    }
    _state[msgId] = MediaState.seeking;
    _emit(msgId, MediaState.seeking);
    final run = get((received, total) {
      _visitBytes[msgId] = (received, total);
      noteBytes(msgId);
    }).catchError((Object _) => null).then((token) {
      _visitBytes.remove(msgId);
      _messageInflight.remove(msgId);
      final ref = token == null ? null : MediaRef.parse(token);
      _state[msgId] = ref == null ? MediaState.failed : MediaState.ready;
      _emit(msgId, _state[msgId]!);
      return ref;
    });
    _messageInflight[msgId] = run;
    return run;
  }

  final Map<String, Future<MediaRef?>> _messageInflight = {};

  /// Whether a connector on this device brought the message carrying [sha]
  /// and can fetch it again (a bridge whose network still holds it): a file
  /// missing here is then offered for a tap, not searched for.
  bool fromConnector(String sha) {
    final msg = MediaRefIndex.instance.describe(sha)?.msg ?? '';
    return msg.isNotEmpty && XprsFileServer.instance.fileOfMessage(msg) != null;
  }

  /// The connector that brought the message carrying [ref], asked for its
  /// file ([XprsFileServer.fileOfMessage]); bytes reported under the file.
  void _askConnector(MediaRef ref) {
    final msg = MediaRefIndex.instance.describe(ref.sha256)?.msg ?? '';
    if (msg.isEmpty || _connectorAsked.contains(ref.sha256)) return;
    final get = XprsFileServer.instance.fileOfMessage(msg);
    if (get == null) return;
    _connectorAsked.add(ref.sha256);
    unawaited(get((received, total) {
      _visitBytes[ref.sha256] = (received, total);
      noteBytes(ref.sha256);
    }).catchError((Object _) => null).whenComplete(() {
      _visitBytes.remove(ref.sha256);
      _connectorAsked.remove(ref.sha256);
    }));
  }

  final Set<String> _connectorAsked = {};

  /// The full-resolution original the preview [previewSha] stands for, as
  /// the companion `t:file r:` named it (XPRS.md 7.7.7), or null.
  MediaRefInfo? originalOf(String previewSha) =>
      MediaRefIndex.instance.originalOf(previewSha);

  /// The original behind the carried preview [carriedSha] was just named
  /// ([MediaRefIndex.onOriginal]): whoever draws the preview is told through
  /// [events], under the preview's hash, and reads [originalOf] again. The
  /// state said is the preview's own; nothing about it changed.
  void noteDescribed(String carriedSha) {
    final st = _state[carriedSha] ??
        ((archive?.call()?.has(carriedSha) ?? false)
            ? MediaState.ready
            : MediaState.absent);
    _emit(carriedSha, st);
  }

  /// Bytes of [shaOrRef] (hex, base64url or a ref) landed on some lane: tell
  /// listeners [MediaState.fetching] so a progress bar redraws now, without
  /// a timer of its own. Coalesced to one event per file per [_progressGap]:
  /// chunks arrive tens of milliseconds apart, a redraw needs far fewer.
  void noteBytes(String shaOrRef) {
    final sha = _shaOf(shaOrRef);
    if (!_progressDue.add(sha)) return;
    Timer(_progressGap, () {
      _progressDue.remove(sha);
      if (_state[sha] == MediaState.ready) return;
      _state[sha] = MediaState.fetching;
      _emit(sha, MediaState.fetching);
    });
  }

  static const Duration _progressGap = Duration(milliseconds: 250);
  final Set<String> _progressDue = {};

  void _emit(String sha, MediaState st) {
    if (!_events.isClosed) _events.add(MediaEvent(sha, st));
    EventBus().fire(MediaEvent(sha, st));
    CoreState.instance.changed(CoreState.media);
  }

  static String _shaOf(String s) {
    var v = s.startsWith('file:') ? s.substring(5) : s;
    if (v.contains('.')) v = v.substring(0, v.indexOf('.'));
    if (v.length == 64) return MediaRef.hexToB64u(v) ?? v;
    return v;
  }

  static Uint8List? _sha32(String b64u) {
    try {
      final pad = (4 - b64u.length % 4) % 4;
      final b = base64Url.decode(b64u + ('=' * pad));
      return b.length == 32 ? b : null;
    } catch (_) {
      return null;
    }
  }
}
