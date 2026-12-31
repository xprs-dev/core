/*
 * XprsEmailSender — a person writing to an e-mail address
 * (app/docs/plan-email.md "Send"; XPRS.md 3.2, 9.11.5).
 *
 * The incoming route reversed. The words a wapp hands `hal_xprs_post` for
 * an address become a mail (an EML), sealed to the gateway like every mail
 * the gateway seals for a person, its attachments cut out as sealed files
 * of their own. This device keeps those files: its X3 is an archive and
 * serves them by hash (archiver.md). What goes to the gateway is ONE signed
 * packet that says "a mail for this address, fetch it from me":
 *
 *   t:message f:<X1> d:<address> ts: zmid: relay:<gateway>
 *     file:<sealed eml> size: x:<sealed subject + attachment list> sig:
 *
 * The gateway fetches the mail and its attachments through the one file
 * door, opens them, puts the mail back together and sends it out
 * (email_listener_io.dart). The packet is held for the gateway like any
 * mail while it is out of reach (XprsMailbox), and kept here, across
 * restarts, until the gateway says the mail is out: its signed `s:ack`
 * naming the packet (XPRS.md 9.7). Until then it is handed to the gateway
 * again when the app starts, when an uplink comes up, and after growing
 * pauses ([againAfter], armed only while a mail waits): the first copy can
 * go out on a lane that ends short of the gateway, and nothing says so.
 * A gateway handed a copy that it then lost (restarting at that second,
 * seen 2026-12-22) is the case this is for: for a mail to an address the
 * gateway's copy is the only way out.
 *
 * Main isolate: reading the store and writing the files kept, in pieces.
 * Writing and sealing the mail: a worker, once per mail (xprs_email_out).
 */

import 'dart:async';
import 'dart:convert';

import 'package:reticulum/reticulum.dart';

import '../../../platform/core_host.dart';
import '../../../platform/fs.dart';
import '../../../platform/key_value_store.dart';
import '../../preferences_service.dart';
import '../../xprs/xprs_file_acl.dart';
import '../../xprs/xprs_id.dart';
import '../../xprs/xprs_mailbox.dart';
import '../../xprs/xprs_packet.dart';
import '../../../services/log_service.dart';
import '../../mesh/mesh_service.dart';
import '../../receive/core_state.dart';
import '../../web_chat_api.dart' show WebChatApi;
import '../../xprs/xprs_publisher.dart';
import '../../xprs/xprs_self.dart';
import '../../xprs/xprs_sig.dart' show xprsProfileScalar;
import '../xprs_account.dart';
import '../xprs_router.dart';
import 'xprs_email_bridge.dart';
import 'xprs_email_out.dart';
import 'xprs_email_reader.dart';

/// E-mail as the person's account on it: a letter goes to the gateway of their
/// address.
class _Letters extends XprsAccount {
  _Letters(this._out);
  final bool Function(String to, String text, String replyTo, String id) _out;

  @override
  String get network => 'email';

  @override
  bool get seals => true;

  @override
  bool send(XprsPacket p, String id, {required String text, String replyTo = ''}) =>
      p.type == 'message' && _out(p['d'] ?? '', text, replyTo, id);
}

class XprsEmailSender {
  XprsEmailSender._();
  static final XprsEmailSender instance = XprsEmailSender._();

  /// A mail with its attachments, at most (docs/plan-email.md 5).
  static const int maxMail = 10 * 1024 * 1024;

  /// Mails being written at once; more are refused, not queued.
  static const int maxBusy = 4;

  int _busy = 0;
  bool _started = false;

  /// Counters, for the log line.
  int sent = 0;
  int failed = 0;

  void start() {
    if (_started) return;
    _started = true;
    XprsRouter.instance.joinAccount(_Letters(_send));
    unawaited(_restart());
  }

  // ── mails the gateway has not confirmed ───────────────────────────────

  static const String _waitingKey = 'email.out.waiting';
  static const int waitingMax = 200;
  static const Duration waitingMaxAge = Duration(days: 3);

  /// Injected for tests; the core's otherwise.
  KeyValueStore? Function() kv = () => PreferencesService.instanceSync?.store;
  Future<bool> Function(String gateway, String wire) handAgain =
      XprsMailbox.instance.handAgain;
  bool Function(String gateway) reaches = XprsPublisher.instance.canHandTo;
  int Function() nowMs = () => DateTime.now().millisecondsSinceEpoch;

  /// The pauses before the unconfirmed mails are handed over again; the
  /// last one repeats while any waits. The gateway takes a mail once, so a
  /// copy too many costs one packet.
  List<Duration> againAfter = const [
    Duration(minutes: 1),
    Duration(minutes: 3),
    Duration(minutes: 10),
    Duration(minutes: 30),
    Duration(hours: 1),
  ];
  Timer? _againTimer;
  int _againStep = 0;

  void _armAgain({bool fresh = false}) {
    if (fresh) _againStep = 0;
    _againTimer?.cancel();
    final step =
        _againStep < againAfter.length ? _againStep : againAfter.length - 1;
    _againTimer = Timer(againAfter[step], () {
      _againTimer = null;
      _againStep++;
      unawaited(resend());
    });
  }

  List<Map<String, Object?>> _readWaiting() => _read(_waitingKey);

  List<Map<String, Object?>> _read(String key) {
    final raw = kv()?.getString(key);
    if (raw == null || raw.isEmpty) return [];
    try {
      return [
        for (final e in jsonDecode(raw) as List)
          if (e is Map) e.cast<String, Object?>()
      ];
    } catch (_) {
      return [];
    }
  }

  Future<void> _writeWaiting(List<Map<String, Object?>> w) =>
      _write(_waitingKey, w);

  Future<void> _write(String key, List<Map<String, Object?>> w) async {
    final store = kv();
    if (store == null) return;
    if (w.isEmpty) {
      await store.remove(key);
    } else {
      await store.setString(key, jsonEncode(w));
    }
  }

  /// [wire] (a notice to [gateway]) kept until the gateway confirms it.
  /// [as] is the identifier the writer knows the mail by.
  /// [by]: whose it is, when not the person's of this device.
  Future<void> keepWaiting(String wire, String gateway,
      {String as = '', String by = ''}) async {
    final p = XprsPacket.parse(wire);
    if (p == null) return;
    XprsFileAcl.instance.bindFromMessage(p);
    final w = _readWaiting()
      ..add({
        'id': xprsIdentifier(p),
        'as': as,
        if (by.isNotEmpty) 'by': by,
        'gw': gateway.trim().toUpperCase(),
        'wire': wire,
        'ms': nowMs(),
      });
    while (w.length > waitingMax) {
      final e = w.removeAt(0);
      _unsent('${e['as']}', 'too many messages were waiting', by: '${e['by'] ?? ''}');
    }
    await _writeWaiting(w);
    _armAgain(fresh: true);
    // Written and handed over: the writer is told it waits for the server.
    _tell(by);
  }

  /// A verified receipt [state] for [id] from [by]: the mail is out when it
  /// is the gateway it was handed to that says so. Anybody can sign a
  /// receipt naming six characters they overheard; only this one counts.
  void confirm(String id, String by) {
    final w = _readWaiting();
    final from = by.trim().toUpperCase();
    final n = w.length;
    final out = <(String, String)>[];
    w.removeWhere((e) {
      final hit = e['id'] == id && e['gw'] == from;
      if (hit && '${e['as'] ?? ''}'.isNotEmpty) {
        out.add(('${e['as']}', '${e['by'] ?? ''}'));
      }
      return hit;
    });
    if (w.length == n) return;
    unawaited(_writeWaiting(w));
    // The writer is told: kept until the mail client takes it ([standing]).
    if (out.isNotEmpty) {
      final done = _read(_sentKey)
        ..addAll([
          for (final (id, by) in out)
            {'id': id, 'ms': nowMs(), if (by.isNotEmpty) 'by': by}
        ]);
      while (done.length > waitingMax) {
        done.removeAt(0);
      }
      unawaited(_write(_sentKey, done));
      for (final by in {for (final (_, by) in out) by}) {
        _tell(by);
      }
    }
    if (w.isEmpty) {
      _againTimer?.cancel();
      _againTimer = null;
    }
  }

  // ── mails being written, and mails that did not go ────────────────────

  static const String _jobsKey = 'email.out.jobs';
  static const String _unsentKey = 'email.out.unsent';

  /// Mails cut off while they were being written (the app was stopped) are
  /// written again, then the unconfirmed ones handed over again.
  Future<void> _restart() async {
    final jobs = _read(_jobsKey);
    for (final j in jobs) {
      final to = '${j['to']}', id = '${j['id']}';
      if (!_send(to, '${j['text']}', '${j['re'] ?? ''}', id, kept: true)) {
        await _drop(id);
        _unsent(id, 'sending is off or the server is not known');
      }
    }
    await resend();
  }

  Future<void> _drop(String id) =>
      _write(_jobsKey, _read(_jobsKey)..removeWhere((j) => j['id'] == id));

  /// The mail [id] will not go, because [why]: kept until the mail client
  /// takes it ([unsent]), and it is told there is one.
  void _unsent(String id, String why, {String by = ''}) {
    if (id.isEmpty) return;
    final u = _read(_unsentKey)
      ..add({'id': id, 'why': why, if (by.isNotEmpty) 'by': by});
    while (u.length > waitingMax) {
      u.removeAt(0);
    }
    unawaited(_write(_unsentKey, u));
    _tell(by);
  }

  /// What moved belongs to the person of this device ('' ) or to somebody
  /// logged in on it, who hears it while they are there.
  void _tell(String by) {
    if (by.isEmpty) return CoreState.instance.changed(CoreState.email);
    for (final f in List.of(_guests[by] ?? const <void Function()>[])) {
      f();
    }
  }

  final Map<String, List<void Function()>> _guests = {};

  /// [fn] is called when a mail of [by], logged in here, moved.
  void listen(String by, void Function() fn) => (_guests[by] ??= []).add(fn);
  void unlisten(String by, void Function() fn) {
    final l = _guests[by]?..remove(fn);
    if (l != null && l.isEmpty) _guests.remove(by);
  }

  /// Mails of people logged in here that are being written: in memory only,
  /// because until it is sealed a mail is clear text, and this disk is not
  /// theirs. Cut off by a stop, it was never said to be sent.
  final Map<String, Set<String>> _guestJobs = {};

  static const String _sentKey = 'email.out.sent';

  /// Where the mails handed over stand, each named as its writer knows it:
  /// `writing` (being written and sealed), `waiting` (handed over, the
  /// server has not said it is out), `near` (the server is in reach now),
  /// and `sent` as `{id, ms}`, the ones the server said are out, until
  /// [clearSent]. A mail that will not go is in [unsent].
  ///
  /// [by]: of somebody logged in on this station.
  Map<String, Object?> standing({String by = '', String? gateway}) => {
        'writing': by.isEmpty
            ? [for (final j in _read(_jobsKey)) '${j['id']}']
            : [...?_guestJobs[by]],
        'waiting': [
          for (final e in _readWaiting())
            if ('${e['as'] ?? ''}'.isNotEmpty && _of(e, by)) '${e['as']}'
        ],
        'near': reaches(gateway ?? XprsEmailBridge.instance.gateway),
        'sent': [for (final e in _read(_sentKey)) if (_of(e, by)) e],
      };

  static bool _of(Map<String, Object?> e, String by) => '${e['by'] ?? ''}' == by;

  void clearSent({String by = ''}) => _clear(_sentKey, by);

  /// The mails that did not go, as `{id, why}`, until [clearUnsent].
  List<Map<String, Object?>> get unsent => unsentOf('');
  List<Map<String, Object?>> unsentOf(String by) =>
      [for (final e in _read(_unsentKey)) if (_of(e, by)) e];
  void clearUnsent({String by = ''}) => _clear(_unsentKey, by);

  void _clear(String key, String by) {
    final all = _read(key), rest = [for (final e in all) if (!_of(e, by)) e];
    if (rest.length != all.length) unawaited(_write(key, rest));
  }

  /// The mails not confirmed yet, handed to their gateway again; the
  /// confirmed ones and those past [waitingMaxAge] dropped. How many wait.
  Future<int> resend() async {
    final w = _readWaiting();
    if (w.isEmpty) return 0;
    final now = nowMs();
    final keep = <Map<String, Object?>>[];
    for (final e in w) {
      final id = '${e['id'] ?? ''}';
      if (id.isEmpty) continue;
      if (now - ((e['ms'] as num?)?.toInt() ?? 0) >
          waitingMaxAge.inMilliseconds) {
        LogService.instance
            .add('email: a mail was never confirmed by its gateway');
        failed++;
        _unsent('${e['as'] ?? ''}', 'the e-mail server did not collect it',
            by: '${e['by'] ?? ''}');
        continue;
      }
      keep.add(e);
    }
    await _writeWaiting(keep);
    if (keep.isNotEmpty) _armAgain();
    for (final e in keep) {
      final p = XprsPacket.parse('${e['wire']}');
      if (p != null) XprsFileAcl.instance.bindFromMessage(p);
      await handAgain('${e['gw']}', '${e['wire']}');
    }
    return keep.length;
  }

  /// [replyTo] is the `Message-ID` of the mail this one answers, or ''.
  bool _send(String to, String text, String replyTo, String id,
      {bool kept = false}) {
    final b = XprsEmailBridge.instance;
    final d = xprsProfileScalar();
    final self = XprsSelf.instance.forPeer(to);
    if (!b.maySendTo(to) || d == null || b.address.isEmpty || self.isEmpty) {
      return false;
    }
    final a = XprsEmailAccount(
        self: self,
        scalar: d,
        address: b.address,
        domain: b.domain,
        gateway: b.gateway,
        gatewayKey: b.gatewayKey,
        sendsOut: b.status.sendsAtAll);
    if (!_may(a)) return false;
    // On disk before the writer is told it is on its way.
    if (!kept) {
      unawaited(_write(
          _jobsKey,
          _read(_jobsKey)
            ..add({
              'id': id,
              'to': to,
              'text': text,
              if (replyTo.isNotEmpty) 're': replyTo,
            })));
    }
    _busy++;
    unawaited(_out(a, to, text, replyTo, id, '', (w) {
      unawaited(XprsPublisher.instance.publishWire(w));
    }).whenComplete(() async {
      _busy--;
      await _drop(id);
    }));
    return true;
  }

  bool _may(XprsEmailAccount a) =>
      a.gatewayKey != null && MeshService.instance.media != null && _busy < maxBusy;

  /// A mail of somebody logged in on this station ([a]): written, sealed and
  /// kept as one of the person's of this device is, and what names it leaves
  /// through [air], as everything they say does. Once it is sealed it goes
  /// whether or not they stay.
  bool sendAs(XprsEmailAccount a, String to, String text, String replyTo,
      String id, {required void Function(String wire) air}) {
    if (!a.maySendTo(to) || !_may(a)) return false;
    final jobs = _guestJobs[a.self] ??= {};
    jobs.add(id);
    _busy++;
    unawaited(_out(a, to, text, replyTo, id, a.self, air).whenComplete(() {
      _busy--;
      jobs.remove(id);
      if (jobs.isEmpty) _guestJobs.remove(a.self);
    }));
    return true;
  }

  Future<void> _out(XprsEmailAccount b, String to, String text, String replyTo,
      String id, String by, void Function(String wire) air) async {
    final media = MeshService.instance.media!;
    final base = (by.isEmpty ? null : await emailMemoryDir()) ??
        await CoreHost.appSupportDir() ??
        '.';
    // Two people may write at the same second.
    final work = '$base/email/out/$by${id.length > 16 ? id.substring(0, 16) : id}';
    await fs.directory(work).create(recursive: true);
    try {
      final (subject, words) = _subjectOf(text);
      // Files the writer put in the text (the editor's picture button) go
      // as attachments; the text names each one.
      final atts = <(String, String, String)>[];
      var body = words;
      var total = 0;
      final names = <String, String>{};
      for (final ref in emailFilesIn(words)) {
        final size = media.sizeOf(ref.sha256);
        if (size == null) {
          _fail(id, by, 'an attachment is no longer on this device');
          return;
        }
        total += size;
        if (total > maxMail) {
          _fail(id, by, 'the attachments are larger than 10 MB together');
          return;
        }
        final name = 'attachment${atts.length + 1}.${ref.ext}';
        final path = '$work/a${atts.length}';
        if (!await XprsEmailReader.copyOut(media, ref.sha256, size, path)) {
          _fail(id, by, 'an attachment could not be read');
          return;
        }
        atts.add((
          name,
          WebChatApi.fileTypes[ref.ext] ?? 'application/octet-stream',
          path
        ));
        names[ref.sha256] = name;
      }
      body = emailNameFiles(body, names);
      final made = await emailPrepareOut((
        workDir: work,
        self: b.self,
        writer: b.scalar,
        from: b.address,
        to: to,
        subject: subject,
        text: body,
        attachments: atts,
        domain: b.domain,
        gateway: b.gateway,
        gatewayPubHex: b.gatewayKey!,
        inReplyTo: replyTo,
        nowMs: DateTime.now().millisecondsSinceEpoch,
      ));
      if (made == null) {
        _fail(id, by, 'the message could not be written');
        return;
      }
      // Kept before the packet naming them leaves: no packet names bytes
      // nobody holds (docs/plan-email.md 3).
      for (final (path, ext, token) in made.files) {
        if (await _keep(media, path, ext) != token) {
          _fail(id, by, 'there is no room to keep the message');
          return;
        }
      }
      // The gateway fetches the files from the writer, and the address of
      // somebody logged in here is their phone: so they are taken there first.
      if (by.isNotEmpty && XprsEmailBridge.here?.call()?.gateway != b.gateway) {
        final place = XprsPublisher.instance.depositFileTo;
        for (final (_, _, token) in made.files) {
          await place?.call(b.gateway, token.replaceFirst('file:', ''));
        }
      }
      await keepWaiting(made.wire, b.gateway, as: id, by: by);
      // Asked first: airing it may itself bring a route up.
      final near = reaches(b.gateway);
      air(made.wire);
      // No route to the gateway yet (the app has just started): the copy
      // that waits for one goes the moment its line or an uplink is up.
      if (!near) unawaited(handAgain(b.gateway, made.wire));
      sent++;
      LogService.instance.add('perf: email out ${made.files.length} file(s) '
          '${atts.length} attachment(s)');
    } catch (e) {
      LogService.instance.add('email: writing failed: ${e.runtimeType}');
      _fail(id, by, 'the message could not be written');
    } finally {
      try {
        await fs.directory(work).delete(recursive: true);
      } catch (_) {}
    }
  }

  void _fail(String id, String by, String why) {
    failed++;
    LogService.instance.add('email: a mail was not sent ($why)');
    _unsent(id, why, by: by);
  }

  /// The first line is the subject when a blank line follows it, as the
  /// Emails wapp writes a mail.
  static (String, String) _subjectOf(String text) {
    final t = text.replaceAll('\r\n', '\n');
    final cut = t.indexOf('\n\n');
    if (cut > 0 && !t.substring(0, cut).contains('\n') && cut <= 400) {
      return (t.substring(0, cut).trim(), t.substring(cut + 2));
    }
    return ('', t);
  }

  /// [path] kept in the store as our own file, in pieces; its token.
  static Future<String?> _keep(MediaArchive media, String path, String ext) async {
    // On the store's worker: hashing and writing the pieces here held the
    // isolate that draws (performance.md 8.49).
    final w = await media.beginHostedAsync(ext, originPubHex: '', tier: 0);
    if (w == null) return null;
    try {
      await for (final chunk in fs.file(path).openRead()) {
        await w.add(chunk);
      }
      final key = await w.finish();
      return key == null ? null : 'file:$key.$ext';
    } catch (e) {
      await w.abort();
      return null;
    }
  }
}

/// A file in written text: a markdown picture or link to a reference
/// (`![alt](<sha>.<ext>)`, what the editor writes, XPRS.md 7.7), the
/// reference may carry the `file:` prefix.
final RegExp _mdFile = RegExp(
    r'!?\[[^\]]*\]\((?:file:)?([A-Za-z0-9_-]{43})\.([a-z0-9]{1,18})\)');
final RegExp _token = RegExp(r'file:([A-Za-z0-9_-]{43})\.[a-z0-9]{1,18}');

/// The files a person put in [text], each once, in the order written:
/// markdown pictures and links to references, and bare `file:` tokens.
List<MediaRef> emailFilesIn(String text) {
  final seen = <String>{};
  final out = <MediaRef>[];
  void add(String sha, String ext) {
    if (seen.add(sha)) {
      out.add(MediaRef(sha256: sha, ext: ext, kind: MediaRef.classify(ext)));
    }
  }

  for (final m in _mdFile.allMatches(text)) {
    add(m.group(1)!, m.group(2)!);
  }
  for (final r in MediaRef.findAll(text.replaceAll(_mdFile, ' '))) {
    add(r.sha256, r.ext);
  }
  return out;
}

/// [text] with each file in [names] (by hash) written as its attachment
/// name, `[attachment1.jpg]`; any other file stays as written.
String emailNameFiles(String text, Map<String, String> names) {
  String swap(Match m) {
    final n = names[m.group(1)!];
    return n == null ? m.group(0)! : '[$n]';
  }

  return text.replaceAllMapped(_mdFile, swap).replaceAllMapped(_token, swap);
}
