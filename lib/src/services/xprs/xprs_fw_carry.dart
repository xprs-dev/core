/// The owner's side of a carried update (`firmware/docs/update-carriers.md`
/// section 2.2): ask one of the owner's stations (the carrier) to deliver a
/// signed `cmd:update` to a station it reaches — over XPRS LoRa for a
/// station on a tower — and follow its 202 / 206 / 200 reports.
///
/// The owner signs three things: the target's `cmd:update` (which the
/// carrier airs unchanged, as its own transmission, without `via:`), the
/// carrier's `cmd:zcarry` naming that command by its section 5 identifier,
/// and, for a target that knows it, the `cmd:zchan` lease that moves it to
/// the XPRS LoRa channel for the transfer (section 2.3). The carrier fetches
/// the image from the publisher's folder (`src:folder`) and checks the
/// approval itself, so the phone sends no image bytes on this road.
///
/// Written against [XfwCarryLink] so the tests play the carrier.
library;

import 'xprs_fw_wire.dart';
import 'xprs_id.dart';
import 'xprs_packet.dart';

abstract class XfwCarryLink {
  /// Sign [unsignedWire] with the owner's key; the signed wire, or null.
  String? sign(String unsignedWire);

  /// Send a signed wire to the carrier (directly or over Reticulum; the
  /// core's publisher picks the lane, and never relays an owner command).
  Future<void> sendToCarrier(String signedWire, {required bool verbatim});

  int nowMs();
}

enum XfwCarryPhase { idle, asking, working, delivered, done, failed, cancelled }

class XfwCarry {
  XfwCarry({
    required this.link,
    required this.owner,
    required this.carrier,
    required this.target,
    required this.version,
    required this.size,
    required this.shaHex,
    required this.approval85,
    this.bearer = 'lora',
    this.src = 'folder',
    this.lease = false,
    this.leaseMinutes = 120,
    this.onChange,
  });

  final XfwCarryLink link;
  final String owner, carrier, target, version, shaHex, bearer, src;

  /// The publisher's approval of the image, sent as `apv:`.
  final String approval85;
  final int size;

  /// Send the `cmd:zchan` lease too (a target running firmware that knows it).
  final bool lease;
  final int leaseMinutes;
  final void Function()? onChange;

  static const askWaitMs = 60000;
  static const silentMs = 15 * 60000;

  XfwCarryPhase phase = XfwCarryPhase.idle;
  String message = '';
  int code = 0;
  String carryId = '';
  String updateId = '';
  int done = 0, total = 0, missing = 0, air = 0, budget = 0;
  String end = '';
  int _deadline = 0;

  /// When [tick] next has something to do, or -1.
  int get wakeAt => finished ? -1 : _deadline;

  bool get finished => phase == XfwCarryPhase.done ||
      phase == XfwCarryPhase.failed ||
      phase == XfwCarryPhase.cancelled;

  Map<String, Object> toJson() => {
        'phase': phase.name,
        'carrier': carrier,
        'target': target,
        'version': version,
        'bearer': bearer,
        'done': done,
        'total': total,
        'missing': missing,
        'air': air,
        'budget': budget,
        'end': end,
        'code': code,
        'message': message,
      };

  /// Sign the pair (and the lease) and hand them to the carrier.
  Future<bool> start() async {
    if (approval85.length != 60) {
      _fail(0, 'the folder carries no approval for $version yet');
      return false;
    }
    final now = DateTime.fromMillisecondsSinceEpoch(link.nowMs());
    final ts = xfwTs(now);
    final upd = link.sign(xfwUpdateWire(owner, target, ts,
        version: version, size: size, shaHex: shaHex));
    final updP = upd == null ? null : XprsPacket.parse(upd);
    if (updP == null) {
      _fail(0, 'this profile cannot sign the update command');
      return false;
    }
    updateId = xprsIdentifier(updP);
    final carry = link.sign(xfwCarryWire(owner, carrier, ts,
        target: target, updateId: updateId, approval85: approval85, bearer: bearer, src: src));
    final carryP = carry == null ? null : XprsPacket.parse(carry);
    if (carryP == null) {
      _fail(0, 'this profile cannot sign the carrier command');
      return false;
    }
    carryId = xprsIdentifier(carryP);
    // The instruction first, then exactly the command it names, on the same
    // lane: the carrier takes the packet whose identifier is r:.
    await link.sendToCarrier(carry!, verbatim: false);
    await link.sendToCarrier(upd!, verbatim: true);
    if (lease) {
      final until = xfwTs(now.add(Duration(minutes: leaseMinutes)));
      final chan = link.sign(xfwChanWire(owner, target, ts, until));
      if (chan != null) await link.sendToCarrier(chan, verbatim: true);
    }
    _set(XfwCarryPhase.asking, 'Asking $carrier to bring $version to $target...');
    _deadline = link.nowMs() + askWaitMs;
    return true;
  }

  /// Stop the carrier's transfer (it forgets the image and the map).
  Future<void> stop() async {
    final w = link.sign(xfwCarryStopWire(
        owner, carrier, xfwTs(DateTime.fromMillisecondsSinceEpoch(link.nowMs())), target));
    if (w != null) await link.sendToCarrier(w, verbatim: false);
    _set(XfwCarryPhase.cancelled, 'Asked $carrier to stop.');
  }

  void onResult(XprsPacket p) {
    final r = xfwResult(p);
    if (r == null || finished) return;
    final from = (p['f'] ?? '').toUpperCase();
    if (r.r == carryId && from.startsWith(carrier.toUpperCase())) {
      _fromCarrier(r.code, r.m);
    } else if (r.r == updateId && from.startsWith(target.toUpperCase())) {
      _fromTarget(r.code, r.m);
    }
  }

  void _fromCarrier(int c, String m) {
    code = c;
    _deadline = link.nowMs() + silentMs;
    switch (c) {
      case 202:
        _set(XfwCarryPhase.working, '$carrier: $m');
      case 206:
        final pr = xfwCarryProgress(m);
        if (pr != null) {
          done = pr.done;
          total = pr.total;
          missing = pr.missing;
          air = pr.air;
          budget = pr.budget;
          end = pr.end;
        }
        _set(XfwCarryPhase.working, '$carrier: $m');
      case 429:
        // Waiting for the airtime ledger: not a failure.
        _set(XfwCarryPhase.working, '$carrier waits for airtime: $m');
      case 200:
        done = total;
        _set(XfwCarryPhase.delivered, '$carrier: $m');
      default:
        _fail(c, _explain(c, m));
    }
  }

  void _fromTarget(int c, String m) {
    code = c;
    if (c == 202 && m.startsWith('installing')) {
      _set(XfwCarryPhase.delivered,
          '$target is installing $version and restarts; it keeps it once it runs well.');
    } else if (c == 200 && phase == XfwCarryPhase.delivered) {
      _set(XfwCarryPhase.done, '$target runs $version');
    } else if (c == 200 && m.startsWith('already')) {
      _set(XfwCarryPhase.done, '$target already runs $version');
    } else if (c == 500 && m.contains('rolled back')) {
      _fail(c, '$target went back to its previous firmware: $m');
    }
  }

  void tick() {
    if (finished) return;
    if (link.nowMs() < _deadline) return;
    if (phase == XfwCarryPhase.asking) {
      _fail(502, '$carrier did not answer. It takes this only from its owner, '
          'directly (Bluetooth, the same WiFi) or over Reticulum.');
    } else if (phase == XfwCarryPhase.working) {
      _fail(504, '$carrier has said nothing for 15 minutes.');
    } else if (phase == XfwCarryPhase.delivered) {
      _set(XfwCarryPhase.done,
          '$target took $version; its next announcement says what it runs.');
    }
  }

  void _fail(int c, String m) {
    code = c;
    _set(XfwCarryPhase.failed, m);
  }

  void _set(XfwCarryPhase p, String m) {
    phase = p;
    message = m;
    onChange?.call();
  }

  static String _explain(int c, String m) => switch (c) {
        400 => 'The carrier did not understand: $m',
        403 => m.contains('approval')
            ? 'The image is not approved for that station: $m'
            : 'The carrier does not take this from you: $m',
        404 => 'The carrier did not find that firmware in the folder: $m',
        408 => 'The update command expired before it could be sent: start again.',
        409 => 'The carrier is already busy: $m',
        413 => 'The image does not fit that station: $m',
        502 => 'The station did not answer the carrier: $m',
        504 => m.isEmpty ? 'The station stopped answering.' : m,
        _ => m.isEmpty ? 'The carrier answered $c' : m,
      };
}
