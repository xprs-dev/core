/// Whether a mail from outside may say it is from who it says (SPF, RFC
/// 7208; DMARC, RFC 7489). XPRS shows the address in `From:` as the writer,
/// so a forged one is refused at the door rather than shown.
///
/// Pure: the DNS answers and the DKIM verdict are handed in.
library;

/// The DNS answers asked for. A name that does not exist is an empty list;
/// no answer at all is thrown.
abstract class EmailPolicyDns {
  Future<List<String>> txt(String name);

  /// The addresses of [name], raw bytes (4 or 16).
  Future<List<List<int>>> addresses(String name, {required bool v6});
  Future<List<String>> mxHosts(String name);
}

enum SpfResult { pass, fail, softfail, neutral, none, error }

/// SPF for a mail from [domain] sent by [ip] (raw bytes).
Future<SpfResult> emailSpf(EmailPolicyDns dns, String domain, List<int> ip) {
  var lookups = 0;

  Future<SpfResult> check(String d) async {
    final records = [
      for (final t in await dns.txt(d))
        if (t.toLowerCase() == 'v=spf1' || t.toLowerCase().startsWith('v=spf1 ')) t
    ];
    if (records.isEmpty) return SpfResult.none;
    if (records.length > 1) return SpfResult.error;
    String? redirect;
    for (var term in records.single.split(RegExp(r'\s+')).skip(1)) {
      if (term.isEmpty) continue;
      if (term.contains('%')) return SpfResult.neutral; // macros: no verdict
      if (term.toLowerCase().startsWith('redirect=')) {
        redirect = term.substring(9);
        continue;
      }
      if (RegExp(r'^[a-zA-Z][\w.-]*=').hasMatch(term)) continue;
      final sign = '+-~?'.contains(term[0]) ? term[0] : '+';
      if ('+-~?'.contains(term[0])) term = term.substring(1);
      final m = RegExp(r'^([a-zA-Z0-9]+)(?::([^/]*(?:/[^/]*)*?))?((?:/\d+)?(?://\d+)?)$')
          .firstMatch(term);
      if (m == null) return SpfResult.error;
      final kind = m.group(1)!.toLowerCase();
      final arg = m.group(2) ?? '';
      final name = arg.isEmpty ? d : arg;
      if (const {'include', 'a', 'mx', 'exists', 'ptr'}.contains(kind) &&
          ++lookups > 10) {
        return SpfResult.error;
      }
      var hit = false;
      switch (kind) {
        case 'all':
          hit = true;
        case 'ip4' || 'ip6':
          final net = _parse(arg);
          if (net == null) return SpfResult.error;
          final bits = int.tryParse(m.group(3)!.replaceAll('/', '')) ??
              net.length * 8;
          hit = _inNet(ip, net, bits);
        case 'a':
          hit = await _any(dns, name, ip, m.group(3)!);
        case 'mx':
          for (final h in (await dns.mxHosts(name)).take(10)) {
            if (await _any(dns, h, ip, m.group(3)!)) hit = true;
          }
        case 'include':
          final r = await check(arg);
          if (r == SpfResult.error || r == SpfResult.none) {
            return SpfResult.error;
          }
          hit = r == SpfResult.pass;
        case 'exists':
          hit = (await dns.addresses(name, v6: false)).isNotEmpty;
        case 'ptr':
          break; // not to be used (RFC 7208 5.5); never matches here
        default:
          return SpfResult.error;
      }
      if (hit) {
        return switch (sign) {
          '-' => SpfResult.fail,
          '~' => SpfResult.softfail,
          '?' => SpfResult.neutral,
          _ => SpfResult.pass,
        };
      }
    }
    if (redirect != null) {
      if (++lookups > 10) return SpfResult.error;
      final r = await check(redirect);
      return r == SpfResult.none ? SpfResult.error : r;
    }
    return SpfResult.neutral;
  }

  return check(domain);
}

Future<bool> _any(
    EmailPolicyDns dns, String name, List<int> ip, String cidr) async {
  final v6 = ip.length == 16;
  final m = RegExp(r'^(?:/(\d+))?(?://(\d+))?$').firstMatch(cidr);
  final bits = int.tryParse((v6 ? m?.group(2) : m?.group(1)) ?? '') ??
      ip.length * 8;
  for (final a in await dns.addresses(name, v6: v6)) {
    if (_inNet(ip, a, bits)) return true;
  }
  return false;
}

bool _inNet(List<int> ip, List<int> net, int bits) {
  if (ip.length != net.length || bits > ip.length * 8) return false;
  for (var i = 0; i < bits; i++) {
    final mask = 0x80 >> (i % 8);
    if ((ip[i ~/ 8] & mask) != (net[i ~/ 8] & mask)) return false;
  }
  return true;
}

List<int>? _parse(String s) {
  try {
    return s.contains(':') ? Uri.parseIPv6Address(s) : Uri.parseIPv4Address(s);
  } catch (_) {
    return null;
  }
}

/// The domain a person registers, near enough: the last two labels, three
/// under the common two-part endings (`co.uk`). Too short a guess only
/// makes alignment looser between names of one ending listed here not.
String emailOrgDomain(String domain) {
  final l = domain.toLowerCase().split('.');
  if (l.length <= 2) return l.join('.');
  final two = (const {
            'co', 'com', 'org', 'net', 'gov', 'ac', 'edu', 'gob', 'gv', //
            'me', 'ltd', 'plc', 'sch', 'or', 'ne', 'go', 'nom', 'id',
          }.contains(l[l.length - 2]) &&
          l.last.length == 2) ||
      // Names anybody gets a name under.
      const {
        'eu.org', 'github.io', 'pages.dev', 'workers.dev', 'netlify.app', //
        'vercel.app', 'herokuapp.com', 'web.app', 'firebaseapp.com',
        'duckdns.org', 'blogspot.com', 'xprs.dev',
      }.contains('${l[l.length - 2]}.${l.last}');
  return l.sublist(l.length - (two ? 3 : 2)).join('.');
}

/// What the domain of [from] asks for mail that is not proven its own:
/// `reject`, `quarantine`, `none`, or empty when it says nothing.
Future<String> emailDmarcPolicy(EmailPolicyDns dns, String domain) async {
  final org = emailOrgDomain(domain);
  for (final d in {domain, org}) {
    for (final t in await dns.txt('_dmarc.$d')) {
      final tags = <String, String>{};
      for (final part in t.split(';')) {
        final eq = part.indexOf('=');
        if (eq > 0) {
          tags[part.substring(0, eq).trim().toLowerCase()] =
              part.substring(eq + 1).trim().toLowerCase();
        }
      }
      if (tags['v'] != 'dmarc1') continue;
      return (d != domain ? tags['sp'] : null) ?? tags['p'] ?? '';
    }
  }
  return '';
}

/// The reply that refuses the mail, or null when it may come in.
///
/// [envelope] is the domain in MAIL FROM (empty for a bounce), [from] the
/// domain in `From:`. [dkim] is asked only when it decides: whether a
/// signature of [from] own organisation checks.
Future<String?> emailMayClaim(EmailPolicyDns dns,
    {required List<int> ip,
    required String envelope,
    required String from,
    required Future<bool> Function(String org) dkim}) async {
  final org = emailOrgDomain(from);
  final spf = envelope.isEmpty
      ? SpfResult.none
      : await emailSpf(dns, envelope, ip);
  if (spf == SpfResult.pass && emailOrgDomain(envelope) == org) return null;
  final policy = await emailDmarcPolicy(dns, from);
  final strict = policy == 'reject' || policy == 'quarantine';
  if (!strict && spf != SpfResult.fail) return null;
  if (await dkim(org)) return null;
  return strict
      ? '550 5.7.26 $from does not vouch for this message'
      : '550 5.7.23 $envelope does not let this server send for it';
}
