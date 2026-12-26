/*
 * A station's web side, the one every host runs (a server on a mast, a phone
 * sharing its hotspot): the page from xprs-dev/portal at `/`, the map's
 * libraries it loads at `/lib/<name>` (so the page needs no internet), the
 * core's WebChatApi at `/api/...`, files by reference streamed both ways with
 * `Range:`, and the Reticulum gateway at `/rns`. The socket half only; every
 * rule about what a visitor may read or post lives in WebChatApi. A host adds
 * what only it serves through [extra] (a phone's installers at `/app`).
 *
 * Plain HTTP, or HTTPS with [startSecure]. Two transport chores live here
 * too, no rules of the visitor API: answering ACME HTTP-01 challenges
 * ([acmeChallenges], for the server's own certificate) and sending a visitor
 * who came by the public name to HTTPS once there is a certificate
 * ([redirectHosts]).
 */
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../../connections/internet/public_name/public_name.dart';
import '../log_service.dart';
import '../web_chat_api.dart';
import '../xprs/xprs_bench_status.dart';
import 'rns_gateway_io.dart';

class StationWebServer implements AcmeWebServer {
  /// [page] is the web chat page; [pageGz] the same gzipped, when the host
  /// made it already (a phone does it off the UI isolate). [lib] gives one
  /// of the page's libraries, gzipped, or null when there is no such one.
  StationWebServer({
    required this.api,
    required Uint8List page,
    Uint8List? pageGz,
    Map<String, Uint8List> libs = const {},
    Future<Uint8List?> Function(String name)? lib,
    this.extra,
  })  : _html = page,
        _gz = pageGz ?? Uint8List.fromList(gzip.encode(page)),
        _libOf = lib ?? ((n) async => libs[n]);

  final WebChatApi api;
  /// The Reticulum gateway at /rns, when this station is one.
  RnsGateway? gateway;
  /// What only this host serves: a phone's installers at `/app`, or a whole
  /// site on a name of its own (the server's portal_host). Asked for the
  /// root and before a 404, never before ACME, `/rns` or the redirect to
  /// HTTPS. True when it answered.
  final Future<bool> Function(HttpRequest req)? extra;

  /// `/api/email...`, answered by the host e-mail gateway when it runs one
  /// (station/email/email_listener_io.dart), on every server it starts.
  /// [loopback] is a request from this machine that no proxy forwarded.
  static Future<bool> Function(HttpRequest req, {required bool loopback})?
      emailApi;
  final Uint8List _html;
  final Uint8List _gz;
  final Future<Uint8List?> Function(String name) _libOf;
  HttpServer? _server;

  bool get running => _server != null;

  /// The address it listens on ("::", "0.0.0.0", or one given).
  String address = '';

  /// Largest body a visitor may post: a signed wire is well under this.
  static const int maxBody = WebChatApi.maxBody;

  int get port => _server?.port ?? 0;

  // AcmeWebServer (core public_name): the public-name service drives these.
  @override
  final Map<String, String> acmeChallenges = {};
  @override
  Set<String> redirectHosts = {};
  @override
  int httpsPort = 443;
  @override
  bool challengesViaHttps = false;
  bool _tls = false;

  Future<void> start({required int port, String address = '0.0.0.0'}) =>
      _bind(HttpServer.bind(address, port, shared: false), address);

  /// Plain HTTP on every address, IPv6 and IPv4 ("::"), or IPv4 alone where
  /// IPv6 is switched off. Returns the address it listens on.
  Future<String> startAnywhere({required int port}) async {
    try {
      await start(port: port, address: '::');
      return '::';
    } on SocketException catch (e) {
      // A port already taken fails again here, and says so.
      LogService.instance.add('web chat: no IPv6 ($e); IPv4 only');
      await start(port: port, address: '0.0.0.0');
      return '0.0.0.0';
    }
  }

  /// HTTPS with a PEM certificate chain and private key.
  @override
  Future<void> startSecure({
    required int port,
    required String address,
    required List<int> certificateChain,
    required List<int> privateKey,
  }) {
    final ctx = SecurityContext()
      ..useCertificateChainBytes(certificateChain)
      ..usePrivateKeyBytes(privateKey);
    return _bind(HttpServer.bindSecure(address, port, ctx, shared: false),
        address, tls: true);
  }

  Future<void> _bind(Future<HttpServer> bind, String address,
      {bool tls = false}) async {
    final s = await bind;
    _tls = tls;
    this.address = address;
    // A browser that went away leaves a socket behind; do not keep it long.
    s.idleTimeout = const Duration(seconds: 20);
    // Framed by the page itself and by Telegram's web client, which opens a
    // bot's Mini App (this page, for Karma's map) in a frame of its own; the
    // server's default (X-Frame-Options: SAMEORIGIN) refused it. Nobody else
    // frames the page: it holds a visitor's key.
    s.defaultResponseHeaders
      ..removeAll('x-frame-options')
      ..set('content-security-policy',
          "frame-ancestors 'self' https://web.telegram.org");
    s.listen(_handle, onError: (_) {});
    _server = s;
    LogService.instance
        .add('web chat: serving ${tls ? 'https' : 'http'} on $address:${s.port}');
  }

  @override
  Future<void> stop() async {
    await _server?.close(force: true);
    _server = null;
  }

  Future<void> _handle(HttpRequest req) async {
    final res = req.response;
    try {
      final path = req.uri.path;
      final read = req.method == 'GET' || req.method == 'HEAD';
      const acme = '/.well-known/acme-challenge/';
      final host = (req.headers.host ?? '').toLowerCase();
      if (read && path.startsWith(acme)) {
        final ka = acmeChallenges[path.substring(acme.length)];
        if (ka != null && challengesViaHttps && !_tls) {
          await res.redirect(Uri.parse('https://$host${req.uri}'));
          return;
        }
        res.statusCode = ka == null ? HttpStatus.notFound : HttpStatus.ok;
        res.headers.contentType = ContentType.text;
        if (ka != null) res.write(ka);
        await res.close();
      } else if (path == '/rns' && gateway != null) {
        // Reticulum for browsers (rns_gateway.dart), on HTTP and HTTPS alike.
        await gateway!.serve(req);
      } else if (read && redirectHosts.contains(host)) {
        final port = httpsPort == 443 ? '' : ':$httpsPort';
        await res.redirect(Uri.parse('https://$host$port${req.uri}'),
            status: HttpStatus.movedPermanently);
      } else if (read && (path == '/' || path == '/index.html')) {
        // A host that serves a whole site of its own on one of its names
        // (the server's portal_host: xprs.chat) answers its root itself;
        // every other name still gets this station's page.
        if (extra != null && await extra!(req)) return;
        await _page(req);
      } else if (read && path.startsWith('/lib/')) {
        await _lib(req, path.substring(5));
      } else if (path.startsWith('/api/')) {
        await _api(req);
      } else if (extra != null && await extra!(req)) {
        return;
      } else if (read && isAppPath(path)) {
        // A Mini App (hub1.xprs.dev/map/): the same page, which reads which
        // app it is from its own address. A new app needs no new name, no
        // certificate and nothing here.
        await _page(req);
      } else {
        res.statusCode = HttpStatus.notFound;
        await res.close();
      }
    } catch (_) {
      try {
        await res.close();
      } catch (_) {}
    }
  }

  /// `/<app>/`: one lower-case word between slashes (`/map/`), the address
  /// of a Mini App the page serves. Anything a host serves itself (`extra`,
  /// such as the app's `/app` installers) is answered first.
  static bool isAppPath(String path) =>
      _appPath.hasMatch(path) && !_notApps.contains(path.substring(1, path.length - 1));
  static final _appPath = RegExp(r'^/[a-z][a-z0-9-]{1,30}/$');
  /// Words the station's own paths use, never an app's name.
  static const _notApps = {'api', 'lib', 'app', 'in', 'rns'};

  Future<void> _page(HttpRequest req) async {
    final res = req.response;
    final takesGzip = (req.headers.value(HttpHeaders.acceptEncodingHeader) ?? '')
        .toLowerCase()
        .contains('gzip');
    final body = takesGzip ? _gz : _html;
    res.headers
      ..contentType = ContentType('text', 'html', charset: 'utf-8')
      ..contentLength = body.length
      ..set(HttpHeaders.cacheControlHeader, 'no-cache');
    if (takesGzip) res.headers.set(HttpHeaders.contentEncodingHeader, 'gzip');
    if (req.method != 'HEAD') res.add(body);
    await res.close();
  }

  /// One of the page's libraries (portal page/lib/, pinned): the same bytes
  /// for every visitor, so a browser keeps it a day.
  Future<void> _lib(HttpRequest req, String name) async {
    final res = req.response;
    final gz = await _libOf(name);
    if (gz == null) {
      res.statusCode = HttpStatus.notFound;
      await res.close();
      return;
    }
    final takesGzip = (req.headers.value(HttpHeaders.acceptEncodingHeader) ?? '')
        .toLowerCase()
        .contains('gzip');
    final body = takesGzip ? gz : Uint8List.fromList(gzip.decode(gz));
    res.headers
      ..contentType = name.endsWith('.css')
          ? ContentType('text', 'css', charset: 'utf-8')
          : ContentType('text', 'javascript', charset: 'utf-8')
      ..contentLength = body.length
      ..set(HttpHeaders.cacheControlHeader, 'public, max-age=86400');
    if (takesGzip) res.headers.set(HttpHeaders.contentEncodingHeader, 'gzip');
    if (req.method != 'HEAD') res.add(body);
    await res.close();
  }

  /// A file by reference, streamed both ways (API-HTTP.md): an upload goes
  /// into the store a part at a time, a download is read a part at a time and
  /// answers `Range:`, so a film plays and seeks without the server ever
  /// holding it whole.
  Future<bool> _file(HttpRequest req, String peer) async {
    final res = req.response;
    final ref = req.uri.path.substring(WebChatApi.filePath.length);
    if (req.method == 'POST') {
      final up = api.beginFilePut(ref, req.uri.queryParameters, peer,
          req.contentLength < 0 ? 0 : req.contentLength);
      if (up.reply != null) {
        await _json(res, up.reply!);
        return true;
      }
      try {
        await for (final c in req) {
          await up.add(c);
        }
      } catch (_) {
        await up.abort();
        rethrow;
      }
      await _json(res, await up.finish());
      return true;
    }
    if (req.method != 'GET' && req.method != 'HEAD') return false;
    // A world map this station borrows from another (WebChatApi.borrowMaps).
    if (api.isBorrowed(ref)) {
      final r = await api.borrowedPart(ref, req.headers.value(HttpHeaders.rangeHeader));
      if (r.bytes == null) {
        await _json(res, r);
        return true;
      }
      res.statusCode = r.status;
      res.headers.set(HttpHeaders.contentTypeHeader, r.contentType!);
      res.headers.set('Access-Control-Allow-Origin', '*');
      r.headers.forEach(res.headers.set);
      res.contentLength = r.bytes!.length;
      if (req.method != 'HEAD') res.add(r.bytes!);
      await res.close();
      return true;
    }
    final f = api.openFile(ref, session: req.uri.queryParameters['session']);
    if (f.reply != null) {
      await _json(res, f.reply!);
      return true;
    }
    var start = 0, end = f.size - 1;
    final range = req.headers.value(HttpHeaders.rangeHeader);
    final m = range == null ? null : RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(range.trim());
    if (m != null && f.size > 0) {
      final a = m.group(1)!, b = m.group(2)!;
      if (a.isEmpty && b.isNotEmpty) {
        start = (f.size - int.parse(b)).clamp(0, f.size - 1);
      } else if (a.isNotEmpty) {
        start = int.parse(a);
        if (b.isNotEmpty) end = int.parse(b).clamp(start, f.size - 1);
      }
      if (start >= f.size) {
        res.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        res.headers.set(HttpHeaders.contentRangeHeader, 'bytes */${f.size}');
        await res.close();
        return true;
      }
      res.statusCode = HttpStatus.partialContent;
      res.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/${f.size}');
    } else {
      res.statusCode = HttpStatus.ok;
    }
    res.headers.set(HttpHeaders.contentTypeHeader, f.contentType);
    res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    res.headers.set('Access-Control-Allow-Origin', '*');
    f.headers.forEach(res.headers.set);
    res.contentLength = f.size == 0 ? 0 : end - start + 1;
    if (req.method != 'HEAD') {
      const step = 256 << 10;
      for (var at = start; at <= end; at += step) {
        final n = (end - at + 1).clamp(0, step);
        final part = await f.read(at, n);
        if (part == null) break;
        res.add(part);
        await res.flush();
      }
    }
    await res.close();
    return true;
  }

  Future<void> _json(HttpResponse res, WebChatReply reply) async {
    final bytes = utf8.encode(jsonEncode(reply.json));
    res
      ..statusCode = reply.status
      ..headers.contentType = ContentType.json
      ..headers.set('Access-Control-Allow-Origin', '*')
      ..contentLength = bytes.length
      ..add(bytes);
    await res.close();
  }

  /// The caller is on this machine. The server listens on `::`, so a local
  /// IPv4 caller arrives as the mapped address.
  static bool _isLoopback(HttpRequest req) {
    final a = req.connectionInfo?.remoteAddress;
    if (a == null) return false;
    return a.isLoopback ||
        a.address == '::ffff:127.0.0.1' ||
        a.address == '127.0.0.1' ||
        a.address == '::1';
  }

  Future<void> _api(HttpRequest req) async {
    final res = req.response;
    var body = '';
    Uint8List? raw;
    // Behind a reverse proxy the socket's peer is the proxy; the per-visitor
    // rate limit wants the visitor. Trusted only from loopback.
    var peer = req.connectionInfo?.remoteAddress.address ?? '';
    final fwd = req.headers.value('x-forwarded-for');
    if (fwd != null && (peer == '127.0.0.1' || peer == '::1')) {
      peer = fwd.split(',').first.trim();
    }
    final email = emailApi;
    if (email != null &&
        (req.uri.path == '/api/email' || req.uri.path.startsWith('/api/email/')) &&
        await email(req, loopback: fwd == null && _isLoopback(req))) {
      return;
    }
    // The station's own readings of its archiver and file machinery
    // (core xprs_bench_status.dart), for a test or the operator ON THIS
    // MACHINE: a loopback socket that no proxy forwarded for. A visitor
    // arriving through a reverse proxy is also a loopback socket, which is
    // why the forwarded-for header refuses it.
    if (req.method == 'GET' && fwd == null && _isLoopback(req)) {
      final reading = xprsBenchStatus(req.uri.path,
          query: req.uri.queryParameters);
      if (reading != null) {
        res.headers.contentType = ContentType.json;
        res.write(jsonEncode({'ok': true, ...reading}));
        await res.close();
        return;
      }
    }
    // A file by reference (API-HTTP.md) is bytes, streamed.
    final isFile = req.uri.path.startsWith(WebChatApi.filePath);
    if (isFile && api.fileStore != null && await _file(req, peer)) return;
    final cap = isFile ? api.fileMax : maxBody;
    if (req.method == 'POST') {
      if (req.contentLength > cap) {
        res.statusCode = HttpStatus.requestEntityTooLarge;
        await res.close();
        return;
      }
      final chunks = <int>[];
      await for (final c in req) {
        chunks.addAll(c);
        if (chunks.length > cap) {
          res.statusCode = HttpStatus.requestEntityTooLarge;
          await res.close();
          return;
        }
      }
      if (isFile) {
        raw = Uint8List.fromList(chunks);
      } else {
        body = utf8.decode(chunks, allowMalformed: true);
      }
    }
    // Make this station fetch a file, for a test on this machine (the same
    // gate as the readings above).
    if (req.method == 'POST' &&
        req.uri.path == kXprsFileFetchPath &&
        fwd == null &&
        _isLoopback(req)) {
      Map<String, dynamic> asked;
      try {
        asked = jsonDecode(body) as Map<String, dynamic>;
      } catch (_) {
        asked = const {};
      }
      final done = await xprsBenchFetchFile(asked);
      res.headers.contentType = ContentType.json;
      res.write(jsonEncode(done));
      await res.close();
      return;
    }
    final reply = await api.handle(
        req.method, req.uri.path, req.uri.queryParameters, body,
        peer: peer, raw: raw);
    if (reply.bytes != null) {
      res.statusCode = reply.status;
      res.headers.set(HttpHeaders.contentTypeHeader, reply.contentType!);
      res.headers.set('Access-Control-Allow-Origin', '*');
      reply.headers.forEach(res.headers.set);
      res.contentLength = reply.bytes!.length;
      if (req.method != 'HEAD') res.add(reply.bytes!);
      await res.close();
      return;
    }
    final bytes = utf8.encode(jsonEncode(reply.json));
    res
      ..statusCode = reply.status
      ..headers.contentType = ContentType.json
      ..headers.set('Access-Control-Allow-Origin', '*')
      ..contentLength = bytes.length
      ..add(bytes);
    await res.close();
  }
}
