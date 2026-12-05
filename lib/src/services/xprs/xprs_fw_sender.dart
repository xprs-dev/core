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

import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

import 'xprs_fw_wire.dart';
import 'xprs_id.dart';
import 'xprs_packet.dart';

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

  /// Chunks known not to be held by the station (empty before a 206).
  final List<int> _queue = [];
  final Set<int> _missing = {};
  int _sent = 0;
  int _deadline = 0;
  int _nextChunkAt = 0;
  int _tries = 0;
  int _rounds = 0;
  String _queryId = '';
  bool _sigSent = false;
  bool _blobSeen = false;
  bool _busy = false;

  String get shaHex => xfwHex(sha);

  /// Chunks the station holds, as far as the sender knows.
  int get held =>
      phase == XfwPhase.installing || phase == XfwPhase.done
          ? total
          : _missing.isNotEmpty
              ? total - _missing.length
              : _sent.clamp(0, total);

  /// When [tick] next has something to do (ms since epoch), or -1: the
  /// caller arms one timer for it instead of ticking on a period.
  int get wakeAt {
    switch (phase) {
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
      };

  /// Open the session. With [resume] the image is not sent again: the
  /// station is asked what it is missing (it keeps a session for the same
  /// `ver:` 30 minutes idle) and only that goes.
  Future<void> start({bool resume = false}) async {
    resuming = resume;
    _tries = 0;
    _rounds = 0;
    _sigSent = false;
    link.serveBlob(image, sha, approval85);
    await _open();
  }

  Future<void> _open() async {
    _tries++;
    final w = xfwUpdateWire(owner, target, xfwTs(DateTime.fromMillisecondsSinceEpoch(link.nowMs())),
        version: version, size: image.length, shaHex: shaHex);
    final id = await link.sendSigned(w);
    if (id == null) {
      _fail(0, 'this profile cannot sign the update command');
      return;
    }
    updateId = id;
    _set(XfwPhase.opening, 'Asking $target to take $version...');
    _deadline = link.nowMs() + openWaitMs;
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
      _askMissing();
      return;
    }
    // Opened. A station that knows XBLOB starts pulling on its own; give it
    // a moment before falling back to text.
    _set(XfwPhase.blob, 'It is ready; sending the image...');
    _deadline = link.nowMs() + blobWaitMs;
  }

  void _onQueryAnswer(int c, String m) {
    _queryId = '';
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
      _set(XfwPhase.text, 'All of it arrived; sending the approval...');
      return;
    }
    if (c == 206) {
      final miss = xfwParseMissing(m, count: total);
      _missing
        ..clear()
        ..addAll(miss);
      _queue
        ..clear()
        ..addAll(miss);
      _sigSent = false;
      _set(XfwPhase.text, 'Sending ${miss.length} pieces again...');
      return;
    }
    if (c == 500) {
      // The image did not hash: the station reset the session's blocks.
      _missing.clear();
      _queue
        ..clear()
        ..addAll(List<int>.generate(total, (i) => i));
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
        case XfwPhase.opening:
          if (now >= _deadline) {
            if (_tries >= openTries) {
              _fail(0, '$target did not answer. Is it in Bluetooth reach, and are you its owner?');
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
            _askMissing();
          } else if (now >= _deadline) {
            // Not started, or finished: ask what it holds. A blob that
            // completed ends in the station's "installing" answer anyway.
            _queue
              ..clear()
              ..addAll(_sent == 0 && _missing.isEmpty
                  ? List<int>.generate(total, (i) => i)
                  : const []);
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

  Future<void> _pump(int now) async {
    if (now < _nextChunkAt) return;
    if (_queue.isNotEmpty) {
      final n = _queue.removeAt(0);
      await link.sendDatagram(xfwChunkWire(owner, target, padded, n));
      _sent++;
      _missing.remove(n);
      _nextChunkAt = now + (1000 / chunksPerSecond).round();
      if (_sent % 50 == 0) onChange?.call();
      return;
    }
    if (!_sigSent) {
      await link.sendDatagram(xfwSigWire(owner, target, approval85));
      _sigSent = true;
      _nextChunkAt = now + 3000; // zfwq is answered at most once every 3 s
      return;
    }
    _askMissing();
  }

  void _askMissing() {
    _rounds++;
    final w = xfwQueryWire(owner, target);
    _set(XfwPhase.query, 'Asking $target what is still missing...');
    _deadline = link.nowMs() + queryWaitMs;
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
