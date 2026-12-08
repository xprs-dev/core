/// The phone as the sender of a firmware image to a station in reach
/// (`firmware/docs/update-carriers.md` section 2.7): the owner-signed
/// `cmd:update`, then the image — XBLOB on the 1:1 link when the station
/// starts it, `cmd:zfw` text chunks when it does not — then `cmd:zfwsig`
/// and `cmd:zfwq` rounds until the station says it is installing.
///
/// This is the state machine alone, written against [XfwLink] so the tests
/// drive it with a fake station and a fake clock; `xprs_fw_update.dart`
/// binds it to the publisher, the XBLOB endpoint and the results the ingest
/// hears. It replaces `tools/push_firmware_p1.py`'s loop for the phone.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:reticulum/reticulum.dart' show XprsCrypto;

import 'xprs_fw_wire.dart';
import 'xprs_id.dart';
import 'xprs_packet.dart';

/// Chunks a second down a route with LoRa on it. A chunk with its route is
/// about 245 bytes: 0.42 s on the `xprs` transfer channel (SF7, 125 kHz),
/// and the EU 869.4-869.65 MHz band gives each station 360 s of an hour.
/// One every five seconds keeps the relay inside that with room for the
/// answers, and keeps its queue from going stale (two minutes) while the
/// phone before it bridges each copy once; what is lost, zfwq asks again.
const double xfwRouteChunksPerSecond = 0.2;

/// What the sender needs from the world.
abstract class XfwLink {
  /// Sign [unsignedWire] with the owner's key and send it to the target;
  /// the section 5 identifier of what was sent, or null when it could not be.
  Future<String?> sendSigned(String unsignedWire);

  /// One unsigned packet, not filed (a chunk).
  Future<void> sendDatagram(String wire);

  /// Park the image so the station's XBLOB START finds it on the link.
  void serveBlob(Uint8List image, Uint8List sha, String approval85);
  void clearBlob();

  /// An XBLOB session is running on the link (the station started it).
  bool get blobActive;

  int nowMs();
}

enum XfwPhase {
  idle,
  leasing, // cmd:zchan to the target, then to each LoRa relay on the route
  opening, // cmd:update sent, waiting for the station's 202
  blob, // the station pulls the image by XBLOB
  text, // zfw chunks going out
  query, // zfwq rounds
  installing, // the station said "installing"
  done,
  failed,
  cancelled,
}

class XfwSender {
  XfwSender({
    required this.link,
    required this.owner,
    required this.target,
    required this.board,
    required this.version,
    required this.image,
    required this.approval85,
    this.chunksPerSecond = 6,
    this.window = 64,
    this.relay = '',
    this.lease = const [],
    this.leaseMinutes = 120,
    this.onChange,
  })  : sha = Uint8List.fromList(crypto.sha256.convert(image).bytes),
        padded = xfwPadded(image),
        total = xfwChunkCount(image.length);

  final XfwLink link;
  final String owner, target, board, version, approval85;
  final Uint8List image, sha, padded;
  final int total;

  /// Pacing of text chunks. A GATT session carries far more; the receiver
  /// erases a flash page the first time a chunk needs it, and that page
  /// erase is what this gives room for.
  final double chunksPerSecond;
  final void Function()? onChange;

  /// The route (XPRS.md 9.2.2), `A,B`: the stations every packet of the
  /// transfer passes through, in order. They only forward -- they store
  /// nothing and need no internet; the image goes from this sender to the
  /// target as ordinary packets (update-carriers.md 4). Empty: in reach.
  final String relay;

  /// The stations whose LoRa radio moves to the `xprs` transfer channel
  /// for the transfer (`cmd:zchan`, 2.3): the target first, then the LoRa
  /// relays from the target's end of the route back, so that each move
  /// cuts off nobody still to be asked.
  final List<String> lease;
  final int leaseMinutes;

  bool get routed => relay.isNotEmpty;
  List<String> get _route => relay.isEmpty ? const [] : relay.split(',');

  /// The part of the route that reaches [station]: the whole of it for the
  /// target, the stations before it for a relay on it.
  String _relayTo(String station) {
    final i = _route.indexWhere((r) => r.toUpperCase() == station.toUpperCase());
    return i < 0 ? relay : _route.take(i).join(',');
  }

  // A route is a phone bridging a LAN to Bluetooth and a station to LoRa:
  // copies are missed and re-sent a minute apart (one identifier once a
  // minute per relay), so its answers come in minutes, not seconds.
  static const routeWaitMs = 150000;
  int get _openWait => routed ? routeWaitMs : openWaitMs;
  int get _openTries => routed ? 5 : openTries;
  bool _unconfirmed = false;
  int get _queryWait => routed ? routeWaitMs : queryWaitMs;

  // Timings (ms). Field names, not magic numbers, so the tests can read them.
  static const openWaitMs = 20000;
  static const openTries = 3;
  static const blobWaitMs = 8000;
  static const queryWaitMs = 30000;
  static const queryRounds = 20;
  static const installWaitMs = 180000;

  XfwPhase phase = XfwPhase.idle;
  String message = '';
  int code = 0;
  String updateId = '';
  bool resuming = false;

  /// Chunks to send again, ahead of any new one: the holes the station
  /// named in its last 206, below [_next].
  final List<int> _queue = [];

  /// The first chunk never sent. Chunks go in windows of [window]: after
  /// each, the station is asked what it is missing and the holes go again
  /// before the next window starts. Sending the whole image first and
  /// asking afterwards let the holes pile up until the station's answer
  /// listing them no longer fitted one packet, and the transfer stalled
  /// with three quarters of the image there (bench 2026-12-07, P1-Pro).
  int _next = 0;
  int _windowSent = 0;

  /// New chunks sent between two asks.
  final int window;
  final Set<int> _missing = {};
  int _sent = 0;
  int _deadline = 0;
  int _nextChunkAt = 0;
  int _tries = 0;
  int _rounds = 0;
  String _queryId = '';
  String _leaseId = '';
  int _leaseAt = 0;
  bool _sigSent = false;
  bool _blobSeen = false;
  bool _busy = false;

  String get shaHex => xfwHex(sha);

  /// Chunks the station holds, as far as the sender knows.
  int get held =>
      phase == XfwPhase.installing || phase == XfwPhase.done
          ? total
          : (_next - _missing.where((n) => n < _next).length).clamp(0, total);

  /// When [tick] next has something to do (ms since epoch), or -1: the
  /// caller arms one timer for it instead of ticking on a period.
  int get wakeAt {
    switch (phase) {
      case XfwPhase.leasing:
      case XfwPhase.opening:
      case XfwPhase.query:
      case XfwPhase.installing:
      case XfwPhase.blob:
        return _deadline;
      case XfwPhase.text:
        return _nextChunkAt;
      default:
        return -1;
    }
  }

  /// The XBLOB endpoint said a pull started or ended: act now, not at the
  /// next deadline.
  Future<void> onBlob(bool active) async {
    if (phase != XfwPhase.blob) return;
    if (active) {
      _blobSeen = true;
      _deadline = link.nowMs() + queryWaitMs;
    } else if (_blobSeen) {
      _deadline = link.nowMs();
      await tick();
    }
  }

  bool get finished =>
      phase == XfwPhase.done || phase == XfwPhase.failed || phase == XfwPhase.cancelled;

  Map<String, Object> toJson() => {
        'phase': phase.name,
        'target': target,
        'board': board,
        'version': version,
        'size': image.length,
        'sha': shaHex,
        'done': held,
        'total': total,
        'missing': _missing.length,
        'code': code,
        'message': message,
        'resuming': resuming,
        if (routed) 'relay': relay,
      };

  /// Open the session. With [resume] the image is not sent again: the
  /// station is asked what it is missing (it keeps a session for the same
  /// `ver:` 30 minutes idle) and only that goes.
  /// What a route adds to every packet by the time it arrives: ` via:` and
  /// each station on it (XPRS.md 4: 250 bytes on every transport, and the
  /// sender leaves room for a via: it will never see).
  int get _viaRoom => routed ? ' via:'.length + relay.length : 0;

  /// The longest packet of the transfer, with its route's via:.
  int get longestWire => [
        xfwChunkWire(owner, target, padded, total - 1, relay: relay).length,
        // A signed cmd:update: its words, then ` sig:` and 60 characters.
        xfwUpdateWire(owner, target, xfwTs(DateTime.utc(2026)),
                    version: version,
                    size: image.length,
                    shaHex: routed ? XprsCrypto.b85encode(sha) : shaHex,
                    relay: relay)
                .length +
            65,
        // The biggest chunk: 160 characters whatever the index's digits.
        XprsPacket.of({
          't': 'command',
          'f': owner,
          'd': target,
          'relay': relay,
          'cmd': 'zfw',
          'n': '${total - 1}',
          'm': '0' * 160,
        }).encode().length,
      ].reduce((a, b) => a > b ? a : b) + _viaRoom;

  Future<void> start({bool resume = false}) async {
    resuming = resume;
    if (longestWire > 250) {
      _fail(0, 'the route $relay is too long: a packet of this transfer would be '
          '$longestWire bytes with its via:, and 250 is the most any station carries');
      return;
    }
    _tries = 0;
    _rounds = 0;
    _sigSent = false;
    if (!routed) link.serveBlob(image, sha, approval85);
    _leaseAt = 0;
    if (lease.isNotEmpty) {
      await _askLease();
    } else {
      await _open();
    }
  }

  Future<void> _askLease() async {
    final who = lease[_leaseAt];
    final now = DateTime.fromMillisecondsSinceEpoch(link.nowMs());
    final w = xfwChanWire(owner, who, xfwTs(now),
        xfwTs(now.add(Duration(minutes: leaseMinutes))), relay: _relayTo(who));
    final id = await link.sendSigned(w);
    if (id == null) {
      _fail(0, 'this profile cannot sign the lease');
      return;
    }
    _leaseId = id;
    _tries++;
    _set(XfwPhase.leasing, 'Moving $who to the transfer channel...');
    _deadline = link.nowMs() + _openWait;
  }

  Future<void> _leased() async {
    _leaseId = '';
    _tries = 0;
    _leaseAt++;
    if (_leaseAt < lease.length) {
      await _askLease();
    } else {
      await _open();
    }
  }

  Future<void> _open() async {
    _tries++;
    final w = xfwUpdateWire(owner, target, xfwTs(DateTime.fromMillisecondsSinceEpoch(link.nowMs())),
        version: version, size: image.length, shaHex: routed ? XprsCrypto.b85encode(sha) : shaHex,
        relay: relay);
    final id = await link.sendSigned(w);
    if (id == null) {
      _fail(0, 'this profile cannot sign the update command');
      return;
    }
    updateId = id;
    _set(XfwPhase.opening, 'Asking $target to take $version...');
    _deadline = link.nowMs() + _openWait;
  }

  void cancel() {
    if (finished) return;
    link.clearBlob();
    _set(XfwPhase.cancelled, 'Stopped. Starting again resumes where it was.');
  }

  /// A `t:result` heard from anywhere; the ones for this transfer act.
  void onResult(XprsPacket p) {
    final r = xfwResult(p);
    if (r == null || finished) return;
    final from = (p['f'] ?? '').toUpperCase();
    if (_leaseId.isNotEmpty && r.r == _leaseId && phase == XfwPhase.leasing) {
      code = r.code;
      if (r.code == 200) {
        unawaited(_leased());
      } else {
        _fail(r.code, '$from would not move to the transfer channel: ${_explain(r.code, r.m)}');
      }
      return;
    }
    if (!from.startsWith(target.toUpperCase())) return;
    if (r.r == updateId) {
      _onUpdateAnswer(r.code, r.m);
    } else if (r.r == _queryId && _queryId.isNotEmpty) {
      _onQueryAnswer(r.code, r.m);
    }
  }

  void _onUpdateAnswer(int c, String m) {
    code = c;
    if (c == 202 && m.startsWith('installing')) {
      _installing(m);
      return;
    }
    if (phase == XfwPhase.installing) {
      // The answer from the firmware that came up: 200 the new one, 500 the
      // old one after a rollback (11.8).
      if (c == 200) {
        link.clearBlob();
        _set(XfwPhase.done, '$target runs $version');
      } else {
        _fail(c, m.isEmpty ? 'it did not keep the new firmware' : m);
      }
      return;
    }
    if (phase != XfwPhase.opening) return;
    if (c == 200) {
      link.clearBlob();
      _set(XfwPhase.done, m.isEmpty ? 'It already runs $version' : m);
      return;
    }
    if (c != 202) {
      _fail(c, _explain(c, m));
      return;
    }
    if (resuming) {
      // What it holds is unknown here: everything counts as sent once, and
      // its answer names the holes, which go a window at a time.
      _next = total;
      _askMissing();
      return;
    }
    if (routed) {
      // XBLOB is a 1:1 link; down a route the image goes as text.
      _startText(from: 0);
      _set(XfwPhase.text, 'Sending the image piece by piece down the route...');
      _nextChunkAt = link.nowMs();
      return;
    }
    // Opened. A station that knows XBLOB starts pulling on its own; give it
    // a moment before falling back to text.
    _set(XfwPhase.blob, 'It is ready; sending the image...');
    _deadline = link.nowMs() + blobWaitMs;
  }

  void _onQueryAnswer(int c, String m) {
    _queryId = '';
    _rounds = 0; // it answers: only asks in a row with no answer count
    code = c;
    if (c == 202) {
      _installing(m);
      return;
    }
    if (c == 200) {
      // "complete, send zfwsig": every chunk is there, the approval is not.
      _sigSent = false;
      _missing.clear();
      _queue.clear();
      _next = total;
      _set(XfwPhase.text, 'All of it arrived; sending the approval...');
      return;
    }
    if (c == 206) {
      // The station names everything it lacks, the part never sent too;
      // only the holes below the first unsent chunk go again, and they go
      // before anything new.
      final miss = xfwParseMissing(m, count: total);
      final holes = miss.where((n) => n < _next).toList();
      _missing
        ..clear()
        ..addAll(holes);
      _queue
        ..clear()
        ..addAll(holes);
      if (holes.isNotEmpty) _sigSent = false;
      _set(
          XfwPhase.text,
          holes.isEmpty
              ? 'Sending the image piece by piece ($held/$total)...'
              : 'Sending ${holes.length} pieces again first ($held/$total)...');
      return;
    }
    if (c == 500) {
      // The image did not hash: the station reset the session's blocks.
      _startText(from: 0);
      _sigSent = false;
      _set(XfwPhase.text, 'It did not add up at the station; sending it again...');
      return;
    }
    _fail(c, _explain(c, m));
  }

  void _installing(String m) {
    link.clearBlob();
    _missing.clear();
    _set(XfwPhase.installing,
        'It is installing $version and restarts; it keeps it once it runs well.');
    _deadline = link.nowMs() + installWaitMs;
  }

  /// Drive time: call every few hundred ms.
  Future<void> tick() async {
    if (_busy || finished) return;
    _busy = true;
    try {
      final now = link.nowMs();
      switch (phase) {
        case XfwPhase.leasing:
          if (now >= _deadline) {
            if (lease[_leaseAt].toUpperCase() == target.toUpperCase() && _tries >= _openTries) {
              // The target moves when it takes the lease, and its answer
              // leaves on the old channel once, down a road that loses
              // copies; another copy reaches it only if it has not moved.
              // So after the last one, go on: the update's own answer, on
              // the new channel, is the proof, and its silence says the
              // lease did not take.
              _unconfirmed = true;
              await _leased();
            } else if (_tries >= _openTries) {
              _fail(0, '${lease[_leaseAt]} did not answer the lease down the route');
            } else {
              await _askLease();
            }
          }
        case XfwPhase.opening:
          if (now >= _deadline) {
            if (_tries >= _openTries) {
              _fail(0, _unconfirmed
                  ? '$target did not answer on the transfer channel: it may not have taken the lease (its answer to it never came back)'
                  : routed
                  ? '$target did not answer down the route $relay'
                  : '$target did not answer. Is it in Bluetooth reach, and are you its owner?');
            } else {
              await _open();
            }
          }
        case XfwPhase.blob:
          if (link.blobActive) {
            _blobSeen = true;
            _deadline = now + queryWaitMs;
          } else if (_blobSeen) {
            // The pull ended: the station says "installing", or what is
            // still missing, which then goes as text.
            _blobSeen = false;
            // What the pull brought is the station's to say: ask, and send
            // only its holes.
            _next = total;
            _askMissing();
          } else if (now >= _deadline) {
            // Not started, or finished: ask what it holds. A blob that
            // completed ends in the station's "installing" answer anyway.
            if (_sent == 0 && _missing.isEmpty) _startText(from: 0);
            _set(XfwPhase.text, 'Sending the image piece by piece...');
          }
        case XfwPhase.text:
          await _pump(now);
        case XfwPhase.query:
          if (now >= _deadline) {
            if (_rounds >= queryRounds) {
              _fail(504, '$target stopped answering after $held/$total pieces');
            } else {
              _askMissing();
            }
          }
        case XfwPhase.installing:
          if (now >= _deadline) {
            // No word from the new firmware: it may simply be slow to announce.
            _set(XfwPhase.done,
                'It took $version and restarted; its next announcement says what it runs.');
          }
        default:
          break;
      }
    } finally {
      _busy = false;
    }
  }

  void _startText({required int from}) {
    _queue.clear();
    _missing.clear();
    _next = from;
    _windowSent = 0;
    _nextChunkAt = link.nowMs();
  }

  Future<void> _pump(int now) async {
    if (now < _nextChunkAt) return;
    final more = _queue.isNotEmpty || _next < total;
    if (more && _windowSent < window) {
      // Holes first, then the next new chunk.
      final n = _queue.isNotEmpty ? _queue.removeAt(0) : _next++;
      await link.sendDatagram(xfwChunkWire(owner, target, padded, n, relay: relay));
      _sent++;
      _windowSent++;
      _missing.remove(n);
      _nextChunkAt = now + (1000 / chunksPerSecond).round();
      if (_sent % 50 == 0) onChange?.call();
      return;
    }
    if (more) {
      // A window went: what is missing before going on.
      _askMissing();
      return;
    }
    if (!_sigSent) {
      await link.sendDatagram(xfwSigWire(owner, target, approval85, relay: relay));
      _sigSent = true;
      _nextChunkAt = now + 3000; // zfwq is answered at most once every 3 s
      return;
    }
    _askMissing();
  }

  void _askMissing() {
    _rounds++;
    _windowSent = 0;
    final w = xfwQueryWire(owner, target,
        relay: relay,
        ts: routed ? xfwTs(DateTime.fromMillisecondsSinceEpoch(link.nowMs())) : '');
    _set(XfwPhase.query, 'Asking $target what is still missing...');
    _deadline = link.nowMs() + _queryWait;
    // A zfwq is unsigned, like a chunk, but its answer is matched by id.
    final p = XprsPacket.parse(w);
    _queryId = p == null ? '' : xprsIdentifier(p);
    link.sendDatagram(w);
  }

  void _fail(int c, String m) {
    code = c;
    link.clearBlob();
    _set(XfwPhase.failed, m);
  }

  void _set(XfwPhase p, String m) {
    phase = p;
    message = m;
    onChange?.call();
  }

  static String _explain(int c, String m) {
    switch (c) {
      case 403:
        return m.contains('fwkey')
            ? 'It has no firmware key pinned, so it accepts no update over the air.'
            : m.contains('approval')
                ? 'The image is not approved for it: $m'
                : 'It does not take this command from you: ${m.isEmpty ? "not its owner?" : m}';
      case 408:
        return 'The command arrived too late (check this phone\'s clock).';
      case 413:
        return 'The image does not fit it: $m';
      case 429:
        return 'It is busy: try again in a minute.';
      default:
        return m.isEmpty ? 'It answered $c' : m;
    }
  }
}
