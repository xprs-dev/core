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
    show emailAttachmentKey, emailCbcOpen, emailFileRef, emailHex;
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

  /// An attachment larger than this is not fetched (a mail and its
  /// attachments are at most 10 MB at the gateway).
  static const int maxAttachment = 10 * 1024 * 1024;

  final Map<String, Map<String, Object?>> _mails = {};
  final Map<String, Map<String, Object?>> _files = {};
  static const int _keep = 40;

  /// The opened mails kept are bounded in characters too, not only in
  /// rows (performance.md 8.7): a row may be a long mail.
  static const int _keepChars = 2 * 1024 * 1024;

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
    int chars(Map<String, Object?> e) =>
        '${(e['mail'] as Map?)?['text'] ?? ''}'.length;
    var total = 0;
    for (final e in m.values) {
      total += chars(e);
    }
    while (m.length > 1 && (m.length > _keep || total > _keepChars)) {
      total -= chars(m.remove(m.keys.first)!);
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
    final ref = emailFileRef(file);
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
      // The HTML is not kept: the client shows the text, and the state is
      // read (as JSON) at every change.
      final html = m?.remove('html');
      _set(_mails, file, m == null
          ? {'state': 'failed', 'why': 'does not open'}
          : {
              'state': 'ready',
              'mail': {...m, 'has_html': '${html ?? ''}'.isNotEmpty}
            });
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
    final ref = emailFileRef(file);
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
    final dir = await _dir('work');
    final path = '$dir/$kind-${ref.sha256.substring(0, 16)}';
    final ok = await fetchToFile(ref, path,
        from: gateway,
        size: size,
        max: kind == 'mail' ? maxMail : maxAttachment,
        userTapped: true);
    return ok ? path : null;
  }

  /// [ref] through the one file door (MediaFetch.want, [from] the holder
  /// first), then copied out of the media store to [path] in pieces, so a
  /// large file is never whole on the heap. False when it is not had or is
  /// larger than [max]. Also the gateway's, for mail going out.
  static Future<bool> fetchToFile(MediaRef ref, String path,
      {required String from,
      int? size,
      int? max,
      bool userTapped = false}) async {
    final ok = await MediaFetch.instance
        .want(ref, from: from, size: size, userTapped: userTapped);
    final media = MeshService.instance.media;
    if (!ok || media == null) return false;
    final total = media.sizeOf(ref.sha256);
    if (total == null || (max != null && total > max)) return false;
    return copyOut(media, ref.sha256, total, path);
  }

  /// The [total] bytes of [sha] copied out of the media store to [path], a
  /// piece at a time.
  static Future<bool> copyOut(
      MediaArchive media, String sha, int total, String path) async {
    final sink = fs.file(path).openWrite();
    try {
      const piece = 256 * 1024;
      for (var off = 0; off < total; off += piece) {
        final n = total - off < piece ? total - off : piece;
        final b = media.readRange(sha, off, n);
        if (b == null) return false;
        sink.add(b);
        await sink.flush();
      }
    } finally {
      await sink.close();
    }
    return true;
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
  final ok = await emailCbcOpen(fs.file(path).openRead(), shared, null, out.add);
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
    ok = await emailCbcOpen(fs.file(path).openRead(), key, iv, (b) {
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
