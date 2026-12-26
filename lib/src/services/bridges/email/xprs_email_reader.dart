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
import 'dart:convert';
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
import '../../xprs/xprs_file_acl.dart';
import '../../xprs/xprs_self.dart';
import '../../xprs/xprs_sig.dart' show xprsProfileScalar;
import 'xprs_email_bridge.dart';

class XprsEmailReader {
  XprsEmailReader._()
      : _scalar = xprsProfileScalar,
        _changed = (() => CoreState.instance.changed(topic)),
        _from = null;
  static final XprsEmailReader instance = XprsEmailReader._();

  /// The reader of somebody logged in on this station: with their key
  /// [scalar], told of changes by [changed], and a sealed file this station
  /// does not hold comes [from] their archives, given to them. What it opens is
  /// theirs alone, so nobody shares one, and nothing opened is written to disk.
  XprsEmailReader.of(BigInt scalar,
      {required void Function() changed,
      required Future<bool> Function(
              String ref, Future<void> Function(Uint8List part, int offset) put,
              {required String from, required int max})
          from})
      : _scalar = (() => scalar),
        _changed = changed,
        _from = from;

  static const String topic = CoreState.email;

  final BigInt? Function() _scalar;
  final void Function() _changed;
  final Future<bool> Function(
      String ref, Future<void> Function(Uint8List part, int offset) put,
      {required String from, required int max})? _from;

  bool get _guest => _from != null;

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
    _changed();
  }

  /// A mail up to this large may be opened as it arrives, with nobody asking
  /// (the owner, 2026-12-23): its attachments are files of their own, so
  /// nearly every mail is far below it.
  static const int autoMail = 1024 * 1024;

  /// Open the mail [file] the gateway [gateway] kept. Idempotent.
  ///
  /// [auto]: nobody asked for it. Then only up to [autoMail], and never where
  /// a shared radio is the only way to it (MediaFetch.decide); what cannot be
  /// had that way is `failed`, and a person opening the mail asks again.
  void open(String file,
      {required String gateway, int? size, bool auto = false}) {
    final st = _mails[file]?['state'];
    if (st == 'ready' || st == 'opening') return;
    if (auto && (size == null || size <= 0 || size > autoMail)) return;
    if (st == 'fetching') {
      // Fetched unasked so far, and now a person waits for it: every lane.
      final ref = auto ? null : emailFileRef(file);
      if (ref != null) {
        unawaited(MediaFetch.instance
            .want(ref, from: gateway, size: size, userTapped: true));
      }
      return;
    }
    unawaited(_open(file, gateway, size, auto));
  }

  Future<void> _open(
      String file, String gateway, int? size, bool auto) async {
    final ref = emailFileRef(file);
    if (ref == null || _keysOf(gateway).isEmpty) {
      _failed(_mails, file, ref == null ? 'not a file' : 'no key');
      return;
    }
    _set(_mails, file, {'state': 'fetching'});
    final enc = await _fetchToFile(ref, gateway, size, 'mail', tapped: !auto);
    if (enc == null) {
      _failed(_mails, file, 'not found');
      return;
    }
    _set(_mails, file, {'state': 'opening'});
    try {
      final m = await offThread(_openMail, (enc, _keysOf(gateway)),
          debugLabel: 'email-open');
      // The HTML is not kept: the client shows the text, and the state is
      // read (as JSON) at every change.
      final html = m?.remove('html');
      if (m == null) {
        _failed(_mails, file, 'does not open');
      } else {
        _set(_mails, file, {
          'state': 'ready',
          'mail': {...m, 'has_html': '${html ?? ''}'.isNotEmpty}
        });
      }
    } catch (e) {
      _failed(_mails, file, 'does not open: ${e.runtimeType}');
    } finally {
      await _delete(enc);
    }
  }

  /// Attachments a person asked to see, shown as soon as they are open.
  final Set<String> _toView = {};

  /// Open the attachment [file] (content hash [sha256], hex) and, with
  /// [view], hand it to the system viewer. Without it the file is only made
  /// readable ([attachment] has its `path`): a picture shown inside its mail,
  /// fetched like a mail nobody asked for. [type] is what the mail says it
  /// is, for a name without an ending. Idempotent.
  void openAttachment(
      {required String file,
      required String sha256,
      required String name,
      required String gateway,
      int? size,
      String type = '',
      bool view = true}) {
    if (_guest) {
      unawaited(_text(file, sha256, gateway, size));
      return;
    }
    final st = _files[file];
    if (st?['state'] == 'ready') {
      if (view) unawaited(CoreHost.openFile('${st!['path']}'));
      return;
    }
    if (view) _toView.add(file);
    if (st?['state'] == 'opening') return;
    if (st?['state'] == 'fetching') {
      final ref = view ? emailFileRef(file) : null;
      if (ref != null) {
        unawaited(MediaFetch.instance
            .want(ref, from: gateway, size: size, userTapped: true));
      }
      return;
    }
    unawaited(_attachment(
            file, sha256, _named(name, type), gateway, size, view)
        .whenComplete(() => _toView.remove(file)));
  }

  /// An attachment larger than this is not shown in a terminal.
  static const int maxText = 256 * 1024;

  /// The words of an attachment, for a terminal: opened in memory, `text` once
  /// ready. One that is no text is `failed` and says so.
  Future<void> _text(String file, String sha256, String gateway, int? size) async {
    final st = _files[file]?['state'];
    if (st == 'ready' || st == 'fetching' || st == 'opening') return _changed();
    final ref = emailFileRef(file);
    if (ref == null || _keysOf(gateway).isEmpty || sha256.length != 64) {
      return _failed(_files, file, ref == null ? 'not a file' : 'no key');
    }
    if ((size ?? 0) > maxText) return _failed(_files, file, 'too large');
    _set(_files, file, {'state': 'fetching'});
    final enc = await _fetchToFile(ref, gateway, null, 'att', tapped: true);
    if (enc == null) return _failed(_files, file, 'not found');
    _set(_files, file, {'state': 'opening'});
    try {
      final t = await offThread(_openText, (enc, _keysOf(gateway), sha256),
          debugLabel: 'email-text');
      t == null
          ? _failed(_files, file, 'not text')
          : _set(_files, file, {'state': 'ready', 'text': t});
    } catch (e) {
      _failed(_files, file, 'does not open: ${e.runtimeType}');
    } finally {
      await _delete(enc);
    }
  }

  /// [name] with the ending of its [type] when it has none.
  static String _named(String name, String type) {
    if (RegExp(r'\.[A-Za-z0-9]{1,8}$').hasMatch(name)) return name;
    final ext = const {
      'image/jpeg': 'jpg', 'image/png': 'png', 'image/gif': 'gif', //
      'image/webp': 'webp', 'application/pdf': 'pdf',
    }[type.toLowerCase()];
    return ext == null ? name : '$name.$ext';
  }

  Future<void> _attachment(String file, String sha256, String name,
      String gateway, int? size, bool view) async {
    final ref = emailFileRef(file);
    if (ref == null || _keysOf(gateway).isEmpty || sha256.length != 64) {
      _failed(_files, file, ref == null ? 'not a file' : 'no key');
      return;
    }
    _set(_files, file, {'state': 'fetching'});
    final enc = await _fetchToFile(ref, gateway, size, 'att', tapped: view);
    if (enc == null) {
      _failed(_files, file, 'not found');
      return;
    }
    await (_swept ??= _sweep());
    final dir = await _dir('open/${sha256.substring(0, 16)}');
    final out = '$dir/${_safeName(name)}';
    _set(_files, file, {'state': 'opening'});
    try {
      final ok = await offThread(
          _openAttachment, (enc, out, _keysOf(gateway), sha256),
          debugLabel: 'email-att');
      if (!ok) {
        _failed(_files, file, 'does not open');
        return;
      }
      _set(_files, file, {'state': 'ready', 'path': out});
      if (_toView.contains(file)) await CoreHost.openFile(out);
    } catch (e) {
      _failed(_files, file, 'does not open: ${e.runtimeType}');
    } finally {
      await _delete(enc);
    }
  }

  /// Attachments are opened to plain files, for a viewer to read. Those of an
  /// earlier run go before the first of this one is written: the sealed file
  /// is kept, and opens again in a moment.
  Future<void>? _swept;
  Future<void> _sweep() async {
    try {
      final base = await CoreHost.appSupportDir() ?? '.';
      final d = fs.directory('$base/email/open');
      if (await d.exists()) await d.delete(recursive: true);
    } catch (_) {/* in use by a viewer: the next run takes it */}
  }

  /// [file] could not be had, and the log says why: a page can only say that
  /// it did not work.
  void _failed(Map<String, Map<String, Object?>> m, String file, String why) {
    LogService.instance.add('email: ${identical(m, _mails) ? 'a mail' : 'an '
        'attachment'} could not be opened ($why)');
    _set(m, file, {'state': 'failed', 'why': why});
  }

  /// The keys a mail of [gateway] may be sealed with: that gateway's, and the
  /// one of this person's domain. A mail kept before [XprsEmailBridge
  /// .gatewayFor] may name a station that only carried it.
  List<Uint8List> _keysOf(String gateway) {
    final b = XprsEmailBridge.instance;
    final d = _scalar();
    if (d == null) return const [];
    return [
      for (final key in <String>{?b.keyOf(gateway), ?b.gatewayKey})
        ?_ecdh(d, key)
    ];
  }

  static Uint8List? _ecdh(BigInt d, String keyHex) {
    try {
      return XprsCrypto.ecdhShared(d, Uint8List.fromList(HEX.decode(keyHex)));
    } catch (_) {
      return null;
    }
  }

  /// The sealed bytes of [ref], fetched if need be and copied out of the
  /// media store in pieces to a work file; its path, or null.
  Future<String?> _fetchToFile(
      MediaRef ref, String gateway, int? size, String kind,
      {required bool tapped}) async {
    final from = _from;
    if (from != null) return _forGuest(ref, gateway, kind, from);
    // Between the gateway and this person, and nowhere else: taken for a
    // public file, the archives of the gateway were asked first and the
    // gateway 45 seconds later (a photo in a mail, 2026-12-23).
    XprsFileAcl.instance.bind(ref.sha256Hex,
        scope: XprsFileScope.pair,
        members: [gateway, XprsSelf.instance.forPeer(gateway)]);
    final dir = await _dir('work');
    final path = '$dir/$kind-${ref.sha256.substring(0, 16)}';
    final ok = await fetchToFile(ref, path,
        from: gateway,
        size: size,
        max: kind == 'mail' ? maxMail : maxAttachment,
        userTapped: tapped);
    return ok ? path : null;
  }

  static int _guests = 0;

  /// The sealed bytes of [ref] for somebody logged in here: out of this
  /// station's own store when it is the gateway, else from their archives.
  Future<String?> _forGuest(
      MediaRef ref,
      String gateway,
      String kind,
      Future<bool> Function(
              String ref, Future<void> Function(Uint8List part, int offset) put,
              {required String from, required int max})
          from) async {
    final dir = await _dir('work');
    // Two people may open files at once, and one file of the two.
    final path = '$dir/$kind-${_guests++}-${ref.sha256.substring(0, 16)}';
    final max = kind == 'mail' ? maxMail : maxText + 1024;
    final media = MeshService.instance.media;
    final size = media?.sizeOf(ref.sha256);
    if (media != null && size != null) {
      return size <= max && await copyOut(media, ref.sha256, size, path) ? path : null;
    }
    // In order, and from the start again when another archive is asked.
    var f = fs.file(path).openWrite();
    var ok = false;
    try {
      ok = await from('${ref.sha256}.${ref.ext}', (part, offset) async {
        if (offset == 0) {
          await f.close();
          f = fs.file(path).openWrite();
        }
        f.add(part);
        await f.flush();
      }, from: gateway, max: max);
    } finally {
      await f.close();
    }
    if (!ok) await _delete(path);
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

/// On a worker: the sealed mail at [job.$1] (IV, then AES-256-CBC under one
/// of the shared keys) opened and read.
Future<Map<String, Object?>?> _openMail((String, List<Uint8List>) job) async {
  final (path, keys) = job;
  for (final shared in keys) {
    final out = BytesBuilder(copy: false);
    if (!await emailCbcOpen(fs.file(path).openRead(), shared, null, out.add)) {
      continue;
    }
    final m = emailRead(out.takeBytes());
    // A wrong key passes for a right one once in 256: a mail has a writer.
    if (m.from.isNotEmpty) return m.toJson();
  }
  return null;
}

/// On a worker: the attachment at [job.$1] as text, checked against its
/// content hash; null when it does not open or is no text.
Future<String?> _openText((String, List<Uint8List>, String) job) async {
  final (path, keys, shaHex) = job;
  for (final shared in keys) {
    final (key, iv) = emailAttachmentKey(shared, HEX.decode(shaHex));
    final out = BytesBuilder(copy: false);
    if (!await emailCbcOpen(fs.file(path).openRead(), key, iv, out.add)) continue;
    final b = out.takeBytes();
    if (emailHex(crypto.sha256.convert(b).bytes) != shaHex) continue;
    if (b.contains(0)) return null;
    try {
      return utf8.decode(b);
    } catch (_) {
      return null;
    }
  }
  return null;
}

/// On a worker: the attachment at [job.$1] opened to [job.$2], checked
/// against its content hash.
Future<bool> _openAttachment(
    (String, String, List<Uint8List>, String) job) async {
  final (path, out, keys, shaHex) = job;
  for (final shared in keys) {
    if (await _openWith(path, out, shared, shaHex)) return true;
  }
  return false;
}

Future<bool> _openWith(
    String path, String out, Uint8List shared, String shaHex) async {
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
