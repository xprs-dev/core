/// The e-mail gateway on the network: an SMTP listener that takes mail for
/// `<callsign>@<domain>` and hands it to XPRS (docs/plan-email.md).
///
/// A station feature, so it lives here and any host may run it; the server
/// passes its port, domains and folders (`email:` in its config).
///
/// Cost, because a server may have little memory: a mail is written to a
/// spool file as it arrives and never held whole on this isolate; reading,
/// cutting and sealing it run once per mail on a worker (performance.md
/// 8.1, a one-shot offload, mail being minutes apart); a connection holds
/// at most one line on the heap. Nothing ticks: sockets say when bytes
/// come, and each connection has one idle deadline (RFC 5321 4.5.3.2).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart' show MediaRef;

import '../../../platform/off_thread.dart';
import '../../../profile/device_identity.dart';
import '../../../util/digest_sink.dart';
import '../../bridges/email/xprs_email_reader.dart';
import '../../log_service.dart';
import '../../mesh/mesh_service.dart';
import '../../receive/packet_gateway.dart';
import '../../reticulum/rns_service.dart';
import '../../xprs/xprs_archive.dart';
import '../../xprs/xprs_sig.dart' show xprsProfileScalar;
import '../../xprs/xprs_ingest.dart';
import '../../xprs/xprs_packet.dart';
import 'email_address.dart';
import 'email_read.dart';
import 'email_gateway.dart';
import 'email_writer.dart';
import 'email_split_io.dart';
import 'smtp_session.dart';

class XprsEmailGateway {
  XprsEmailGateway({
    required this.domains,
    required this.spoolDir,
    this.tlsDir,
    this.port = 25,
    this.address = '::',
    this.maxBytes = 10 * 1024 * 1024,
    this.hostname,
    this.send = 'off',
  });

  /// The domains mail is taken for, lower case.
  final Set<String> domains;

  /// Where mail is written while it arrives (removed once handed on).
  final String spoolDir;

  /// The folder with `cert.pem` and `key.pem` (the station certificate);
  /// STARTTLS is offered while they are there.
  final String? tlsDir;
  final int port;
  final String address;
  final int maxBytes;

  /// The name in the greeting; the first domain by default.
  final String? hostname;

  /// Writing out to other domains: `off`, or `mock` (recorded, never
  /// delivered: for tests). Mail between people of these domains stays
  /// inside XPRS whatever this says.
  final String send;

  /// What [send] `mock` recorded, newest last; read by the test API.
  final List<EmailOut> sent = [];
  static const int _maxSent = 100;

  late final EmailWriter _writer = EmailWriter(
    domains: domains,
    gatewayName: () => gatewayName(),
    gatewayScalar: () => gatewayScalar(),
    keyFor: (c) => keyFor(c),
  );

  /// At most this many connections at once, and this many from one address.
  static const int maxConnections = 8;
  static const int maxPerAddress = 3;
  static const Duration idle = Duration(minutes: 5);

  // Injected for tests; the core singletons otherwise.
  String? Function(String callsign) keyFor =
      (c) => RnsService.instance.pubkeyForCallsign(c);
  String Function() gatewayName = () => XprsArchive.instance.archiverName;
  BigInt? Function() gatewayScalar = _scalar;
  /// Keep [f] (read from disk in pieces) for [forPubHex]; its token, or
  /// null when it could not be kept.
  Future<String?> Function(EmailFile f, String forPubHex) store = _storeFile;
  void Function(String from, String wire) hand = (from, wire) =>
      PacketGateway.instance.receiveInternet(
          from, Uint8List.fromList(utf8.encode(wire)),
          bearer: 'email');

  RawServerSocket? _server;
  final Set<_Conn> _conns = {};
  SecurityContext? _tls;
  DateTime? _tlsStamp;
  int _spoolSeq = 0;

  /// Counters, for the log line and the station API.
  int received = 0;
  int refused = 0;
  int bytesIn = 0;

  static Future<String?> _storeFile(EmailFile f, String forPubHex) async {
    // Held on behalf of the recipient, as followed: evicted after
    // strangers, never pinned for ever.
    final w = MeshService.instance.media
        ?.beginHosted(f.ext, originPubHex: forPubHex, tier: 1);
    if (w == null) return null;
    try {
      await for (final chunk in File(f.path).openRead()) {
        w.add(chunk);
      }
      final key = w.finish();
      return key == null ? null : 'file:$key.${f.ext}';
    } catch (e) {
      w.abort();
      LogService.instance.add('email: could not keep a file: $e');
      return null;
    }
  }

  static BigInt? _scalar() {
    final name = XprsArchive.instance.archiverName;
    final dev = DeviceIdentity.instance;
    if (dev.ready && dev.isDevice(name)) return dev.scalar;
    return xprsProfileScalar();
  }

  Future<void> start() async {
    await Directory(spoolDir).create(recursive: true);
    // A spool left by a stop in the middle of a mail is not a mail.
    await for (final f in Directory(spoolDir).list()) {
      if (f is File) await f.delete().catchError((_) => f);
    }
    await _refreshTls();
    XprsIngest.onGatewayOut = takeOut;
    _server = await RawServerSocket.bind(address, port, v6Only: false);
    _server!.listen(_accept, onError: (Object e) {
      LogService.instance.add('email: listener error: $e');
    });
    LogService.instance.add(
        'email: taking mail for ${domains.join(', ')} on $address:$port'
        '${_tls != null ? ' (STARTTLS)' : ''}');
  }

  /// The port bound (useful with port 0).
  int? get boundPort => _server?.port;

  Future<void> stop() async {
    if (XprsIngest.onGatewayOut == takeOut) XprsIngest.onGatewayOut = null;
    await outDone();
    await _server?.close();
    _server = null;
    for (final c in _conns.toList()) {
      c.close();
    }
  }

  /// The certificate, read again only when its file changed (renewals).
  Future<void> _refreshTls() async {
    final dir = tlsDir;
    if (dir == null) return;
    try {
      final cert = File('$dir/cert.pem');
      final key = File('$dir/key.pem');
      if (!await cert.exists() || !await key.exists()) {
        _tls = null;
        return;
      }
      final stamp = (await cert.stat()).modified;
      if (_tls != null && stamp == _tlsStamp) return;
      _tls = SecurityContext()
        ..useCertificateChain(cert.path)
        ..usePrivateKey(key.path);
      _tlsStamp = stamp;
    } catch (e) {
      LogService.instance.add('email: certificate not usable: $e');
      _tls = null;
    }
  }

  void _accept(RawSocket s) {
    final peer = s.remoteAddress.address;
    final fromPeer = _conns.where((c) => c.peer == peer).length;
    if (_conns.length >= maxConnections || fromPeer >= maxPerAddress) {
      s.write(utf8.encode('421 4.7.0 busy, try again later\r\n'));
      s.close();
      refused++;
      return;
    }
    final c = _Conn(this, s, peer);
    _conns.add(c);
    unawaited(_refreshTls().whenComplete(c.start));
  }

  /// Mails being fetched and written out at once; a notice past this is
  /// left to come again.
  static const int maxOutBusy = 4;
  int _outBusy = 0;

  /// A person telling this gateway that a mail waits on their device
  /// (xprs_email_sender.dart): taken (true), fetched, put back together and
  /// written out. The receive-door hook; the work starts on the packet,
  /// never on a clock.
  bool takeOut(XprsPacket p) {
    if (!_writer.isOurs(p)) return false;
    final n = _writer.notice(p);
    if (n == null) return true; // a repeat, or not the writer's
    if (_outBusy >= maxOutBusy) {
      _writer.forget(n.id);
      LogService.instance.add('email: busy, a mail from ${n.writer} waits');
      return true;
    }
    _outBusy++;
    late final Future<void> f;
    f = _writeOut(n).whenComplete(() {
      _outBusy--;
      _outs.remove(f);
    });
    _outs.add(f);
    return true;
  }

  final Set<Future<void>> _outs = {};

  /// Done when every mail being written out is (stop, and the tests).
  Future<void> outDone() => Future.wait(_outs.toList());

  /// How a file a mail names is fetched to a path: the one file door,
  /// asking the writer first. Injectable for tests.
  Future<bool> Function(MediaRef ref, String path,
      {required String from, int? size, int? max}) fetchFile = _fetchFile;

  static Future<bool> _fetchFile(MediaRef ref, String path,
          {required String from, int? size, int? max}) =>
      XprsEmailReader.fetchToFile(ref, path, from: from, size: size, max: max);

  Future<void> _writeOut(EmailNotice n) async {
    final work = '$spoolDir/out-${n.id.length > 16 ? n.id.substring(0, 16) : n.id}';
    await Directory(work).create(recursive: true);
    try {
      final got = await _fetchOut(n, work, maxBytes);
      if (got == null) {
        _writer.forget(n.id);
        LogService.instance.add('email: the mail ${n.writer} left was not fetched');
        return;
      }
      final out = _writer.out(n, got.read, got.size, got.mime);
      if (out == null) {
        LogService.instance
            .add('email: a mail from ${n.writer} refused: From is not theirs');
        return;
      }
      final domain = out.to.substring(out.to.indexOf('@') + 1);
      if (domains.contains(domain)) {
        await _inside(out, got.path);
      } else if (send == 'mock') {
        _record(out, 'mock');
      } else {
        LogService.instance.add('email: not sending to $domain (sending is $send)');
      }
    } catch (e) {
      LogService.instance.add('email: writing out failed: $e');
    } finally {
      await Directory(work).delete(recursive: true).catchError((_) => Directory(work));
    }
  }

  Future<EmailFetched?> _fetchOut(
      EmailNotice n, String work, int maxBytes) async {
    final ref = MediaRef.parse(n.file);
    if (ref == null || (n.size ?? 0) > maxBytes) return null;
    final enc = '$work/mail.enc';
    if (!await fetchFile(ref, enc,
        from: n.writer, size: n.size, max: maxBytes)) {
      return null;
    }
    final opened = await offThread(_openOutMail, (enc, n.shared),
        debugLabel: 'email-out-open');
    if (opened == null) return null;
    final (template, atts) = opened;
    var total = 0;
    final files = <String, (String, String)>{};
    for (final (file, sha, size) in atts) {
      total += size;
      final r = MediaRef.parse(file);
      if (r == null || total > maxBytes) return null;
      final path = '$work/a${files.length}';
      if (!await fetchFile(r, path, from: n.writer, max: maxBytes)) {
        return null;
      }
      files[file] = (path, sha);
    }
    final whole = '$work/whole.eml';
    final j = await offThread(_joinOutMail, (template, files, n.shared, whole),
        debugLabel: 'email-out-join');
    if (j == null) return null;
    final (from, subject, text, size, mime) = j;
    return EmailFetched(
      path: whole,
      read: EmailRead(from: from, subject: subject, text: text),
      size: size,
      mime: mime,
    );
  }

  void _record(EmailOut out, String how) {
    sent.add(EmailOut(
        id: out.id, from: out.from, to: out.to, subject: out.subject,
        text: out.text, mime: out.mime, size: out.size, atMs: out.atMs,
        how: how));
    if (sent.length > _maxSent) sent.removeAt(0);
    LogService.instance.add('perf: email out ${out.size}B $how');
  }

  /// To a person of one of these domains: the same path a mail from outside
  /// takes, so they read it as mail from [EmailOut.from].
  Future<void> _inside(EmailOut out, String path) async {
    final local = out.to.substring(0, out.to.indexOf('@')).toUpperCase();
    if (keyFor(local) == null) {
      LogService.instance.add('email: no callsign ${out.to} here, not delivered');
      return;
    }
    final reply = await _deliver(path, out.from, {out.to: local});
    _record(out, 'inside');
    if (!reply.startsWith('250')) {
      LogService.instance.add('email: inside delivery refused: $reply');
    }
  }

  /// A whole mail, as if it had come over SMTP from outside (the test API,
  /// and mail between people of these domains). Returns the SMTP reply.
  Future<String> inject(
      List<int> mail, String envelopeFrom, Map<String, String> rcpts) async {
    await Directory(spoolDir).create(recursive: true);
    final path = _spoolPath();
    final f = File(path).openWrite();
    f.add(mail);
    await f.close();
    try {
      return await _deliver(path, envelopeFrom, rcpts);
    } finally {
      await File(path).delete().catchError((_) => File(path));
    }
  }

  /// `/api/email`: what this gateway does, for anybody (the e-mail bridge
  /// of a person asks it). `/api/email/inject` and `/api/email/sent`: the
  /// test API, for this machine only ([loopback]). True when answered.
  Future<bool> serveHttp(HttpRequest req, {required bool loopback}) async {
    final path = req.uri.path;
    final res = req.response;
    Future<bool> json(Object o, {int status = 200}) async {
      res.statusCode = status;
      res.headers.contentType = ContentType.json;
      res.headers.set('access-control-allow-origin', '*');
      res.write(jsonEncode(o));
      await res.close();
      return true;
    }

    if (path == '/api/email' && req.method == 'GET') {
      final name = gatewayName();
      return json({
        'domains': domains.toList(),
        'gateway': name,
        'gateway_key': keyFor(name) ?? '',
        'receive': true,
        'send': send,
      });
    }
    if (!path.startsWith('/api/email/')) return false;
    if (!loopback) return json({'error': 'this machine only'}, status: 403);
    if (path == '/api/email/sent' && req.method == 'GET') {
      return json({'sent': [for (final o in sent) o.toJson()]});
    }
    if (path == '/api/email/inject' && req.method == 'POST') {
      final body = await utf8.decoder.bind(req).join();
      Map m;
      try {
        m = jsonDecode(body) as Map;
      } catch (_) {
        return json({'error': 'JSON please'}, status: 400);
      }
      // Either a bare address or a header form (`Carol <carol@x.org>`),
      // which is then written as the From: header as it was given.
      final fromHeader = '${m['from'] ?? ''}'.replaceAll(RegExp(r'[\r\n]'), ' ');
      final to = xprsEmailFromHeader('${m['to'] ?? ''}');
      final from = xprsEmailFromHeader(fromHeader);
      if (to == null || from == null) {
        return json({'error': 'from and to are addresses'}, status: 400);
      }
      final local = to.substring(0, to.indexOf('@')).toUpperCase();
      if (!domains.contains(to.substring(to.indexOf('@') + 1)) ||
          keyFor(local) == null) {
        return json({'error': 'no such callsign here'}, status: 404);
      }
      final raw = m['raw'] is String
          ? utf8.encode(m['raw'] as String)
          : utf8.encode(emailCompose(
              from: fromHeader.contains('<') ? fromHeader.trim() : from,
              to: to,
              subject: '${m['subject'] ?? ''}',
              text: '${m['text'] ?? ''}',
              html: m['html'] as String?,
              attachments: [
                for (final a in (m['attachments'] as List? ?? const []))
                  if (a is Map)
                    (
                      '${a['name'] ?? 'file.bin'}',
                      '${a['type'] ?? 'application/octet-stream'}',
                      '${a['base64'] ?? ''}'
                    )
              ],
              domain: domains.first,
            ));
      final reply = await inject(raw, from, {to: local});
      return json({'reply': reply}, status: reply.startsWith('250') ? 200 : 502);
    }
    return json({'error': 'not found'}, status: 404);
  }

  String _spoolPath() =>
      '$spoolDir/${DateTime.now().millisecondsSinceEpoch}-${_spoolSeq++}.eml';

  /// The mail at [path] is complete: cut, seal, keep the files, hand the
  /// packets to the receive door. Returns the SMTP reply.
  Future<String> _deliver(
      String path, String envelopeFrom, Map<String, String> rcpts) async {
    final sw = Stopwatch()..start();
    final size = await File(path).length();
    final to = <EmailRecipient>[];
    for (final call in rcpts.values.toSet()) {
      final key = keyFor(call);
      if (key != null) to.add(EmailRecipient(call, key));
    }
    final d = gatewayScalar();
    final name = gatewayName();
    if (to.isEmpty || d == null || name.isEmpty) {
      return '451 4.3.0 not ready to take mail';
    }
    final work = '$path.d';
    try {
      EmailPrepared r;
      try {
        r = await offThread(_prepareInWorker,
            _Job(path, work, envelopeFrom, to, d, name,
                DateTime.now().millisecondsSinceEpoch),
            debugLabel: 'email');
      } catch (e) {
        LogService.instance.add('email: could not read a mail: $e');
        return '451 4.3.0 could not read the mail';
      }
      if (r.refusal != null) {
        refused++;
        return r.refusal!;
      }
      // The files first, so a packet never names bytes nobody holds.
      final keyOf = {for (final t in to) t.callsign: t.pubHex};
      for (final out in r.out) {
        for (final f in out.files) {
          final token = await store(f, keyOf[out.callsign] ?? '');
          if (token == null) return '451 4.3.0 could not keep the mail';
          if (token != f.token) {
            LogService.instance.add('email: a file was kept under another name');
            return '451 4.3.0 could not keep the mail';
          }
        }
      }
      return _handOn(r, name, size, sw);
    } finally {
      await Directory(work)
          .delete(recursive: true)
          .catchError((_) => Directory(work));
    }
  }

  String _handOn(EmailPrepared r, String name, int size, Stopwatch sw) {
    for (final out in r.out) {
      for (final w in out.wires) {
        hand(name, w);
      }
    }
    received++;
    bytesIn += size;
    final files = r.out.fold<int>(0, (n, o) => n + o.files.length);
    LogService.instance.add('perf: email ${size}B ${sw.elapsedMilliseconds}ms '
        'to=${r.out.length} ${r.asWords ? 'words' : 'files=$files'} '
        'attachments=${r.attachments}');
    return '250 2.0.0 OK';
  }
}

class _Job {
  _Job(this.path, this.work, this.envelopeFrom, this.to, this.scalar,
      this.name, this.nowMs);
  final String path;
  final String work;
  final String envelopeFrom;
  final List<EmailRecipient> to;
  final BigInt scalar;
  final String name;
  final int nowMs;
}

Future<EmailPrepared> _prepareInWorker(_Job j) => emailPrepareFile(
    path: j.path,
    workDir: j.work,
    envelopeFrom: j.envelopeFrom,
    to: j.to,
    gatewayScalar: j.scalar,
    gatewayName: j.name,
    nowMs: j.nowMs,
  );

/// One client connection.
class _Conn implements SmtpHost {
  _Conn(this.gw, this._sock, this.peer);

  final XprsEmailGateway gw;
  RawSocket _sock;
  final String peer;
  StreamSubscription<RawSocketEvent>? _sub;
  late final SmtpSession _session =
      SmtpSession(this, _say, maxBytes: gw.maxBytes);

  final BytesBuilder _in = BytesBuilder(copy: false);
  final List<Uint8List> _out = [];
  int _outAt = 0;
  bool _secure = false;
  bool _closed = false;
  Future<void> _chain = Future<void>.value();
  Timer? _idle;
  DateTime _last = DateTime.now();

  String? _spool;
  IOSink? _sink;

  /// Lines longer than this are not SMTP (RFC 5321 says 1000 bytes); the
  /// connection is dropped rather than buffered without end.
  static const int _maxLine = 64 * 1024;

  void start() {
    if (_closed) return;
    _listen();
    _session.greet();
    _armIdle();
  }

  void _listen() {
    _sub = _sock.listen(_onEvent, onError: (_) => close(), onDone: close);
  }

  void _armIdle() {
    _idle?.cancel();
    final left = XprsEmailGateway.idle - DateTime.now().difference(_last);
    _idle = Timer(left.isNegative ? Duration.zero : left, () {
      if (_closed) return;
      if (DateTime.now().difference(_last) >= XprsEmailGateway.idle) {
        _say('421 4.4.2 idle too long');
        close();
      } else {
        _armIdle();
      }
    });
  }

  void _onEvent(RawSocketEvent e) {
    switch (e) {
      case RawSocketEvent.read:
        final data = _sock.read();
        if (data == null || data.isEmpty) return;
        _last = DateTime.now();
        _take(data);
      case RawSocketEvent.write:
        _flush();
      case RawSocketEvent.readClosed:
      case RawSocketEvent.closed:
        close();
    }
  }

  void _take(Uint8List data) {
    _in.add(data);
    final all = _in.takeBytes();
    var start = 0;
    for (var i = 0; i < all.length; i++) {
      if (all[i] != 10) continue;
      var end = i;
      if (end > start && all[end - 1] == 13) end--;
      final line = Uint8List.sublistView(all, start, end);
      start = i + 1;
      final copy = Uint8List.fromList(line);
      _chain = _chain.then((_) => _feed(copy));
    }
    if (start < all.length) {
      if (all.length - start > _maxLine) {
        _say('500 5.5.6 line too long');
        close();
        return;
      }
      _in.add(Uint8List.sublistView(all, start));
    }
  }

  Future<void> _feed(Uint8List line) async {
    if (_closed) return;
    await _session.feed(line);
    if (_session.wantsClose) {
      close();
    } else if (_session.wantsTls) {
      await _startTls();
    }
  }

  Future<void> _startTls() async {
    final ctx = gw._tls;
    if (ctx == null) return close();
    final sub = _sub;
    // Bytes the client already sent after STARTTLS belong to the handshake.
    final early = _in.takeBytes();
    try {
      await _waitWritten();
      final s = await RawSecureSocket.secureServer(_sock, ctx,
          subscription: sub, bufferedData: early.isEmpty ? null : early);
      _sock = s;
      _secure = true;
      _session.tlsStarted();
      _listen();
    } catch (_) {
      close();
    }
  }

  /// The 220 must be on the wire before the handshake starts.
  Future<void> _waitWritten() async {
    _flush();
    if (_out.isEmpty) return;
    final done = Completer<void>();
    _drained = done;
    await done.future.timeout(const Duration(seconds: 30), onTimeout: () {});
  }

  Completer<void>? _drained;

  void _say(String line) {
    if (_closed) return;
    _out.add(Uint8List.fromList(utf8.encode('$line\r\n')));
    _flush();
  }

  void _flush() {
    while (_out.isNotEmpty) {
      final b = _out.first;
      int n;
      try {
        n = _sock.write(b, _outAt);
      } catch (_) {
        close();
        return;
      }
      _outAt += n;
      if (_outAt < b.length) {
        _sock.writeEventsEnabled = true;
        return;
      }
      _out.removeAt(0);
      _outAt = 0;
    }
    final d = _drained;
    if (d != null && !d.isCompleted) d.complete();
    _drained = null;
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _idle?.cancel();
    gw._conns.remove(this);
    unawaited(_session.closed());
    try {
      _sock.close();
    } catch (_) {}
  }

  // ── SmtpHost ──────────────────────────────────────────────────────────

  @override
  String get hostname => gw.hostname ?? gw.domains.first;

  @override
  Set<String> get domains => gw.domains;

  @override
  bool get tlsOffered => !_secure && gw._tls != null;

  @override
  String? recipient(String local) {
    final call = local.toUpperCase();
    // A person: an X1, or a callsign an authority issued that a key holds.
    // Not a bot, a station, a machine or a group (X2 to X5).
    if (RegExp(r'^X[2-5]').hasMatch(call)) return null;
    if (!RegExp(r'^[A-Z0-9/]{3,12}$').hasMatch(call)) return null;
    return gw.keyFor(call) == null ? null : call;
  }

  @override
  Future<void> beginData() async {
    await _dropSpool();
    _spool = gw._spoolPath();
    _sink = File(_spool!).openWrite();
  }

  @override
  void dataLine(Uint8List line) => _sink?.add(line);

  @override
  Future<String> endData(String envelopeFrom, Map<String, String> rcpts) async {
    final path = _spool;
    final sink = _sink;
    _sink = null;
    _spool = null;
    if (path == null || sink == null) return '451 4.3.0 lost the mail';
    try {
      await sink.close();
      return await gw._deliver(path, envelopeFrom, rcpts);
    } finally {
      await File(path).delete().catchError((_) => File(path));
    }
  }

  @override
  Future<void> abortData() => _dropSpool();

  Future<void> _dropSpool() async {
    final sink = _sink;
    final path = _spool;
    _sink = null;
    _spool = null;
    if (sink != null) await sink.close().catchError((_) {});
    if (path != null) {
      await File(path).delete().catchError((_) => File(path));
    }
  }
}

/// A mail a person left, fetched and whole: on disk at [path], what it
/// says, its size, and the mail itself when small.
class EmailFetched {
  EmailFetched(
      {required this.path,
      required this.read,
      required this.size,
      required this.mime});
  final String path;
  final EmailRead read;
  final int size;
  final String mime;
}

/// On a worker: the sealed mail at [job.$1] opened with [job.$2]; the
/// mail without its attachments (small: they were cut out) and the
/// attachments it names as (file, sha256 hex, size), or null when it does
/// not open.
Future<(Uint8List, List<(String, String, int)>)?> _openOutMail(
    (String, Uint8List) job) async {
  final (enc, shared) = job;
  final b = BytesBuilder(copy: false);
  if (!await emailCbcOpen(File(enc).openRead(), shared, null, b.add)) {
    return null;
  }
  final template = b.takeBytes();
  final r = emailRead(template);
  return (
    template,
    [for (final a in r.attachments) (a.file, a.sha256, a.size)]
  );
}

/// On a worker: the mail put back together at [job.$4], each attachment
/// opened with the key the mail names, checked against its content hash
/// and written in as base64 while it is read (never whole in memory);
/// (from, subject, text, size, the mail when small), or null.
Future<(String, String, String, int, String)?> _joinOutMail(
    (Uint8List, Map<String, (String, String)>, Uint8List, String) job) async {
  final (template, files, shared, whole) = job;
  final plan = emailJoinPlan(template);
  if (plan == null) return null;
  final sink = File(whole).openWrite();
  var ok = true;
  try {
    for (final (text, file) in plan) {
      sink.write(text);
      if (file == null) continue;
      final f = files[file];
      if (f == null) {
        ok = false;
        break;
      }
      final (path, shaHex) = f;
      final (key, iv) = emailAttachmentKey(shared, HEX.decode(shaHex));
      final enc = EmailBase64Encoder();
      final digest = DigestSink();
      final hash = crypto.sha256.startChunkedConversion(digest);
      final opened = await emailCbcOpen(File(path).openRead(), key, iv, (b) {
        hash.add(b);
        sink.write(enc.add(b));
      });
      hash.close();
      sink.write(enc.close());
      if (!opened || emailHex(digest.value?.bytes ?? const []) != shaHex) {
        ok = false;
        break;
      }
      await sink.flush();
    }
  } finally {
    await sink.close();
  }
  if (!ok) return null;
  final size = await File(whole).length();
  final r = emailRead(template);
  return (
    r.from,
    r.subject,
    r.text,
    size,
    size <= EmailOut.keepMime
        ? await File(whole).openRead(0, EmailOut.keepMime).transform(latin1.decoder).join()
        : '',
  );
}
