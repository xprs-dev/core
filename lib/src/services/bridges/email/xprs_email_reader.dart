/*
 * XprsEmailReader — opening what an e-mail gateway kept for this person
 * (app/docs/plan-email.md): the mail itself (`file:...eml`, sealed to them
 * with the gateway key) and, on request, each attachment (a sealed file of
 * its own, named in the mail).
 *
 * Asked by the Emails wapp through `hal_email` (the app): "open this mail",
 * "open this attachment". The bytes come through the one file door
 * (MediaFetch.want, from whoever holds them, the gateway first); they are
 * copied out of the media store in pieces and opened on a worker
 * (offThread), so neither a large mail nor a large file is ever on the UI
 * isolate. Told, not asked: every change is `core.email`, and the wapp reads
 * the state of the file it asked about ([mail], [attachment]).
 *
 * The mail opens with this person key and the gateway key (ECDH, as any
 * sealed message, XPRS.md 6.2); an attachment with a key made from that
 * shared key and the content hash the mail names (email_gateway.dart).
 */

import 'dart:async';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:hex/hex.dart';
import 'package:pointycastle/export.dart';
import 'package:reticulum/reticulum.dart';

import '../../../platform/core_host.dart';
import '../../../platform/fs.dart';
import '../../../platform/off_thread.dart';
import '../../../util/digest_sink.dart';
import '../../log_service.dart';
import '../../media/media_fetch.dart';
import '../../mesh/mesh_service.dart';
import '../../receive/core_state.dart';
import '../../station/email/email_gateway.dart'
    show emailAttachmentKey, emailHex;
import '../../station/email/email_read.dart';
import '../../xprs/xprs_sig.dart' show xprsProfileScalar;
import 'xprs_email_bridge.dart';

class XprsEmailReader {
  XprsEmailReader._();
  static final XprsEmailReader instance = XprsEmailReader._();

  static const String topic = CoreState.email;

  /// A mail larger than this is not opened (its attachments are apart, so
  /// a real one is far smaller).
  static const int maxMail = 8 * 1024 * 1024;

  final Map<String, Map<String, Object?>> _mails = {};
  final Map<String, Map<String, Object?>> _files = {};
  static const int _keep = 40;

  /// What is known of the mail [file]: `state` (`fetching`, `opening`,
  /// `ready`, `failed`), and `mail` once ready.
  Map<String, Object?> mail(String file) =>
      _mails[file] ?? {'file': file, 'state': 'none'};

  /// What is known of the attachment [file]: `state`, and `path` once ready.
  Map<String, Object?> attachment(String file) =>
      _files[file] ?? {'file': file, 'state': 'none'};

  void _set(Map<String, Map<String, Object?>> m, String file,
      Map<String, Object?> v) {
    m.remove(file);
    m[file] = {'file': file, ...v};
    while (m.length > _keep) {
      m.remove(m.keys.first);
    }
    CoreState.instance.changed(topic);
  }

  /// Open the mail [file] the gateway [gateway] kept. Idempotent.
  void open(String file, {required String gateway, int? size}) {
    final st = _mails[file]?['state'];
    if (st == 'ready' || st == 'fetching' || st == 'opening') return;
    unawaited(_open(file, gateway, size));
  }

  Future<void> _open(String file, String gateway, int? size) async {
    final ref = MediaRef.parse(file);
    final shared = _shared(gateway);
    if (ref == null || shared == null) {
      _set(_mails, file, {'state': 'failed', 'why': shared == null ? 'no key' : 'not a file'});
      return;
    }
    _set(_mails, file, {'state': 'fetching'});
    final enc = await _fetchToFile(ref, gateway, size, 'mail');
    if (enc == null) {
      _set(_mails, file, {'state': 'failed', 'why': 'not found'});
      return;
    }
    _set(_mails, file, {'state': 'opening'});
    try {
      final m = await offThread(_openMail, (enc, shared), debugLabel: 'email-open');
      _set(_mails, file, m == null
          ? {'state': 'failed', 'why': 'does not open'}
          : {'state': 'ready', 'mail': m});
    } catch (e) {
      LogService.instance.add('email: could not open a mail: $e');
      _set(_mails, file, {'state': 'failed', 'why': 'does not open'});
    } finally {
      await _delete(enc);
    }
  }

  /// Open the attachment [file] (content hash [sha256], hex) and hand it to
  /// the system viewer. Idempotent.
  void openAttachment(
      {required String file,
      required String sha256,
      required String name,
      required String gateway,
      int? size}) {
    final st = _files[file];
    if (st?['state'] == 'ready') {
      unawaited(CoreHost.openFile('${st!['path']}'));
      return;
    }
    if (st?['state'] == 'fetching' || st?['state'] == 'opening') return;
    unawaited(_attachment(file, sha256, name, gateway, size));
  }

  Future<void> _attachment(String file, String sha256, String name,
      String gateway, int? size) async {
    final ref = MediaRef.parse(file);
    final shared = _shared(gateway);
    if (ref == null || shared == null || sha256.length != 64) {
      _set(_files, file, {'state': 'failed'});
      return;
    }
    _set(_files, file, {'state': 'fetching'});
    final enc = await _fetchToFile(ref, gateway, size, 'att');
    if (enc == null) {
      _set(_files, file, {'state': 'failed', 'why': 'not found'});
      return;
    }
    final dir = await _dir('open/${sha256.substring(0, 16)}');
    final out = '$dir/${_safeName(name)}';
    _set(_files, file, {'state': 'opening'});
    try {
      final ok = await offThread(
          _openAttachment, (enc, out, shared, sha256), debugLabel: 'email-att');
      if (!ok) {
        _set(_files, file, {'state': 'failed', 'why': 'does not open'});
        return;
      }
      _set(_files, file, {'state': 'ready', 'path': out});
      await CoreHost.openFile(out);
    } catch (e) {
      LogService.instance.add('email: could not open an attachment: $e');
      _set(_files, file, {'state': 'failed', 'why': 'does not open'});
    } finally {
      await _delete(enc);
    }
  }

  Uint8List? _shared(String gateway) {
    final key = XprsEmailBridge.instance.keyOf(gateway);
    final d = xprsProfileScalar();
    if (key == null || d == null) return null;
    try {
      return XprsCrypto.ecdhShared(d, Uint8List.fromList(HEX.decode(key)));
    } catch (_) {
      return null;
    }
  }

  /// The sealed bytes of [ref], fetched if need be and copied out of the
  /// media store in pieces to a work file; its path, or null.
  Future<String?> _fetchToFile(
      MediaRef ref, String gateway, int? size, String kind) async {
    final ok = await MediaFetch.instance
        .want(ref, from: gateway, size: size, userTapped: true);
    final media = MeshService.instance.media;
    if (!ok || media == null) return null;
    final total = media.sizeOf(ref.sha256);
    if (total == null || (kind == 'mail' && total > maxMail)) return null;
    final dir = await _dir('work');
    final path = '$dir/$kind-${ref.sha256.substring(0, 16)}';
    final sink = fs.file(path).openWrite();
    try {
      const piece = 256 * 1024;
      for (var off = 0; off < total; off += piece) {
        final n = total - off < piece ? total - off : piece;
        final b = media.readRange(ref.sha256, off, n);
        if (b == null) return null;
        sink.add(b);
      }
    } finally {
      await sink.close();
    }
    return path;
  }

  Future<String> _dir(String sub) async {
    final base = await CoreHost.appSupportDir() ?? '.';
    final d = '$base/email/$sub';
    await fs.directory(d).create(recursive: true);
    return d;
  }

  static Future<void> _delete(String path) async {
    try {
      await fs.file(path).delete();
    } catch (_) {}
  }

  static String _safeName(String name) {
    final n = name.replaceAll(RegExp(r'[/\\\x00-\x1f]'), '_').trim();
    return n.isEmpty || n == '.' || n == '..' ? 'file' : n;
  }
}

/// On a worker: the sealed mail at [job.$1] (IV, then AES-256-CBC under
/// the shared key) opened and read.
Future<Map<String, Object?>?> _openMail((String, Uint8List) job) async {
  final (path, shared) = job;
  final out = BytesBuilder(copy: false);
  final ok = await _decryptFile(path, shared, null, out.add);
  if (!ok) return null;
  return emailRead(out.takeBytes()).toJson();
}

/// On a worker: the attachment at [job.$1] opened to [job.$2], checked
/// against its content hash.
Future<bool> _openAttachment((String, String, Uint8List, String) job) async {
  final (path, out, shared, shaHex) = job;
  final (key, iv) = emailAttachmentKey(shared, HEX.decode(shaHex));
  final sink = fs.file(out).openWrite();
  final sha = DigestSink();
  final hasher = crypto.sha256.startChunkedConversion(sha);
  var ok = false;
  try {
    ok = await _decryptFile(path, key, iv, (b) {
      sink.add(b);
      hasher.add(b);
    });
  } finally {
    await sink.close();
  }
  hasher.close();
  if (!ok || emailHex(sha.value?.bytes ?? const []) != shaHex) {
    await XprsEmailReader._delete(out);
    return false;
  }
  return true;
}

/// AES-256-CBC with PKCS#7 padding, read in pieces; [iv] null means the
/// file starts with it. The last block is held back to take the padding off.
Future<bool> _decryptFile(String path, Uint8List key, Uint8List? iv,
    void Function(Uint8List) out) async {
  final pending = BytesBuilder(copy: true);
  CBCBlockCipher? c;
  Uint8List? last;
  void start(Uint8List v) {
    c = CBCBlockCipher(AESEngine())
      ..init(false, ParametersWithIV(KeyParameter(key), v));
  }

  if (iv != null) start(iv);
  await for (final chunk in fs.file(path).openRead()) {
    pending.add(chunk);
    if (c == null) {
      if (pending.length < 16) continue;
      final all = pending.takeBytes();
      start(Uint8List.sublistView(all, 0, 16));
      pending.add(Uint8List.sublistView(all, 16));
    }
    if (pending.length < 32) continue;
    final all = pending.takeBytes();
    // Keep at least one whole block back for the end.
    var full = all.length - all.length % 16;
    if (full == all.length) full -= 16;
    final dec = Uint8List(full);
    for (var o = 0; o < full; o += 16) {
      c!.processBlock(all, o, dec, o);
    }
    pending.add(Uint8List.sublistView(all, full));
    if (last != null) out(last);
    last = dec;
  }
  final rest = pending.takeBytes();
  if (c == null || rest.length != 16) return false;
  final tail = Uint8List(16);
  c!.processBlock(rest, 0, tail, 0);
  final pad = tail[15];
  if (pad < 1 || pad > 16) return false;
  for (var i = 16 - pad; i < 16; i++) {
    if (tail[i] != pad) return false;
  }
  if (last != null) out(last);
  out(Uint8List.sublistView(tail, 0, 16 - pad));
  return true;
}
