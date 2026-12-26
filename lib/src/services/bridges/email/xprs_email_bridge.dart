/*
 * XprsEmailBridge — this person on e-mail (app/docs/plan-email.md).
 *
 * E-mail is another network XPRS bridges to, like Telegram, but nobody runs
 * it on their own device: a station with a domain does (an e-mail gateway,
 * station/email/). This keeps the person's side of it:
 *
 *  - on or off, and on its own: receiving and sending;
 *  - the domain their address is at (`x1abcd@xprs.chat`) and the archive
 *    that is that domain's gateway (`X3N5K5`).
 *
 * And it says what the domain says of itself: whether it answered, whether
 * it receives, whether it sends, and the gateway key. The domain answers
 * `https://<domain>/api/email` (the server's admin API); the key is taken
 * only when the gateway callsign derives from it, so a domain cannot name
 * one archive and seal to another.
 *
 * Asked when a page opens, when the domain changes and when an internet
 * uplink comes up, never on a clock (architecture.md 3, "Change arrives as
 * an event"). Told, not asked: a screen redraws on [revision].
 *
 * The rest is the core's ordinary mail path: a message to an address is
 * sealed to [gatewayKey] with `relay:` naming the gateway (XprsSend), the
 * gateway is the address's mailbox (XprsMailbox.holdersOf), and a mail from
 * an address opens with the key of the gateway that sealed it
 * ([XprsEmailBridge.gatewayFor], MeshCourier).
 */

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:reticulum/reticulum.dart';

import '../../../platform/key_value_store.dart';
import '../../../util/observable.dart';
import '../../preferences_service.dart';
import '../../reticulum/rns_service.dart';
import '../../xprs/xprs_body.dart';
import '../../xprs/xprs_catchup.dart';
import '../../xprs/xprs_packet.dart';
import '../../xprs/xprs_vocab.dart' show xprsVia;
import '../../xprs/xprs_self.dart';
import 'xprs_email_sender.dart';

/// What the domain says of itself, as last asked.
class EmailDomainStatus {
  const EmailDomainStatus({
    this.checkedMs = 0,
    this.reachable = false,
    this.receives = false,
    this.sends = '',
    this.gateway = '',
    this.gatewayKey = '',
    this.error = '',
  });

  final int checkedMs;

  /// The domain answered.
  final bool reachable;

  /// It takes mail for its addresses.
  final bool receives;

  /// `on` (it sends), `mock` (it records what it would send, for tests),
  /// `off` or empty (it does not).
  final String sends;
  final String gateway;
  final String gatewayKey;
  final String error;

  bool get sendsAtAll => sends == 'on' || sends == 'mock';

  Map<String, Object?> toJson() => {
        'checked': checkedMs,
        'reachable': reachable,
        'receives': receives,
        'sends': sends,
        if (gateway.isNotEmpty) 'gateway': gateway,
        if (gatewayKey.isNotEmpty) 'gateway_key': gatewayKey,
        if (error.isNotEmpty) 'error': error,
      };

  static EmailDomainStatus fromJson(Map m) => EmailDomainStatus(
        checkedMs: m['checked'] is int ? m['checked'] as int : 0,
        reachable: m['reachable'] == true,
        receives: m['receives'] == true,
        sends: '${m['sends'] ?? ''}',
        gateway: '${m['gateway'] ?? ''}',
        gatewayKey: '${m['gateway_key'] ?? ''}',
        error: '${m['error'] ?? ''}',
      );
}

/// The e-mail of one person: who they are, their address, and the gateway
/// that takes and writes their mail. The person this device belongs to has
/// one ([XprsEmailBridge.own]), and so has everybody logged in on it
/// ([XprsEmailBridge.accountOf]).
class XprsEmailAccount {
  const XprsEmailAccount({
    required this.self,
    required this.scalar,
    required this.address,
    required this.domain,
    required this.gateway,
    required this.gatewayKey,
    required this.sendsOut,
  });

  /// Their callsign and their private key.
  final String self;
  final BigInt scalar;
  final String address;
  final String domain;
  final String gateway;
  final String? gatewayKey;

  /// The gateway writes to other domains than its own.
  final bool sendsOut;

  bool get maySend => gateway.isNotEmpty && gatewayKey != null && address.isNotEmpty;

  /// Mail to [to] may go out: the gateway sends out, or [to] is at its domain.
  bool maySendTo(String to) {
    final at = to.lastIndexOf('@');
    return maySend &&
        (sendsOut || (at > 0 && to.substring(at + 1).toLowerCase() == domain));
  }
}

class XprsEmailBridge {
  XprsEmailBridge({this.fetch, this.selfCallsign, this.store, int Function()? nowMs})
      : _nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  static final XprsEmailBridge instance = XprsEmailBridge();

  /// The first domain anybody is offered.
  static const String defaultDomain = 'xprs.chat';
  static const String defaultGateway = 'X3N5K5';

  /// GET a URL's body, or null. Injectable for tests.
  Future<String?> Function(Uri url)? fetch;

  /// The person's callsign, for their address; the default is the profile.
  String Function()? selfCallsign;

  /// Where the settings are kept; the default is the preferences store.
  KeyValueStore? store;

  final int Function() _nowMs;

  final Observable<int> revision = Observable<int>(0);

  bool enabled = true;
  bool receive = true;
  bool send = true;
  String domain = defaultDomain;
  String gateway = defaultGateway;

  /// The gateway was chosen by the person, not taken from the domain.
  bool gatewayChosen = false;
  EmailDomainStatus status = const EmailDomainStatus();
  Future<void>? _checking;
  bool _started = false;
  bool _loaded = false;
  StreamSubscription<void>? _ups;

  static const String _key = 'bridges.email';

  void start() {
    if (_started) return;
    _started = true;
    _load();
    _ups = RnsService.instance.uplinkUps.listen((_) {
      if (enabled && !status.reachable) unawaited(check());
      if (mayReceive) XprsCatchup.instance.askMail();
      // Mails the gateway has not confirmed go to it again.
      unawaited(XprsEmailSender.instance.resend());
    });
    if (enabled) unawaited(check());
    XprsEmailSender.instance.start();
  }

  void stop() {
    unawaited(_ups?.cancel());
    _ups = null;
    _started = false;
  }

  KeyValueStore? get _kv => store ?? PreferencesService.instanceSync?.store;

  void _load() {
    if (_loaded) return;
    final kv = _kv;
    if (kv == null) return;
    _loaded = true;
    final raw = kv.getString(_key);
    if (raw == null || raw.isEmpty) return;
    try {
      final m = jsonDecode(raw) as Map;
      enabled = m['enabled'] != false;
      receive = m['receive'] != false;
      send = m['send'] != false;
      domain = _domainOf('${m['domain'] ?? ''}') ?? defaultDomain;
      gateway = _callOf('${m['gateway'] ?? ''}') ?? defaultGateway;
      gatewayChosen = m['gateway_chosen'] == true;
      if (m['status'] is Map) {
        status = EmailDomainStatus.fromJson(m['status'] as Map);
      }
    } catch (_) {}
  }

  void _save() {
    _bump();
    final kv = _kv;
    if (kv == null) return;
    unawaited(Future(() => kv.setString(
        _key,
        jsonEncode({
          'enabled': enabled,
          'receive': receive,
          'send': send,
          'domain': domain,
          'gateway': gateway,
          'gateway_chosen': gatewayChosen,
          'status': status.toJson(),
        }))));
  }

  void _bump() => revision.value++;

  String get _self {
    final c = selfCallsign?.call() ?? _profileCallsign();
    return NostrCrypto.bareCallsign(c);
  }

  static String _profileCallsign() {
    try {
      return XprsSelf.instance.active();
    } catch (_) {
      return '';
    }
  }

  /// The person address on e-mail, `x1abcd@xprs.chat`, or empty.
  String get address {
    final c = _self;
    return c.isEmpty ? '' : '${c.toLowerCase()}@$domain';
  }

  /// The e-mail gateway [archive] says it is in its `/api/services`; null when
  /// it is none, or names a key that is not its own.
  static ({String domain, String gateway, String key, bool sends})? gatewayIn(
      String archive, Map<String, dynamic>? services) {
    final m = services?['email'];
    if (m is! Map) return null;
    final domain = _domainOf('${m['domain'] ?? ''}');
    final gateway = _callOf('${m['gateway'] ?? ''}');
    final key = '${m['key'] ?? ''}'.toLowerCase();
    if (domain == null || gateway != archive.toUpperCase() || key.length != 64 ||
        !_derives(gateway!, key)) {
      return null;
    }
    return (domain: domain, gateway: gateway, key: key, sends: m['sends'] == true);
  }

  /// This station is an e-mail gateway itself: what it says of itself, with
  /// nobody to ask. Set by the gateway while it runs.
  static ({String domain, String gateway, String key, bool sends})? Function()? here;

  /// The e-mail of [call], somebody logged in on this station with [scalar]:
  /// an address at this station when it is a gateway, else at the domain this
  /// station knows.
  ///
  /// [at]: what an archive of theirs that is an e-mail gateway said of itself
  /// ([gatewayIn]); it is theirs, so it comes before this station.
  XprsEmailAccount accountOf(String call, BigInt scalar,
      {({String domain, String gateway, String key, bool sends})? at}) {
    final h = at ?? here?.call();
    final d = h?.domain ?? domain;
    return XprsEmailAccount(
        self: call,
        scalar: scalar,
        address: '${NostrCrypto.bareCallsign(call).toLowerCase()}@$d',
        domain: d,
        gateway: h?.gateway ?? gateway,
        gatewayKey: h?.key ?? gatewayKey,
        sendsOut: h?.sends ?? status.sendsAtAll);
  }

  /// Mail may go out: on, sending on, a gateway, and its key.
  bool get maySend => enabled && send && gateway.isNotEmpty && gatewayKey != null;

  /// Mail to [address] may go out: [maySend], and the gateway either sends
  /// mail out (what the domain last said) or [address] is at its own
  /// domain, which it delivers inside XPRS. A mail the gateway would drop
  /// is not written.
  bool maySendTo(String address) {
    if (!maySend) return false;
    final at = address.lastIndexOf('@');
    final inside = at > 0 && address.substring(at + 1).toLowerCase() == domain;
    return inside || status.sendsAtAll;
  }

  /// Mail from an address reaches this person.
  bool get mayReceive => enabled && receive;

  /// The key mail to an address is sealed to: what the domain named, when it
  /// named the gateway in use, else what this station knows of the gateway.
  String? get gatewayKey {
    if (status.gateway == gateway && status.gatewayKey.isNotEmpty) {
      return status.gatewayKey;
    }
    return keyOf(gateway);
  }

  /// The key of a gateway named in `via:`; the domain answer first.
  String? keyOf(String call) {
    final c = call.trim().toUpperCase();
    if (c.isEmpty) return null;
    final h = here?.call();
    if (h != null && h.gateway == c) return h.key;
    if (status.gateway == c && status.gatewayKey.isNotEmpty) {
      return status.gatewayKey;
    }
    try {
      return RnsService.instance.pubkeyForCallsign(c);
    } catch (_) {
      return null;
    }
  }

  /// The gateway that sealed the mail [p], by the one thing it cannot be
  /// wrong about: its key opens it.
  ///
  /// It was taken to be the first station of `via:`. But `via:` is outside
  /// the signature and every station on the way writes in it, and an archive
  /// that kept a mail hands it on under its own name alone: a mail that had
  /// waited at X3K9Y4 was tried with the key of X3K9Y4, stayed sealed, and
  /// neither it nor the good copy beside it could be opened (TANK2,
  /// 2026-12-23). So the gateway of this person's domain is tried first,
  /// then the stations of `via:`. When none opens it, what `via:` says.
  String gatewayFor(XprsPacket p, {BigInt? ownKey}) {
    final via = xprsVia(p);
    final known = <String>{
      ?here?.call()?.gateway,
      if (gateway.isNotEmpty) gateway.toUpperCase(),
      ...via.take(4),
    };
    if (p.has('x')) {
      for (final c in known) {
        final key = keyOf(c);
        if (key != null &&
            xprsReadBody(p, ownKey: ownKey, senderKeyHex: key).readable) {
          return c;
        }
      }
    }
    return via.firstOrNull ?? '';
  }

  Map<String, Object?> state() => {
        'enabled': enabled,
        'receive': receive,
        'send': send,
        'domain': domain,
        'gateway': gateway,
        'gateway_chosen': gatewayChosen,
        'address': address,
        'may_send': maySend,
        'checking': _checking != null,
        'status': status.toJson(),
      };

  /// One act, as a page or the admin API sends it. Null when done, else why.
  Future<String?> act(Map<String, dynamic> b) async {
    _load();
    switch (b['action']) {
      case 'email.enable':
        enabled = b['on'] == true;
        _save();
        if (enabled) unawaited(check());
        return null;
      case 'email.receive':
        receive = b['on'] == true;
        _save();
        return null;
      case 'email.send':
        send = b['on'] == true;
        _save();
        return null;
      case 'email.domain':
        final d = _domainOf('${b['domain'] ?? ''}');
        if (d == null) return 'not a domain name';
        if (d != domain) {
          domain = d;
          status = const EmailDomainStatus();
          if (!gatewayChosen) gateway = '';
          _save();
        }
        unawaited(check());
        return null;
      case 'email.gateway':
        final raw = '${b['gateway'] ?? ''}'.trim();
        if (raw.isEmpty) {
          // Back to what the domain names.
          gatewayChosen = false;
          if (status.gateway.isNotEmpty) gateway = status.gateway;
          _save();
          return null;
        }
        final c = _callOf(raw);
        if (c == null || !c.startsWith('X3')) return 'not an archive callsign';
        gateway = c;
        gatewayChosen = true;
        _save();
        return null;
      case 'email.check':
        await check();
        return status.reachable ? null : status.error;
    }
    return 'unknown act';
  }

  /// Ask the domain what it does. One ask at a time.
  Future<void> check() {
    _load();
    final running = _checking;
    if (running != null) return running;
    final f = _checking = _check();
    _bump();
    return f.whenComplete(() {
      _checking = null;
      _bump();
    });
  }

  Future<void> _check() async {
    final d = domain;
    final now = _nowMs();
    String? body;
    String error = '';
    try {
      body = await (fetch ?? _get)(Uri.https(d, '/api/email'));
      if (body == null) error = 'no answer';
    } catch (e) {
      error = 'no answer';
    }
    if (d != domain) return; // changed while asking
    if (body == null) {
      // No answer (offline, say) does not undo what the domain said last:
      // a mail written now still goes when the gateway is back.
      status = EmailDomainStatus(
          checkedMs: now,
          error: error,
          receives: status.receives,
          sends: status.sends,
          gateway: status.gateway,
          gatewayKey: status.gatewayKey);
      _save();
      return;
    }
    try {
      final m = jsonDecode(body) as Map;
      final domains = [for (final x in (m['domains'] as List? ?? const [])) '$x'.toLowerCase()];
      final gw = _callOf('${m['gateway'] ?? ''}') ?? '';
      final key = '${m['gateway_key'] ?? ''}'.toLowerCase();
      final keyOk = gw.isNotEmpty && key.length == 64 && _derives(gw, key);
      status = EmailDomainStatus(
        checkedMs: now,
        reachable: true,
        receives: domains.contains(d) && m['receive'] == true,
        sends: domains.contains(d) ? '${m['send'] ?? 'off'}' : 'off',
        gateway: gw,
        gatewayKey: keyOk ? key : '',
        error: !domains.contains(d)
            ? 'the server there does not take mail for $d'
            : (gw.isNotEmpty && !keyOk ? 'the gateway key does not match' : ''),
      );
      if (!gatewayChosen && gw.isNotEmpty) gateway = gw;
    } catch (_) {
      status = EmailDomainStatus(checkedMs: now, error: 'not an e-mail gateway');
    }
    _save();
  }

  static Future<String?> _get(Uri url) async {
    final r = await http.get(url).timeout(const Duration(seconds: 15));
    return r.statusCode == 200 ? r.body : null;
  }

  /// A gateway callsign is the first characters of its key (XPRS.md 3).
  static bool _derives(String call, String keyHex) {
    try {
      final c = call.toUpperCase();
      if (c.length < 4) return false;
      final npub = NostrCrypto.encodeNpub(keyHex);
      return npub.substring(5, 5 + c.length - 2).toUpperCase() == c.substring(2);
    } catch (_) {
      return false;
    }
  }

  static String? _domainOf(String v) {
    final d = v.trim().toLowerCase();
    final ok = RegExp(r'^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$')
        .hasMatch(d);
    return ok ? d : null;
  }

  static String? _callOf(String v) {
    final c = v.trim().toUpperCase();
    return RegExp(r'^X[0-9][A-Z0-9]{2,12}$').hasMatch(c) ? c : null;
  }
}
