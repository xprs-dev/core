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
import 'package:hex/hex.dart';
import 'package:http/http.dart' as http;

import '../log_service.dart';
import '../mesh/mesh_custody.dart';
import '../mesh/xblob_service.dart';
import '../mesh/mesh_service.dart';
import '../receive/core_state.dart';
import '../../platform/fs.dart';
import 'xprs_file_catalog.dart';
import 'xprs_fw_carry.dart';
import 'xprs_fw_folder.dart';
import 'xprs_fw_sender.dart';
import 'xprs_fw_wire.dart';
import 'xprs_id.dart';
import 'xprs_ingest.dart';
import 'xprs_packet.dart';
import 'xprs_publisher.dart';
import 'xprs_sig.dart';

export 'xprs_fw_folder.dart';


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
  /// Tests: the bytes of a file found through the catalog.
  Future<Uint8List> Function(XprsFileFound f)? fetchFound;
  XprsFileCatalog? catalog;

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

  Future<(XfwMember?, XprsFileFound?)> _meshMember(
          String board, String ver, String channel) =>
      xfwMeshMember(catalog ?? XprsFileCatalog.instance, board, ver, channel,
          needsApproval: _needsApproval(board),
          fetch: fetchFound ?? _getFound);

  /// The largest image fetched from a station near here: 8 MB, four times
  /// the biggest board's.
  static const int _maxImage = 8 * 1024 * 1024;

  /// The bytes of [f], fetched by digest from a station near here.
  Future<Uint8List> _getFound(XprsFileFound f) async {
    final dir = await fs.systemTempDirectory.createTemp('xfw');
    final path = await (catalog ?? XprsFileCatalog.instance)
        .fetch(f, destDir: dir.path);
    if (path == null) throw StateError('no station near here gave ${f.name}');
    // The sender works from the image in memory, as the web path does; it is
    // read in pieces into a buffer of the size the signed description gives,
    // and nothing near a firmware's size is taken (performance.md 8.9).
    if (f.size > _maxImage) throw StateError('${f.name} is ${f.size} bytes');
    final bytes = Uint8List(f.size);
    final raf = await fs.file(path).open();
    try {
      var at = 0;
      while (at < bytes.length) {
        final n = await raf.readInto(bytes, at, math.min(at + 65536, bytes.length));
        if (n <= 0) break;
        at += n;
      }
      if (at != bytes.length) throw StateError('${f.name} arrived short');
    } finally {
      await raf.close();
    }
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
    return bytes;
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
  ///   via      "ble" | "carrier" | "route"
  ///   carrier  the owner's station that carries it (via:"carrier")
  ///   relay    via:"route": the stations between, in order ("X1AB,X3CD"); they
  ///            only forward, the image goes from here (update-carriers.md 4)
  ///   leaseVia via:"route": the LoRa relays on it that move to the transfer
  ///            channel with the target (the target moves when lease is true)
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
    final ver = req['ver'] as String? ?? '';
    final channel = req['channel'] as String? ?? 'stable';
    XfwMember? m;
    // No web: the folder as the archivers keep it (the publisher's signed
    // descriptions), the bytes from whoever near here holds them.
    XprsFileFound? found;
    try {
      m = xfwPick(await folder(refresh: true), board,
          version: ver, channel: channel);
    } catch (e) {
      _set('fetching', 'No web here: asking the stations near here for the firmware for $board...');
      try {
        (m, found) = await _meshMember(board, ver, channel);
      } catch (e2) {
        return _refuse('the firmware folder could not be read ($e), '
            'and the stations near here did not give it ($e2)');
      }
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

    // From this device: the bytes and the approval must be in hand, whether
    // it reaches the station itself or down a route.
    if (m.approval.length != 60 && _needsApproval(board)) {
      return _refuse('the folder carries no approval for $board ${m.version} yet');
    }
    final Uint8List image;
    try {
      _fetchTotal = m.size;
      if (found != null) {
        _set('fetching', 'Fetching ${found.name} from a station near here...');
      }
      image = found != null
          ? await (fetchFound ?? _getFound)(found)
          : await (fetchBytes ?? _getBytes)(m.url);
    } catch (e) {
      return _refuse('the image could not be downloaded: $e');
    }
    final sha = xfwHex(crypto.sha256.convert(image).bytes);
    if (image.length != m.size || sha != m.sha256) {
      return _refuse('the downloaded image does not match the folder');
    }
    _fetchDone = image.length;
    _pending = {...req, 'version': m.version};
    if (_via == 'route') {
      final relay = (req['relay'] as String? ?? '').trim().toUpperCase().replaceAll(' ', '');
      if (relay.isEmpty) return _refuse('which stations are on the route?');
      final leaseVia = (req['leaseVia'] as String? ?? '')
          .toUpperCase()
          .split(',')
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty);
      _sender = XfwSender(
        link: _CoreLink(),
        owner: owner,
        target: _target,
        board: board,
        version: m.version,
        image: image,
        approval85: m.approval,
        relay: relay,
        lease: [
          if (req['lease'] == true) _target,
          // From the target's end of the route back: moving a relay cuts off
          // whoever is beyond it, so they are asked first.
          ...relay.split(',').reversed.where(leaseVia.contains),
        ],
        chunksPerSecond: xfwRouteChunksPerSecond,
        onChange: _changed,
      );
      _phase = 'send';
      await _sender!.start(resume: req['resume'] == true);
      _schedule();
      return true;
    }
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

/// The member for [board] from the publisher's signed descriptions the
/// archivers keep (XprsFileCatalog), and its approval from the folder's
/// approvals file, fetched by digest like the image. `stable` takes only
/// stable; `beta` the newest of either, as [xfwPick] does.
Future<(XfwMember?, XprsFileFound?)> xfwMeshMember(
  XprsFileCatalog cat, String board, String ver, String channel,
  {required bool needsApproval,
  required Future<Uint8List> Function(XprsFileFound f) fetch,
  String publisher = kXprsFirmwarePublisher,
  String keyHex = kXprsFirmwarePublisherKey}) async {
  final key = Uint8List.fromList(HEX.decode(keyHex));
  bool image(String n) {
    if (!n.startsWith('$board-') || !n.endsWith('.bin')) return false;
    final v = n.substring(board.length + 1, n.length - 4);
    if (v.isEmpty || v.codeUnitAt(0) < 0x30 || v.codeUnitAt(0) > 0x39) {
      return false; // a longer board name that starts with this one
    }
    return ver.isEmpty || v == ver;
  }

  final f = await cat.newest(publisher, key,
      tag: channel == 'stable' ? 'stable' : null, name: image);
  if (f == null) throw StateError('nobody described firmware for $board');
  final version = f.name.substring(board.length + 1, f.name.length - 4);
  var approval = '';
  if (needsApproval) {
    // The approvals of the same release: the same tag, the same moment.
    final a = cat
        .described(publisher, key,
            tag: f.tag, name: (n) => n == xfwApprovalsName(f.tag))
        .where((a) => a.tsMs == f.tsMs)
        .firstOrNull;
    if (a == null) {
      throw StateError('no approvals file for ${f.tag} described with ${f.name}');
    }
    final text = utf8.decode(await fetch(a), allowMalformed: true);
    approval = xfwApprovalIn(text, f.name);
  }
  return (
    XfwMember(
        board: board,
        version: version,
        sha256: f.shaHex,
        size: f.size,
        url: '',
        approval: approval,
        channel: f.tag),
    f
  );
}
