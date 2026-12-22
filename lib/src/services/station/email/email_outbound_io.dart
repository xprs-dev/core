/// Mail leaving for other domains (docs/plan-email.md "Going out"): the
/// queue on disk and the SMTP client.
///
/// Straight to the mail server of the recipient (its MX), or through one
/// relay when the config names it: large providers take no mail from home
/// connections, whatever the domain says, and a relay is the way round.
///
/// - Kept on disk before the writer is told it is out, so a restart loses
///   nothing. A server that says "later" is asked again on a schedule of
///   one-shot timers, armed only while something waits; one that says "no",
///   or two days of "later", ends in [failed].
/// - The mail is streamed from disk; nothing is whole in memory.
/// - TLS whenever the other side offers it. To a relay TLS is a must, with
///   a certificate that checks: a password never leaves in the clear.
/// - An MX is somebody else saying where to connect: only public addresses
///   are, so a domain cannot aim this server at its own network.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../../log_service.dart';
import 'email_dkim_key_io.dart';
import 'email_dns_io.dart';
import 'email_outmail.dart';
import 'email_writer.dart' show emailTextBody;

/// A server that sends on for us.
class EmailRelay {
  const EmailRelay(this.host, this.port, {this.user = '', this.password = ''});
  final String host;
  final int port;
  final String user;
  final String password;
}

enum EmailSendState { sent, later, refused }

class EmailSendResult {
  const EmailSendResult(this.state, [this.why = '']);
  final EmailSendState state;

  /// The reply of the other server, or what went wrong.
  final String why;
}

/// One mail in the queue.
class EmailQueued {
  EmailQueued(this.id, this.writer, this.from, this.to,
      {this.tries = 0, required this.dueMs});
  final String id;

  /// The callsign that wrote it, told when it cannot be delivered.
  final String writer;
  final String from;
  final String to;
  int tries;
  int dueMs;
  String get domain => to.substring(to.indexOf('@') + 1);

  Map<String, Object?> toJson() => {
        'id': id, 'writer': writer, 'from': from, 'to': to, //
        'tries': tries, 'due': dueMs,
      };

  static EmailQueued? of(Object? o) {
    if (o is! Map) return null;
    final id = '${o['id'] ?? ''}';
    if (id.isEmpty || '${o['to'] ?? ''}'.isEmpty) return null;
    return EmailQueued(id, '${o['writer']}', '${o['from']}', '${o['to']}',
        tries: (o['tries'] as num?)?.toInt() ?? 0,
        dueMs: (o['due'] as num?)?.toInt() ?? 0);
  }
}

class EmailOutbound {
  EmailOutbound({
    required this.dir,
    required this.hostname,
    required this.failed,
    this.relay,
    this.dkim,
    this.signFor,
    EmailDns? dns,
    this.mxPort = 25,
    this.publicOnly = true,
    this.trust,
    int Function()? nowMs,
  })  : dns = dns ?? EmailDns(),
        _nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  final String dir;

  /// What this server calls itself (EHLO).
  final String hostname;
  final EmailRelay? relay;

  /// The key mail is signed with, and the names it may speak for: the
  /// domain of the writer always, these beside it (the station own name).
  /// Only a name whose DNS publishes the key is signed for: a signature
  /// nobody can check is worse than none.
  final EmailDkimKey? dkim;
  final List<String> Function()? signFor;
  final EmailDns dns;

  /// Tests only: another port, local addresses, their certificate.
  final int mxPort;
  final bool publicOnly;
  final SecurityContext? trust;
  final int Function() _nowMs;

  /// [m] will not be delivered, because [why].
  final Future<void> Function(EmailQueued m, String why) failed;

  static const int maxQueued = 500;
  static const int maxBusy = 3;
  static const Duration _wait = Duration(minutes: 2);

  /// One attempt at one address, whole: a server that goes silent, or
  /// answers a byte at a time, holds its place no longer. Three minutes
  /// and what the mail needs at 20 kB a second.
  Duration attempt = const Duration(minutes: 3);
  Duration _deadline(int size) => attempt + Duration(seconds: size ~/ 20000);
  static const List<Duration> _again = [
    Duration(minutes: 5),
    Duration(minutes: 15),
    Duration(hours: 1),
    Duration(hours: 3),
    Duration(hours: 6),
    Duration(hours: 12),
    Duration(hours: 24),
  ];

  final Map<String, EmailQueued> _queue = {};
  final Map<String, Future<void>> _busy = {};
  Timer? _timer;
  bool _stopped = false;

  int sent = 0;
  int refused = 0;
  int get waiting => _queue.length;

  String _eml(String id) => '$dir/$id.eml';
  String _json(String id) => '$dir/$id.json';

  Future<void> start() async {
    _stopped = false;
    await Directory(dir).create(recursive: true);
    await for (final f in Directory(dir).list()) {
      if (f is! File || !f.path.endsWith('.json')) continue;
      try {
        final m = EmailQueued.of(jsonDecode(await f.readAsString()));
        if (m != null && await File(_eml(m.id)).exists()) _queue[m.id] = m;
      } catch (_) {}
    }
    // What a stop left half written has no record, and is no mail.
    await for (final f in Directory(dir).list()) {
      final name = f.uri.pathSegments.last;
      if (f is File && !_queue.containsKey(name.split('.').first)) {
        await f.delete().catchError((_) => f);
      }
    }
    _next();
  }

  Future<void> stop() async {
    _stopped = true;
    _timer?.cancel();
    await Future.wait(_busy.values.toList())
        .timeout(const Duration(seconds: 20), onTimeout: () => const []);
  }

  /// Done when nothing is being sent now (tests).
  Future<void> settled() async {
    while (_busy.isNotEmpty) {
      await Future.wait(_busy.values.toList());
    }
  }

  /// The mail at [path] taken for delivery: on disk when this returns
  /// true. [id] is safe as a file name.
  Future<bool> add(String path, {
    required String id,
    required String writer,
    required String from,
    required String to,
  }) async {
    if (_queue.containsKey(id)) return true;
    if (_queue.length >= maxQueued) return false;
    final m = EmailQueued(id, writer, from, to, dueMs: _nowMs());
    await _rewrite(path, m);
    await _save(m);
    _queue[id] = m;
    _next();
    return true;
  }

  /// [path] with the headers this gateway stands for, as `<id>.eml`.
  Future<void> _rewrite(String path, EmailQueued m) async {
    const maxHead = 256 * 1024;
    final f = await File(path).open();
    final Uint8List start;
    try {
      start = await f.read(maxHead);
    } finally {
      await f.close();
    }
    final text = latin1.decode(start);
    final end = RegExp(r'\r?\n\r?\n').firstMatch(text);
    if (end == null) throw const FormatException('a mail without a body');
    final head = text.substring(0, end.start);
    // One text, all of it read: written so that it can be read.
    final plain = await File(path).length() == start.length
        ? emailPlainOf(head, text.substring(end.end))
        : null;
    final (how, body) = plain == null ? (null, '') : emailTextBody(plain);
    final out = File(_eml(m.id)).openWrite();
    try {
      out.add(latin1.encode(emailOutHead(head,
          encoding: how,
          from: m.from,
          to: m.to,
          id: m.id,
          domain: m.from.substring(m.from.indexOf('@') + 1))));
      if (plain != null) {
        out.add(latin1.encode(body));
        await out.flush();
        return;
      }
      // Line breaks made whole here, so what is signed is what is sent.
      final whole = EmailDotStuffer(dots: false);
      await out.addStream(File(path).openRead(end.end).map(whole.add));
      await out.flush();
    } finally {
      await out.close();
    }
  }

  Future<void> _save(EmailQueued m) async {
    final tmp = File('${_json(m.id)}.tmp');
    await tmp.writeAsString(jsonEncode(m.toJson()), flush: true);
    await tmp.rename(_json(m.id));
  }

  Future<void> _drop(EmailQueued m) async {
    _queue.remove(m.id);
    for (final p in [_json(m.id), _eml(m.id)]) {
      await File(p).delete().catchError((_) => File(p));
    }
  }

  /// Start what is due; one timer for the next that is not.
  void _next() {
    _timer?.cancel();
    _timer = null;
    if (_stopped) return;
    final now = _nowMs();
    int? soonest;
    // One mail at a time to one domain: a slow one delays only itself.
    final talking = {for (final id in _busy.keys) _queue[id]?.domain};
    for (final m in _queue.values) {
      if (_busy.containsKey(m.id)) continue;
      if (m.dueMs <= now && talking.contains(m.domain)) continue;
      if (m.dueMs <= now) {
        if (_busy.length >= maxBusy) return; // the next to finish calls again
        talking.add(m.domain);
        _busy[m.id] = _try(m).whenComplete(() {
          _busy.remove(m.id);
          _next();
        });
      } else if (soonest == null || m.dueMs < soonest) {
        soonest = m.dueMs;
      }
    }
    if (soonest != null) {
      _timer = Timer(Duration(milliseconds: soonest - now), _next);
    }
  }

  Future<void> _try(EmailQueued m) async {
    EmailSendResult r;
    try {
      r = await deliver(m.from, m.to, _eml(m.id));
    } catch (e) {
      r = EmailSendResult(EmailSendState.later, _short('$e'));
    }
    // The domain, never the address: the log is not the place for whom
    // people write to, and the words of the other server often name them.
    LogService.instance.add('email: to ${m.domain} ${r.state.name}'
        '${r.state == EmailSendState.sent ? '' : ' (${emailBareReason(r.why)})'}');
    try {
      if (r.state == EmailSendState.sent) {
        sent++;
        await _drop(m);
      } else if (r.state == EmailSendState.refused ||
          m.tries >= _again.length) {
        refused++;
        await failed(m, r.why);
        await _drop(m);
      } else {
        m.dueMs = _nowMs() + _again[m.tries].inMilliseconds;
        m.tries++;
        await _save(m);
      }
    } catch (e) {
      LogService.instance.add('email: the queue could not be written: $e');
      m.dueMs = _nowMs() + _again.first.inMilliseconds;
    }
  }

  final Map<String, (bool, int)> _published = {};

  /// The names this key may sign for now; DNS is asked once an hour each,
  /// after five minutes when it had no record yet.
  Future<List<String>> _signers(String domain) async {
    final key = dkim;
    if (key == null) return const [];
    final out = <String>[];
    for (final d in {domain, ...?signFor?.call()}) {
      final now = _nowMs();
      var known = _published[d];
      if (known == null || now - known.$2 > (known.$1 ? 3600000 : 300000)) {
        try {
          final txt = await dns.txt(EmailDkimKey.recordName(d));
          known = (txt.any(key.isPublishedBy), now);
          if (!known.$1) {
            LogService.instance.add('email: mail is not signed for $d: its DNS '
                'has no ${EmailDkimKey.recordName(d)} record with our key');
          }
          _published[d] = known;
        } on EmailDnsUnavailable {
          // Not known now; what was known last still holds.
        }
      }
      if (known?.$1 ?? false) out.add(d);
    }
    return out;
  }

  /// One attempt at one mail.
  Future<EmailSendResult> deliver(String from, String to, String path) async {
    final marks = StringBuffer();
    for (final d in await _signers(from.substring(from.indexOf('@') + 1))) {
      marks.write(await dkim!.sign(path, d, _nowMs()));
    }
    final signed = '$marks';
    final via = relay;
    if (via != null) {
      return _talk(via.host, await InternetAddress.lookup(via.host), via.port,
          from, to, path, via, signed);
    }
    final domain = to.substring(to.indexOf('@') + 1);
    var hosts = [for (final (_, h) in await dns.mx(domain)) h];
    if (hosts.length == 1 && hosts.first.isEmpty) {
      return EmailSendResult(
          EmailSendState.refused, '$domain does not take e-mail');
    }
    if (hosts.isEmpty) hosts = [domain]; // RFC 5321 5.1
    var last = EmailSendResult(
        EmailSendState.refused, 'no mail server found for $domain');
    for (final h in hosts.take(4)) {
      if (h.isEmpty) continue;
      // IPv4 only: it is the address the SPF record of the domain names.
      final ips = [
        for (final a in await dns.a(h))
          if (!publicOnly || emailIsPublicAddress(a)) a
      ];
      if (ips.isEmpty) continue;
      last = await _talk(h, ips.take(2).toList(), mxPort, from, to, path, null,
          signed);
      if (last.state != EmailSendState.later) return last;
    }
    return last;
  }

  Future<EmailSendResult> _talk(String host, List<InternetAddress> ips, int port,
      String from, String to, String path, EmailRelay? via, String signed) async {
    var last = EmailSendResult(EmailSendState.later, 'no address for $host');
    for (final ip in ips) {
      final c = _Client(host, _wait, trust);
      try {
        last = await c
            .send(ip, port, hostname, from, to, path, via, signed)
            .timeout(_deadline(await File(path).length()));
      } catch (e) {
        last = EmailSendResult(EmailSendState.later, _short('$host: $e'));
      } finally {
        c.close();
      }
      if (last.state != EmailSendState.later) return last;
    }
    return last;
  }

  static String _short(String s) {
    final one = s.replaceAll(RegExp(r'[\x00-\x1f]+'), ' ').trim();
    return one.length > 300 ? one.substring(0, 300) : one;
  }
}

/// [why] without addresses: what a log may hold.
String emailBareReason(String why) =>
    why.replaceAll(RegExp(r'[^\s<>()"]+@[^\s<>()"]+'), '(address)');

/// Whether [a] is an address on the public internet: not this machine, not
/// a private, shared, link-local, multicast or reserved one.
bool emailIsPublicAddress(InternetAddress a) {
  var b = a.rawAddress;
  if (b.length == 16) {
    final mapped = b.take(10).every((v) => v == 0) && b[10] == 255 && b[11] == 255;
    if (!mapped) {
      return (b[0] & 0xe0) == 0x20 && // 2000::/3
          !(b[0] == 0x20 && b[1] == 0x02) && // 6to4 names an IPv4 address
          !(b[0] == 0x20 && b[1] == 0x01 && b[2] == 0 && b[3] == 0);
    }
    b = Uint8List.sublistView(b, 12);
  }
  final x = b[0], y = b[1];
  return !(x == 0 ||
      x == 10 ||
      x == 127 ||
      x >= 224 ||
      (x == 100 && y >= 64 && y < 128) ||
      (x == 169 && y == 254) ||
      (x == 172 && y >= 16 && y < 32) ||
      (x == 192 && y == 168) ||
      (x == 192 && y == 0 && (b[2] == 0 || b[2] == 2)) ||
      (x == 198 && (y == 18 || y == 19)) ||
      (x == 198 && y == 51 && b[2] == 100) ||
      (x == 203 && y == 0 && b[2] == 113));
}

class _Reply {
  _Reply(this.code, this.lines);
  final int code;
  final List<String> lines;
  bool get ok => code >= 200 && code < 400;
  String get text => EmailOutbound._short(
      lines.isEmpty ? '$code' : '$code ${lines.join(' ')}');
  EmailSendResult get failure => EmailSendResult(
      code >= 500 ? EmailSendState.refused : EmailSendState.later, text);
}

/// One SMTP conversation, as the client.
class _Client {
  _Client(this.host, this.wait, this.trust);
  final String host;
  final Duration wait;
  final SecurityContext? trust;

  late Socket _s;
  StreamSubscription<Uint8List>? _sub;
  bool _open = false;
  final List<int> _in = [];
  final List<String> _lines = [];
  final List<_Reply> _replies = [];
  Completer<void>? _more;
  Object? _gone;

  static const int _maxReply = 64 * 1024;

  void _listen() {
    _sub = _s.listen(_take,
        onError: (Object e) => _end(e),
        onDone: () => _end('the connection was closed'));
  }

  void _end(Object why) {
    _gone ??= why;
    _wake();
  }

  void _wake() {
    final m = _more;
    _more = null;
    if (m != null && !m.isCompleted) m.complete();
  }

  void _take(Uint8List d) {
    _in.addAll(d);
    if (_in.length > _maxReply) return _end('a reply without end');
    int i;
    while ((i = _in.indexOf(10)) >= 0) {
      final line = latin1.decode(_in.sublist(0, i)).trimRight();
      _in.removeRange(0, i + 1);
      final code = line.length < 3 ? null : int.tryParse(line.substring(0, 3));
      if (code == null) return _end('not an SMTP server');
      _lines.add(line.length > 4 ? line.substring(4) : '');
      if (_lines.length > 200) return _end('a reply without end');
      if (line.length > 3 && line[3] == '-') continue;
      _replies.add(_Reply(code, List.of(_lines)));
      _lines.clear();
    }
    _wake();
  }

  Future<_Reply> _reply() async {
    // Woken by every piece that arrives; a reply may take several.
    final by = DateTime.now().add(wait);
    while (_replies.isEmpty && _gone == null) {
      final m = _more = Completer<void>();
      await m.future.timeout(by.difference(DateTime.now()));
    }
    if (_replies.isNotEmpty) return _replies.removeAt(0);
    throw SocketException('${_gone ?? 'no reply'}');
  }

  Future<_Reply> _say(String line) {
    _s.add(latin1.encode('$line\r\n'));
    return _reply();
  }

  Future<void> _secure({required bool must}) async {
    // What came in clear before TLS is not an answer given inside it.
    _in.clear();
    _lines.clear();
    _replies.clear();
    final t = await SecureSocket.secure(_s,
        host: host,
        context: trust,
        // Between mail servers a certificate rarely checks, and the choice
        // is TLS or nothing at all; a relay must be who it says.
        onBadCertificate: must ? null : (_) => true)
        .timeout(const Duration(seconds: 30));
    await _sub?.cancel();
    _s = t;
    _gone = null;
    _listen();
  }

  Future<EmailSendResult> send(InternetAddress ip, int port, String self,
      String from, String to, String path, EmailRelay? via, String signed) async {
    _s = await Socket.connect(ip, port, timeout: const Duration(seconds: 30));
    _open = true;
    _s.done.ignore();
    _listen();
    var secure = false;
    if (via != null && port == 465) {
      await _secure(must: true);
      secure = true;
    }
    var r = await _reply();
    if (!r.ok) return r.failure;
    r = await _say('EHLO $self');
    if (!r.ok) return r.failure;
    if (!secure && _offers(r, 'STARTTLS')) {
      final t = await _say('STARTTLS');
      if (t.ok) {
        await _secure(must: via != null);
        secure = true;
        r = await _say('EHLO $self');
        if (!r.ok) return r.failure;
      }
    }
    if (via != null && !secure) {
      return const EmailSendResult(EmailSendState.later,
          'the relay offers no TLS; nothing was sent');
    }
    if (via != null && via.user.isNotEmpty) {
      final a = await _say('AUTH PLAIN ${base64.encode(
          utf8.encode('\x00${via.user}\x00${via.password}'))}');
      if (!a.ok) {
        // A wrong password is ours to mend, not a verdict on the mail.
        return EmailSendResult(
            EmailSendState.later, 'the relay refused the login (${a.code})');
      }
    }
    final size = await File(path).length() + signed.length;
    r = await _say('MAIL FROM:<$from>${_offers(r, 'SIZE') ? ' SIZE=$size' : ''}');
    if (!r.ok) return r.failure;
    r = await _say('RCPT TO:<$to>');
    if (!r.ok) return r.failure;
    r = await _say('DATA');
    if (r.code != 354) return r.failure;
    final dots = EmailDotStuffer();
    _s.add(dots.add(latin1.encode(signed)));
    await _s.addStream(File(path).openRead().map(dots.add));
    _s.add(dots.close());
    r = await _reply();
    if (!r.ok) return r.failure;
    try {
      _s.add(latin1.encode('QUIT\r\n'));
      await _s.flush();
    } catch (_) {}
    return EmailSendResult(EmailSendState.sent, r.text);
  }

  static bool _offers(_Reply r, String what) => r.lines
      .any((l) => l.toUpperCase().split(' ').first == what);

  void close() {
    if (!_open) return;
    unawaited(_sub?.cancel());
    _s.destroy();
  }
}
