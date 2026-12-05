/// Firmware updates over the air, from the owner's phone: the one place the
/// Devices wapp's `hal_fwup_*` verbs reach (`firmware/docs/update-carriers.md`).
///
/// Two roads, one state:
/// - `via:"ble"` — the phone itself sends the image to a station in
///   Bluetooth reach ([XfwSender]): it dials the station's 1:1 link, signs
///   the `cmd:update`, and serves the image by XBLOB or `cmd:zfw` text;
/// - `via:"carrier"` — one of the owner's stations carries it ([XfwCarry]),
///   over XPRS LoRa for a station on a tower; the carrier fetches the image
///   from the publisher's folder and the phone sends only signed commands.
///
/// The image and its publisher approval come from the signed folder the
/// stations follow (`docs/firmware.json`, `members[]`): board, version,
/// sha256, size, url, and for a board that checks the `xprsfw1` approval
/// itself (the nRF52 stations), `approval`. The station checks everything
/// again; the phone checks the bytes it sends.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:http/http.dart' as http;

import '../log_service.dart';
import '../mesh/mesh_custody.dart';
import '../mesh/xblob_service.dart';
import '../mesh/mesh_service.dart';
import '../receive/core_state.dart';
import 'xprs_fw_carry.dart';
import 'xprs_fw_sender.dart';
import 'xprs_fw_wire.dart';
import 'xprs_id.dart';
import 'xprs_ingest.dart';
import 'xprs_packet.dart';
import 'xprs_publisher.dart';
import 'xprs_sig.dart';

/// One image in the publisher's folder.
class XfwMember {
  final String board, version, sha256, url, approval, zip, uf2, channel;
  final int size;
  const XfwMember({
    required this.board,
    required this.version,
    required this.sha256,
    required this.size,
    required this.url,
    this.approval = '',
    this.zip = '',
    this.uf2 = '',
    this.channel = '',
  });

  static XfwMember? fromJson(Map<String, dynamic> m, String channel) {
    final board = m['board'] as String? ?? '';
    final ver = m['version'] as String? ?? '';
    final sha = (m['sha256'] as String? ?? '').toLowerCase();
    final size = (m['size'] as num?)?.toInt() ?? 0;
    if (board.isEmpty || ver.isEmpty || sha.length != 64 || size <= 0) return null;
    return XfwMember(
      board: board,
      version: ver,
      sha256: sha,
      size: size,
      url: m['url'] as String? ?? '',
      approval: m['approval'] as String? ?? '',
      zip: m['zip'] as String? ?? '',
      uf2: m['uf2'] as String? ?? '',
      channel: channel,
    );
  }
}

/// The folder's members, newest per board first within each channel.
List<XfwMember> xfwParseFolder(String json) {
  final out = <XfwMember>[];
  final Map<String, dynamic> d;
  try {
    d = jsonDecode(json) as Map<String, dynamic>;
  } catch (_) {
    return out;
  }
  for (final ch in const ['beta', 'stable']) {
    final members = (d[ch] as Map?)?['members'] as List?;
    if (members == null) continue;
    for (final m in members) {
      if (m is! Map) continue;
      final x = XfwMember.fromJson(Map<String, dynamic>.from(m), ch);
      if (x != null) out.add(x);
    }
  }
  return out;
}

/// The member for [board]: [version] exactly when given, else the newest on
/// [channel] (beta also sees stable).
XfwMember? xfwPick(List<XfwMember> all, String board,
    {String version = '', String channel = 'stable'}) {
  XfwMember? best;
  for (final m in all) {
    if (m.board != board) continue;
    if (version.isNotEmpty) {
      if (m.version == version) return m;
      continue;
    }
    if (channel == 'stable' && m.channel != 'stable') continue;
    if (best == null || xfwVerCmp(m.version, best.version) > 0) best = m;
  }
  return best;
}

/// Version order: numbers left to right; a pre-release sorts below its
/// release (0.7.0-beta.1 < 0.7.0).
int xfwVerCmp(String a, String b) {
  List<String> split(String v) => v.split('-');
  final pa = split(a), pb = split(b);
  final na = pa.first.split('.'), nb = pb.first.split('.');
  for (var i = 0; i < 3; i++) {
    final x = int.tryParse(i < na.length ? na[i] : '0') ?? 0;
    final y = int.tryParse(i < nb.length ? nb[i] : '0') ?? 0;
    if (x != y) return x.compareTo(y);
  }
  final ra = pa.length > 1 ? pa.sublist(1).join('-') : '';
  final rb = pb.length > 1 ? pb.sublist(1).join('-') : '';
  if (ra == rb) return 0;
  if (ra.isEmpty) return 1;
  if (rb.isEmpty) return -1;
  final ia = int.tryParse(ra.split('.').last), ib = int.tryParse(rb.split('.').last);
  if (ia != null && ib != null) return ia.compareTo(ib);
  return ra.compareTo(rb);
}

class _CoreLink implements XfwLink {
  @override
  Future<String?> sendSigned(String unsignedWire) async {
    final signed = _sign(unsignedWire);
    if (signed == null) return null;
    await XprsPublisher.instance.publishWire(signed, verbatim: true);
    final p = XprsPacket.parse(signed);
    return p == null ? null : xprsIdentifier(p);
  }

  @override
  Future<void> sendDatagram(String wire) async {
    await XprsPublisher.instance.publishWire(wire, datagram: true);
  }

  @override
  void serveBlob(Uint8List image, Uint8List sha, String approval85) =>
      XblobService.instance.serveImage(image, sha, sig85: approval85);

  @override
  void clearBlob() => XblobService.instance.clearServe();

  @override
  bool get blobActive => XblobService.instance.active;

  @override
  int nowMs() => DateTime.now().millisecondsSinceEpoch;
}

class _CoreCarryLink implements XfwCarryLink {
  @override
  String? sign(String unsignedWire) => _sign(unsignedWire);

  @override
  Future<void> sendToCarrier(String signedWire, {required bool verbatim}) async {
    // The carrier's own instruction is an ordinary directed command; the
    // target's command it carries is handed over exactly as signed and not
    // filed as ours (it is the carrier's to air, once, now).
    await XprsPublisher.instance
        .publishWire(signedWire, verbatim: true, datagram: verbatim);
  }

  @override
  int nowMs() => DateTime.now().millisecondsSinceEpoch;
}

String? _sign(String unsignedWire) {
  final d = xprsProfileScalar();
  final p = XprsPacket.parse(unsignedWire);
  if (d == null || p == null) return null;
  return xprsSign(p, d).encode();
}

class XprsFwUpdate {
  XprsFwUpdate._();
  static final XprsFwUpdate instance = XprsFwUpdate._();

  static const folderUrl = 'https://xprs.dev/firmware/docs/firmware.json';

  /// The host's word on the 1:1 Bluetooth link (the core cannot see the
  /// radio). Set by the app; null on a host without Bluetooth.
  bool Function()? linkUp;

  /// Test seams.
  Future<String> Function(String url)? fetchText;
  Future<Uint8List> Function(String url)? fetchBytes;

  final Set<void Function()> listeners = {};

  XfwSender? _sender;
  XfwCarry? _carry;
  Timer? _wake;
  String _phase = 'idle'; // idle|fetching|dialing|<sender/carry phase>
  String _message = '';
  String _error = '';
  String _target = '';
  String _via = '';
  int _fetchDone = 0, _fetchTotal = 0;
  int _dialUntil = 0;
  Map<String, dynamic> _pending = const {};
  List<XfwMember>? _folder;
  bool _hooked = false;

  bool get busy =>
      _phase == 'fetching' ||
      _phase == 'dialing' ||
      (_sender != null && !_sender!.finished) ||
      (_carry != null && !_carry!.finished);

  Map<String, Object> state() {
    final s = <String, Object>{
      'phase': _sender?.phase.name ?? _carry?.phase.name ?? _phase,
      'busy': busy,
      'via': _via,
      'target': _target,
      'message': _sender?.message ?? _carry?.message ?? _message,
      'error': _error,
      'fetchDone': _fetchDone,
      'fetchTotal': _fetchTotal,
    };
    if (_phase == 'fetching' || _phase == 'dialing') {
      s['phase'] = _phase;
      s['message'] = _message;
    }
    if (_sender != null) s['send'] = _sender!.toJson();
    if (_carry != null) s['carry'] = _carry!.toJson();
    return s;
  }

  void _changed() {
    CoreState.instance.changed(CoreState.fwup);
    for (final l in List.of(listeners)) {
      try {
        l();
      } catch (_) {}
    }
  }

  void _hook() {
    if (_hooked) return;
    _hooked = true;
    XprsIngest.resultListeners.add((p) {
      if (_sender == null && _carry == null) return;
      _sender?.onResult(p);
      _carry?.onResult(p);
      _schedule();
    });
    XblobService.instance.sessionListeners.add((active) {
      final s = _sender;
      if (s == null) return;
      unawaited(s.onBlob(active).then((_) => _schedule()));
    });
  }

  Future<List<XfwMember>> folder({bool refresh = false}) async {
    if (_folder != null && !refresh) return _folder!;
    final text = await (fetchText ?? _getText)(folderUrl);
    return _folder = xfwParseFolder(text);
  }

  /// Start a transfer. [req]:
  ///   target   the station's callsign
  ///   board    its board id (as the catalogue names it)
  ///   ver      a version, or empty for the newest on [channel]
  ///   channel  "stable" | "beta"
  ///   via      "ble" | "carrier"
  ///   carrier  the owner's station that carries it (via:"carrier")
  ///   bearer   "lora" | "ble" (the carrier's bearer to the target)
  ///   lease    true: also send the cmd:zchan lease (target knows it)
  ///   resume   true: ask what is missing instead of sending everything
  /// False when busy or the request is incomplete ([state] says why).
  Future<bool> start(Map<String, dynamic> req) async {
    if (busy) return false;
    _hook();
    _sender = null;
    _carry = null;
    _error = '';
    _target = (req['target'] as String? ?? '').trim().toUpperCase();
    _via = req['via'] as String? ?? 'ble';
    final board = req['board'] as String? ?? '';
    final owner = MeshService.instance.tableCallsign.trim();
    if (_target.isEmpty || board.isEmpty) return _refuse('need target and board');
    if (owner.isEmpty) return _refuse('this device has no callsign yet');
    _set('fetching', 'Looking up the firmware for $board...');
    final XfwMember? m;
    try {
      m = xfwPick(await folder(refresh: true), board,
          version: req['ver'] as String? ?? '',
          channel: req['channel'] as String? ?? 'stable');
    } catch (e) {
      return _refuse('the firmware folder could not be read: $e');
    }
    if (m == null) return _refuse('no published firmware for $board');

    if (_via == 'carrier') {
      final carrier = (req['carrier'] as String? ?? '').trim().toUpperCase();
      if (carrier.isEmpty) return _refuse('which station carries it?');
      // The carrier checks the publisher's approval before it airs a byte
      // (update-carriers.md 2.2, apv:); the phone can only copy it.
      if (m.approval.length != 60) {
        return _refuse('the folder carries no approval for $board ${m.version} yet');
      }
      _carry = XfwCarry(
        link: _CoreCarryLink(),
        owner: owner,
        carrier: carrier,
        target: _target,
        version: m.version,
        size: m.size,
        shaHex: m.sha256,
        approval85: m.approval,
        bearer: req['bearer'] as String? ?? 'lora',
        lease: req['lease'] == true,
        onChange: _changed,
      );
      _phase = 'carry';
      final ok = await _carry!.start();
      _arm();
      _changed();
      return ok;
    }

    // From this phone: the bytes and the approval must be in hand.
    if (m.approval.length != 60 && _needsApproval(board)) {
      return _refuse('the folder carries no approval for $board ${m.version} yet');
    }
    final Uint8List image;
    try {
      _fetchTotal = m.size;
      image = await (fetchBytes ?? _getBytes)(m.url);
    } catch (e) {
      return _refuse('the image could not be downloaded: $e');
    }
    final sha = xfwHex(crypto.sha256.convert(image).bytes);
    if (image.length != m.size || sha != m.sha256) {
      return _refuse('the downloaded image does not match the folder');
    }
    _fetchDone = image.length;
    _pending = {...req, 'version': m.version};
    _sender = XfwSender(
      link: _CoreLink(),
      owner: owner,
      target: _target,
      board: board,
      version: m.version,
      image: image,
      approval85: m.approval,
      onChange: _changed,
    );
    // The 1:1 link to the station: an explicit station dial (no MSP session;
    // the link carries raw wires and XBLOB frames).
    GattPeer.callsign = _target;
    final dial = MeshSessionManager.instance.hooks.dial;
    if (linkUp?.call() != true) {
      if (dial == null || dial(_target) != true) {
        GattPeer.callsign = '';
        _sender = null;
        return _refuse('$_target is not in Bluetooth reach of this phone');
      }
      _dialUntil = DateTime.now().millisecondsSinceEpoch + 30000;
      _set('dialing', 'Connecting to $_target over Bluetooth...');
      _arm();
      return true;
    }
    _phase = 'send';
    await _sender!.start(resume: req['resume'] == true);
    _schedule();
    return true;
  }

  bool _needsApproval(String board) => board.startsWith('sensecap-');

  Future<void> cancel() async {
    final s = _sender, c = _carry;
    if (s != null) s.cancel();
    if (c != null && !c.finished) await c.stop();
    if (_phase == 'dialing') {
      GattPeer.callsign = '';
      _set('cancelled', 'Stopped.');
    }
    _changed();
    _schedule();
  }

  /// The host says the station link came up or went down.
  void onLinkChanged() {
    if (_phase == 'dialing' && linkUp?.call() == true) {
      _phase = 'send';
      unawaited(_sender!.start(resume: _pending['resume'] == true).then((_) => _schedule()));
    }
  }

  void _arm() => _schedule();

  /// One timer, set for the next thing that is due: a deadline, or the next
  /// chunk while chunks go out. Nothing runs between events otherwise.
  void _schedule() {
    _wake?.cancel();
    _wake = null;
    if (!busy) {
      if (_sender != null) GattPeer.callsign = '';
      final st = state();
      LogService.instance.add('FwUpdate: ${st['phase']} ${st['message']}');
      return;
    }
    var at = -1;
    if (_phase == 'dialing') at = _dialUntil;
    final s = _sender, c = _carry;
    if (s != null && !s.finished && _phase != 'dialing') at = s.wakeAt;
    if (c != null && !c.finished) {
      final w = c.wakeAt;
      if (w >= 0) at = at < 0 ? w : math.min(at, w);
    }
    if (at < 0) return;
    final wait = math.max(0, at - DateTime.now().millisecondsSinceEpoch);
    _wake = Timer(Duration(milliseconds: wait), () => unawaited(_onWake()));
  }

  Future<void> _onWake() async {
    if (_phase == 'dialing') {
      if (linkUp?.call() == true) {
        onLinkChanged();
        return;
      }
      if (DateTime.now().millisecondsSinceEpoch >= _dialUntil) {
        GattPeer.callsign = '';
        _sender = null;
        _refuse('the Bluetooth link to $_target did not come up');
      }
      _schedule();
      return;
    }
    await _sender?.tick();
    _carry?.tick();
    _schedule();
  }

  bool _refuse(String why) {
    _error = why;
    _set('failed', why);
    return false;
  }

  void _set(String phase, String message) {
    _phase = phase;
    _message = message;
    _changed();
  }

  static Future<String> _getText(String url) async {
    final r = await http.get(Uri.parse(url), headers: {'User-Agent': 'xprs-app'});
    if (r.statusCode != 200) throw Exception('HTTP ${r.statusCode}');
    return r.body;
  }

  static Future<Uint8List> _getBytes(String url) async {
    final r = await http.get(Uri.parse(url), headers: {'User-Agent': 'xprs-app'});
    if (r.statusCode != 200) throw Exception('HTTP ${r.statusCode}');
    return r.bodyBytes;
  }
}
