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
import 'package:reticulum/reticulum.dart' show MediaRef, Tier;

import '../../../platform/off_thread.dart';
import '../../../profile/device_identity.dart';
import '../../../util/digest_sink.dart';
import '../../bridges/email/xprs_email_bridge.dart';
import '../../bridges/email/xprs_email_reader.dart';
import '../../bridges/email/xprs_email_sender.dart';
import '../../log_service.dart';
import '../../mesh/mesh_service.dart';
import '../../receive/packet_gateway.dart';
import '../../reticulum/rns_service.dart';
import '../../xprs/xprs_archive.dart';
import '../../xprs/xprs_sig.dart' show xprsProfileScalar;
import '../../xprs/xprs_file_acl.dart';
import '../../xprs/xprs_id.dart';
import '../../xprs/xprs_ingest.dart';
import '../../xprs/xprs_packet.dart';
import '../../xprs/xprs_publisher.dart';
import '../../xprs/xprs_receipt.dart';
import 'email_address.dart';
import 'email_dkim_io.dart';
import 'email_dkim_key_io.dart';
import 'email_dns_io.dart';
import 'email_limits.dart';
import 'email_outbound_io.dart';
import 'email_policy.dart';
import 'email_read.dart';
import 'email_gateway.dart';
import 'email_writer.dart';
import 'email_split_io.dart';
import 'smtp_session.dart';

class XprsEmailGateway {
  XprsEmailGateway({
    required Set<String> domains,
    required this.spoolDir,
    this.tlsDir,
    this.port = 25,
    this.address = '::',
    this.maxBytes = 10 * 1024 * 1024,
    this.hostname,
    this.send = 'off',
    this.relay,
    this.sendAs,
    EmailLimits? limits,
  })  : domains = {...domains, if (sendAs != null) sendAs},
        limits = limits ?? EmailLimits();

  /// The domains mail is taken for, lower case ([sendAs] among them, so an
  /// answer to it arrives).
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

  /// Writing out to other domains: `off`, `on` (delivered over SMTP,
  /// email_outbound_io.dart), or `mock` (recorded, never delivered: for
  /// tests). Mail between people of these domains stays inside XPRS
  /// whatever this says.
  final String send;

  /// The server mail to other domains goes through; their own when null.
  final EmailRelay? relay;

  /// Names of this station mail may also be signed for (its public name).
  List<String> Function() stationNames = () => const [];

  /// The key mail is signed with, once made; its DNS record is what a
  /// domain publishes (`/api/email`, `dkim`).
  EmailDkimKey? dkim;

  /// The domain mail to the outside is from, when not the writer own
  /// (`x1abcd@xprs.chat` leaves as `x1abcd@<sendAs>`). For a domain others
  /// do not trust: a new one, or one on a blocklist, is refused whatever
  /// the mail says (xprs.chat on the Spamhaus DBL, 2026-12-22).
  final String? sendAs;

  /// What one callsign, sender or address may move (email_limits.dart).
  final EmailLimits limits;

  /// DNS, for the sender checks and for finding mail servers.
  EmailDns dns = EmailDns();

  /// Whether a mail from outside may claim its `From:` ([_vouched]);
  /// injectable for tests. The reply that refuses it, or null.
  late Future<String?> Function(String path, String peer, String envelope,
      String from) vouched = _vouched;

  /// The queue to other domains, while [send] is `on`.
  EmailOutbound? outbound;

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
  /// An IPv6 host has as many addresses as it likes, so they are counted by
  /// network ([EmailLimits.netOf]).
  static const int maxConnections = 32;
  static const int maxPerAddress = 3;

  /// A whole conversation, at most.
  static const Duration session = Duration(minutes: 15);
  static const Duration idle = Duration(minutes: 5);

  // Injected for tests; the core singletons otherwise.
  String? Function(String callsign) keyFor =
      (c) => RnsService.instance.pubkeyForCallsign(c);
  String Function() gatewayName = () => XprsArchive.instance.archiverName;

  /// Who answers for this server: mail to `postmaster@` and `abuse@` is
  /// theirs. RFC 5321 (4.5.1) wants the first taken by every mail server, and
  /// both are where the keepers of blocklists write.
  List<String> Function() owners = () =>
      DeviceIdentity.instance.ready ? DeviceIdentity.instance.owners() : const [];
  static const Set<String> _roles = {'postmaster', 'abuse'};
  BigInt? Function() gatewayScalar = _scalar;
  /// Keep [f] (read from disk in pieces) for [forPubHex]; its token, or
  /// null when it could not be kept.
  Future<String?> Function(EmailFile f, String forPubHex) store = _storeFile;
  void Function(String from, String wire) hand = (from, wire) =>
      PacketGateway.instance.receiveInternet(
          from, Uint8List.fromList(utf8.encode(wire)),
          bearer: 'email');

  /// The notices handed on are on disk. The archive writes behind, 2 to 20 s
  /// later, and nobody else has a notice (e-mail is asked for): a mail said
  /// to be taken, then lost to a power cut, is lost for good, since its
  /// sender forgets it at the 250.
  Future<bool> Function() kept = () async {
    await XprsArchive.instance.flushNow();
    return XprsArchive.instance.ready;
  };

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
    final w = await MeshService.instance.media
        ?.beginHostedAsync(f.ext, originPubHex: forPubHex, tier: 1);
    if (w == null) return null;
    try {
      await for (final chunk in File(f.path).openRead()) {
        await w.add(chunk);
      }
      final key = await w.finish();
      return key == null ? null : 'file:$key.${f.ext}';
    } catch (e) {
      await w.abort();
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
      if (f is File && f.path != _writtenPath &&
          f.path != _limitsPath &&
          f.path != _dkimPath) {
        await f.delete().catchError((_) => f);
      } else if (f is Directory && f.path != _queueDir) {
        await f.delete(recursive: true).catchError((_) => f);
      }
    }
    await _loadWritten();
    await _loadLimits();
    if (send == 'on') {
      final key = dkim ??= await EmailDkimKey.open(_dkimPath);
      final o = outbound ??= EmailOutbound(
          dir: _queueDir,
          // The greeting is judged like the sender.
          hostname: sendAs ?? hostname ?? domains.first,
          relay: relay,
          dkim: key,
          signFor: () => stationNames(),
          dns: dns,
          failed: (m, why) => _notDelivered(m.writer, m.from, m.to, why));
      await o.start();
    }
    await _refreshTls();
    XprsIngest.onGatewayOut = takeOut;
    XprsEmailBridge.here = _said;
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
    if (XprsEmailBridge.here == _said) XprsEmailBridge.here = null;
    // What is still being fetched comes again: its writer was not told yet.
    _stopping = true;
    for (final t in _retries.values) {
      t.cancel();
    }
    _retries.clear();
    await outDone().timeout(const Duration(seconds: 5), onTimeout: () {});
    await outbound?.stop();
    if (_limitsSave != null) {
      _limitsSave!.cancel();
      await _saveLimits();
    }
    await _server?.close();
    _server = null;
    for (final c in _conns.toList()) {
      c.close();
    }
  }

  /// This gateway, for the people logged in on this station.
  ({String domain, String gateway, String key, bool sends})? _said() {
    final name = gatewayName(), key = keyFor(name);
    return key == null
        ? null
        : (domain: domains.first, gateway: name, key: key, sends: send == 'on' || send == 'mock');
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
    final net = EmailLimits.netOf(peer);
    final fromPeer =
        _conns.where((c) => EmailLimits.netOf(c.peer) == net).length;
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
  static const int maxOutBusy = 8;
  int _outBusy = 0;
  bool _stopping = false;

  /// Writers with a mail being fetched: one each, so one of them (their
  /// phone gone, or files that do not exist) never stops the others.
  final Set<String> _outWriters = {};

  /// How long a file a mail names is waited for. Later than this it is
  /// taken when it does arrive ([_writeOut]).
  Duration fetchWait = const Duration(seconds: 40);

  /// When a file did not come, it is asked for again after each of these:
  /// an ask is one packet, and one sent while the phone is reconnecting is
  /// lost. One-shot timers, for as long as a mail waits.
  List<Duration> fetchAgain = const [
    Duration(seconds: 5),
    Duration(seconds: 30),
    Duration(minutes: 2),
    Duration(minutes: 10),
    Duration(minutes: 30),
    Duration(hours: 2),
  ];
  final Map<String, Timer> _retries = {};


  /// A person telling this gateway that a mail waits on their device
  /// (xprs_email_sender.dart): taken (true), fetched, put back together and
  /// written out. The receive-door hook; the work starts on the packet,
  /// never on a clock.
  bool takeOut(XprsPacket p) {
    if (!_writer.isOurs(p)) return false;
    // Written out already: the writer did not hear the receipt (it keeps
    // the mail until it does). Confirmed again, never written twice.
    final id = xprsIdentifier(p.without(const {'sig', 'via'}));
    final writer =
        _written[EmailNotice.keyOf(id, emailFileRef(p['file'] ?? '')?.sha256 ?? '')];
    if (writer != null) {
      _ack(id, writer);
      return true;
    }
    final n = _writer.notice(p);
    if (n == null) return true; // a repeat, or not the writer's
    // Kept with the mail that comes in (sealed, and for the writer alone), so
    // every device of the writer finds what they sent.
    XprsArchive.instance.admit(p, bearer: 'email', tier: Tier.followed);
    if (_outBusy >= maxOutBusy ||
        _outWriters.contains(n.writer) ||
        !limits.mayFetch(n.writer)) {
      _writer.forget(n);
      _waits(n);
      LogService.instance.add('email: busy, a mail from ${n.writer} waits');
      return true;
    }
    // Before anything is fetched: a flood costs this server nothing.
    // Counted once the mail is here (_writeOut): one that cannot be fetched
    // yet comes again and must not use up its writer's share.
    final over = limits.takeOut(n.writer, n.to, count: false);
    if (over != null) {
      LogService.instance.add('email: ${n.writer} over a limit: $over');
      _track(_refuseOut(n, over));
      return true;
    }
    _begin(n);
    return true;
  }

  void _begin(EmailNotice n) {
    _retries.remove(n.key)?.cancel();
    _outWriters.add(n.writer);
    _track(_writeOut(n).whenComplete(() {
      _outWriters.remove(n.writer);
      _nextWaiting();
    }));
  }

  /// [n] taken up again after the next pause; false when it was asked for
  /// often enough (its writer still has it, and hands it over again).
  bool _askAgain(EmailNotice n) {
    if (_stopping || n.tries >= fetchAgain.length) return false;
    // A writer with many mails that do not come is not worth many timers.
    if (!_retries.containsKey(n.key) &&
        (_retries.length >= _laterMax || !limits.mayFetch(n.writer))) {
      return false;
    }
    _retries[n.key]?.cancel();
    _retries[n.key] = Timer(fetchAgain[n.tries++], () {
      _retries.remove(n.key);
      _waits(n);
      _nextWaiting();
    });
    return true;
  }

  /// Notices that came while their writer, or this server, was busy: taken
  /// up as places come free, a few per writer.
  final List<EmailNotice> _later = [];
  static const int _laterMax = 200;
  static const int _laterEach = 10;

  void _waits(EmailNotice n) {
    if (_later.length >= _laterMax ||
        _later.where((o) => o.writer == n.writer).length >= _laterEach ||
        _later.any((o) => o.key == n.key) ||
        !limits.mayFetch(n.writer)) {
      return; // the writer hands it over again
    }
    _later.add(n);
  }

  void _nextWaiting() {
    if (_stopping) return;
    for (var i = 0; i < _later.length && _outBusy < maxOutBusy;) {
      final n = _later[i];
      if (_outWriters.contains(n.writer)) {
        i++;
        continue;
      }
      _later.removeAt(i);
      if (_written.containsKey(n.key)) continue;
      _begin(n);
    }
  }

  /// [work] counted as busy, and waited for by [outDone], until it ends.
  void _track(Future<void> work) {
    _outBusy++;
    late final Future<void> f;
    f = work.whenComplete(() {
      _outBusy--;
      _outs.remove(f);
    });
    _outs.add(f);
  }

  /// Files one mail may name.
  static const int _maxOutFiles = 50;

  final Set<Future<void>> _outs = {};

  /// Done when every mail being written out is (stop, and the tests).
  Future<void> outDone() async {
    await Future.wait(_outs.toList());
  }

  /// How a file a mail names is fetched to a path: the one file door,
  /// asking the writer first. Injectable for tests.
  Future<bool> Function(MediaRef ref, String path,
      {required String from, int? size, int? max}) fetchFile = _fetchFile;

  static Future<bool> _fetchFile(MediaRef ref, String path,
          {required String from, int? size, int? max}) =>
      // As if a person asked: whatever its size (its limit is [max]) and
      // whatever lane the writer can be reached on.
      XprsEmailReader.fetchToFile(ref, path,
          from: from, size: size, max: max, userTapped: true);

  /// [fetchFile] with [fetchWait]. What comes later than that is not lost:
  /// the notice is taken up again when the file is here.
  Future<bool> _fetchSoon(EmailNotice n, MediaRef ref, String path,
      {int? size, required int max}) async {
    // Between the writer and this gateway: it is on the writer device and
    // nowhere else. Taken for public, their archives were asked first and
    // the phone itself 45 seconds later.
    XprsFileAcl.instance.bind(ref.sha256Hex,
        scope: XprsFileScope.pair, members: [n.writer, gatewayName()]);
    var late = false;
    final f = fetchFile(ref, path, from: n.writer, size: size, max: max);
    void arrived(bool ok) {
      if (!late || !ok || _stopping || _written.containsKey(n.key)) return;
      _waits(n);
      _nextWaiting();
    }

    // Late, the file is in the store and the work folder it was for is
    // gone: an error then is an arrival too.
    unawaited(f.then(arrived, onError: (_) => arrived(true)));
    return f.timeout(fetchWait, onTimeout: () {
      late = true;
      return false;
    });
  }

  Future<void> _writeOut(EmailNotice n) async {
    final work = '$spoolDir/out-${n.id.length > 16 ? n.id.substring(0, 16) : n.id}';
    await Directory(work).create(recursive: true);
    try {
      final got = await _fetchOut(n, work, maxBytes);
      if (got == null) {
        _writer.forget(n);
        if (_askAgain(n)) return;
        limits.fetchFailed(n.writer);
        _limitsChanged();
        LogService.instance.add('email: the mail ${n.writer} left was not fetched');
        return;
      }
      final out = _writer.out(n, got.read, got.size, got.mime);
      if (out == null) {
        LogService.instance
            .add('email: a mail from ${n.writer} refused: From is not theirs');
        return;
      }
      final over = limits.takeOut(n.writer, n.to);
      _limitsChanged();
      if (over != null) return await _refuseOut(n, over);
      final domain = out.to.substring(out.to.indexOf('@') + 1);
      final queue = outbound;
      if (domains.contains(domain)) {
        if (!await _inside(out, got.path, n.writer)) {
          _writer.forget(n);
          return;
        }
      } else if (send == 'mock') {
        _record(out, 'mock');
      } else if (send == 'on' && queue != null) {
        // On disk here before the writer is told it is out.
        if (!await queue.add(got.path,
            id: _fileId(n.key),
            writer: n.writer,
            from: sendAs == null
                ? out.from
                : '${out.from.substring(0, out.from.indexOf('@'))}@$sendAs',
            to: out.to)) {
          _writer.forget(n);
          LogService.instance.add('email: the queue is full, a mail waits');
          return;
        }
        _record(out, 'smtp');
      } else {
        LogService.instance.add('email: not sending to $domain (sending is $send)');
        await _markWritten(n.key, n.writer);
        _ack(n.id, n.writer);
        await _notDelivered(n.writer, out.from, out.to,
            'this server does not send to other domains');
        return;
      }
      await _markWritten(n.key, n.writer);
      _ack(n.id, n.writer);
    } catch (e) {
      // Not ours to lose: the writer keeps it, and it is taken when it
      // comes again.
      _writer.forget(n);
      LogService.instance.add('email: writing out failed: ${e.runtimeType}');
    } finally {
      await Directory(work).delete(recursive: true).catchError((_) => Directory(work));
    }
  }

  static String _fileId(String id) {
    final v = id.replaceAll(RegExp('[^A-Za-z0-9]'), '');
    return v.length > 40 ? v.substring(0, 40) : v;
  }

  /// A mail over a limit is over for good: the writer is told, and told the
  /// gateway is done with it, so it is not handed over again and again.
  Future<void> _refuseOut(EmailNotice n, String why) async {
    await _markWritten(n.key, n.writer);
    _ack(n.id, n.writer);
    final told = limits.notice(n.writer);
    _limitsChanged();
    if (!told) return;
    await _notDelivered(
        n.writer, '${n.writer.toLowerCase()}@${domains.first}', n.to, why);
  }

  /// A mail that did not go, told to its writer as mail servers do: a mail
  /// from `mailer-daemon` at this domain, delivered inside XPRS.
  Future<void> _notDelivered(
      String writer, String address, String to, String why) async {
    final call = writer.toUpperCase();
    if (keyFor(call) == null) return;
    final reply = await inject(
        utf8.encode(emailCompose(
          from: 'mailer-daemon@${domains.first}',
          to: address,
          subject: 'Not delivered: $to',
          text: 'Your e-mail to $to was not delivered.\n\nReason: $why',
          domain: domains.first,
        )),
        'mailer-daemon@${domains.first}',
        {address: call});
    if (!reply.startsWith('250')) {
      LogService.instance.add('email: a failure notice was refused: $reply');
    }
  }

  // ── limits, kept across restarts ──────────────────────────────────────

  String get _limitsPath => '$spoolDir/limits.json';
  String get _queueDir => '$spoolDir/queue';
  String get _dkimPath => '$spoolDir/dkim.json';
  Timer? _limitsSave;

  /// Written once, a while after the first change of a burst.
  void _limitsChanged() {
    _limitsSave ??= Timer(const Duration(seconds: 10), () {
      unawaited(_saveLimits());
    });
  }

  Future<void> _saveLimits() async {
    _limitsSave = null;
    try {
      final tmp = File('$_limitsPath.tmp');
      await tmp.writeAsString(jsonEncode(limits.toJson()));
      await tmp.rename(_limitsPath);
    } catch (e) {
      LogService.instance.add('email: the limits could not be kept: $e');
    }
  }

  Future<void> _loadLimits() async {
    try {
      final f = File(_limitsPath);
      if (await f.exists()) {
        limits.load(jsonDecode(await f.readAsString()) as Map);
      }
    } catch (_) {}
  }

  /// SPF, DMARC and DKIM (email_policy.dart) for a mail from outside.
  Future<String?> _vouched(
      String path, String peer, String envelope, String from) async {
    var ip = InternetAddress(peer).rawAddress;
    if (ip.length == 16 &&
        ip.take(10).every((v) => v == 0) &&
        ip[10] == 255 &&
        ip[11] == 255) {
      ip = Uint8List.sublistView(ip, 12); // IPv4 on a dual socket
    }
    final at = envelope.lastIndexOf('@');
    try {
      return await emailMayClaim(_PolicyDns(dns),
          ip: ip,
          envelope: at < 0 ? '' : envelope.substring(at + 1).toLowerCase(),
          from: from.substring(from.indexOf('@') + 1),
          dkim: (org) => _dkim(path, org, dns));
    } on EmailDnsUnavailable {
      return '451 4.4.3 the sender could not be checked, try again later';
    }
  }

  static Future<bool> _dkim(String path, String org, EmailDns dns) =>
      offThread(emailDkimPasses, (path, org, dns), debugLabel: 'email-dkim');

  /// A mail from outside at the door, before it is read any further: who it
  /// says it is from, whether it may, and whether that sender, that address
  /// and these people have had enough. The reply that refuses it, or null,
  /// and the sender as it was checked: the only one used from here on.
  Future<(String?, String)> _admit(String path, String peer, String envelope,
      Map<String, String> rcpts) async {
    final from = await emailFromOf(path);
    if (from == null) {
      return ('550 5.6.0 clean headers and exactly one From: are needed', '');
    }
    // Nobody writes from this domain over SMTP: its people write through
    // XPRS, signed with their key.
    if (domains.contains(from.substring(from.indexOf('@') + 1))) {
      return ('550 5.7.1 mail from this domain does not come from outside', '');
    }
    final no = await vouched(path, peer, envelope, from);
    if (no != null) return (no, '');
    final over = limits.takeIn(peer, from, rcpts.values);
    _limitsChanged();
    return (over, from);
  }

  /// How a receipt leaves; injectable for tests.
  void Function(String wire) air =
      (w) => unawaited(XprsPublisher.instance.publishWire(w));

  /// Notices written out ([EmailNotice.key] -> writer), kept across restarts so a notice
  /// that comes again after one is confirmed, never written out twice.
  final Map<String, String> _written = {};
  static const int _writtenMax = 2000;
  final Map<String, int> _acked = {};
  String get _writtenPath => '$spoolDir/written.json';

  Future<void> _loadWritten() async {
    try {
      final f = File(_writtenPath);
      if (!await f.exists()) return;
      final m = jsonDecode(await f.readAsString()) as Map;
      m.forEach((k, v) => _written['$k'] = '$v');
    } catch (_) {}
  }

  Future<void> _markWritten(String id, String writer) async {
    _written[id] = writer;
    while (_written.length > _writtenMax) {
      _written.remove(_written.keys.first);
    }
    try {
      final tmp = File('$_writtenPath.tmp');
      await tmp.writeAsString(jsonEncode(_written), flush: true);
      await tmp.rename(_writtenPath);
    } catch (e) {
      LogService.instance.add('email: could not note a mail written: $e');
    }
  }

  /// The writer is told the mail is out: XPRS.md 9.7's `s:ack`, signed by
  /// this gateway, naming the notice. Until it hears it, it keeps the mail.
  /// The same notice, repeated, is confirmed once a minute at most.
  void _ack(String id, String writer) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final last = _acked.remove(id);
    _acked[id] = now;
    while (_acked.length > 200) {
      _acked.remove(_acked.keys.first);
    }
    if (last != null && now - last < 60000) {
      _acked[id] = last;
      return;
    }
    final key = gatewayScalar();
    final me = gatewayName();
    if (key == null || me.isEmpty) return;
    final r = XprsReceipt.ackFor(id, from: me, to: writer, key: key);
    if (r != null) air(r.encode());
    // A mail written on this very station: nobody hears their own receipt.
    XprsEmailSender.instance.confirm(id, me);
  }

  Future<EmailFetched?> _fetchOut(
      EmailNotice n, String work, int maxBytes) async {
    final ref = MediaRef.parse(n.file);
    if (ref == null || (n.size ?? 0) > maxBytes) return null;
    final enc = '$work/mail.enc';
    if (!await _fetchSoon(n, ref, enc, size: n.size, max: maxBytes)) {
      return null;
    }
    final opened = await offThread(_openOutMail, (enc, n.shared),
        debugLabel: 'email-out-open');
    if (opened == null) return null;
    final (template, atts) = opened;
    // What a mail says of its own size is only said: the files count as
    // they are, each once, and the whole again as it is written.
    if (atts.length > _maxOutFiles) return null;
    var total = await File(enc).length();
    final files = <String, (String, String)>{};
    for (final (file, sha, size) in atts) {
      final r = MediaRef.parse(file);
      if (r == null || size < 0 || total + size > maxBytes) return null;
      if (files.containsKey(file)) continue;
      final path = '$work/a${files.length}';
      if (!await _fetchSoon(n, r, path,
          // Sealed in blocks of 16, the last one always padded.
          size: size == 0 ? null : (size ~/ 16 + 1) * 16,
          max: maxBytes - total)) {
        return null;
      }
      total += await File(path).length();
      files[file] = (path, sha);
    }
    final whole = '$work/whole.eml';
    final j = await offThread(_joinOutMail,
        (template, files, n.shared, whole, maxBytes * 3 ~/ 2),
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

  /// Only `mock`, which is for tests, keeps what a mail says: this server
  /// has no business holding the words of real ones.
  void _record(EmailOut out, String how) {
    final mock = how == 'mock';
    sent.add(EmailOut(
        // Nor for whom it is, beyond the domain.
        id: out.id, from: out.from,
        to: mock ? out.to : out.to.substring(out.to.indexOf('@')),
        subject: mock ? out.subject : '',
        text: mock ? out.text : '',
        mime: mock ? out.mime : '',
        size: out.size, atMs: out.atMs, how: how));
    if (sent.length > _maxSent) sent.removeAt(0);
    LogService.instance.add('perf: email out ${out.size}B $how');
  }

  /// To a person of one of these domains: the same path a mail from outside
  /// takes, so they read it as mail from [EmailOut.from].
  /// False when it should be tried again.
  Future<bool> _inside(EmailOut out, String path, String writer) async {
    final local = out.to.substring(0, out.to.indexOf('@')).toUpperCase();
    if (keyFor(local) == null) {
      await _notDelivered(writer, out.from, out.to, 'no such callsign here');
      return true;
    }
    final reply = await _deliver(path, out.from, {out.to: local});
    _record(out, 'inside');
    if (reply.startsWith('250')) return true;
    LogService.instance.add('email: inside delivery refused: $reply');
    if (reply.startsWith('4')) return false;
    await _notDelivered(writer, out.from, out.to, reply);
    return true;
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
        // Public by nature: what each domain puts in its DNS.
        if (dkim != null)
          'dkim': {
            'name': EmailDkimKey.recordName(sendAs ?? domains.first),
            'txt': dkim!.record,
          },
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
      String path, String envelopeFrom, Map<String, String> rcpts,
      {String? vetted}) async {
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
                DateTime.now().millisecondsSinceEpoch, vetted),
            debugLabel: 'email');
      } catch (e) {
        LogService.instance.add('email: could not read a mail: ${e.runtimeType}');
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
      return await _handOn(r, name, size, sw);
    } finally {
      await Directory(work)
          .delete(recursive: true)
          .catchError((_) => Directory(work));
    }
  }

  Future<String> _handOn(
      EmailPrepared r, String name, int size, Stopwatch sw) async {
    for (final out in r.out) {
      for (final w in out.wires) {
        hand(name, w);
      }
    }
    if (!await kept()) return '451 4.3.0 could not keep the mail';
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
      this.name, this.nowMs, this.vetted);
  final String? vetted;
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
    vettedFrom: j.vetted,
  );

class _PolicyDns implements EmailPolicyDns {
  _PolicyDns(this.dns);
  final EmailDns dns;

  @override
  Future<List<String>> txt(String name) => dns.txt(name);

  @override
  Future<List<List<int>>> addresses(String name, {required bool v6}) async => [
        for (final a in await (v6 ? dns.aaaa(name) : dns.a(name))) a.rawAddress
      ];

  @override
  Future<List<String>> mxHosts(String name) async =>
      [for (final (_, h) in await dns.mx(name)) h];
}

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

  /// Raised when TLS starts: lines that came in clear before it are not
  /// commands given inside it (CVE-2011-0411).
  int _epoch = 0;
  Timer? _idle;
  DateTime _last = DateTime.now();

  String? _spool;
  IOSink? _sink;

  /// Lines longer than this are not SMTP (RFC 5321 says 1000 bytes); the
  /// connection is dropped rather than buffered without end.
  static const int _maxLine = 64 * 1024;

  Timer? _whole;

  void start() {
    if (_closed) return;
    _whole = Timer(XprsEmailGateway.session, close);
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
        // A piece at a time, and none while what came is still being worked
        // on ([_done]): a client that pours in lines waits, not this server.
        final data = _sock.read(_maxLine);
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
      final crlf = end > start && all[end - 1] == 13;
      if (crlf) end--;
      final line = Uint8List.sublistView(all, start, end);
      start = i + 1;
      final copy = Uint8List.fromList(line);
      final epoch = _epoch;
      _pending++;
      _chain = _chain.then((_) async {
        try {
          if (epoch == _epoch) await _feed(copy, crlf);
        } finally {
          _done();
        }
      });
    }
    if (_pending > _maxPending) {
      _paused = true;
      _sock.readEventsEnabled = false;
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

  int _pending = 0;
  bool _paused = false;
  static const int _maxPending = 256;

  void _done() {
    _pending--;
    if (!_paused || _pending > 0 || _closed) return;
    _paused = false;
    _sock.readEventsEnabled = true;
  }

  Future<void> _feed(Uint8List line, bool crlf) async {
    if (_closed) return;
    await _session.feed(line, crlf: crlf);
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
      _epoch++;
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
    // Replies nobody reads: a client that does not listen is let go.
    if (_out.length > 2000) return close();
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
    _whole?.cancel();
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
    if (XprsEmailGateway._roles.contains(local.toLowerCase())) {
      for (final o in gw.owners()) {
        final call = recipient(o);
        if (call != null) return call;
      }
      return null;
    }
    final call = local.toUpperCase();
    // A person: an X1, or a callsign an authority issued that a key holds.
    // Not a bot, a station, a machine or a group (X2 to X5).
    if (RegExp(r'^X[2-5]').hasMatch(call)) return null;
    if (!RegExp(r'^[A-Z0-9/]{3,12}$').hasMatch(call)) return null;
    return gw.keyFor(call) == null ? null : call;
  }

  @override
  bool mayAsk() {
    final ok = gw.limits.ask(peer);
    gw._limitsChanged();
    return ok;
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
      final (no, from) = await gw._admit(path, peer, envelopeFrom, rcpts);
      if (no != null) {
        gw.refused++;
        LogService.instance.add('email: refused a mail (${no.substring(0, 9)})');
        return no;
      }
      return await gw._deliver(path, envelopeFrom, rcpts, vetted: from);
    } catch (e) {
      LogService.instance.add('email: a mail could not be taken: ${e.runtimeType}');
      return '451 4.3.0 try again later';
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
    (Uint8List, Map<String, (String, String)>, Uint8List, String, int) job) async {
  final (template, files, shared, whole, limit) = job;
  final plan = emailJoinPlan(template);
  if (plan == null) return null;
  final sink = File(whole).openWrite();
  var ok = true;
  var written = 0;
  try {
    for (final (text, file) in plan) {
      written += text.length;
      if (file != null && files[file] != null) {
        written += await File(files[file]!.$1).length() * 4 ~/ 3;
      }
      if (written > limit) {
        ok = false;
        break;
      }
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
