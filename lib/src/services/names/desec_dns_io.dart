/*
 * NamesDns over deSEC's API (https://desec.readthedocs.io/): one bulk PUT
 * per change sets a label's A and AAAA RRsets exactly (an empty record list
 * deletes one). The token is held only here and never logged. A 429 becomes
 * NamesDnsBusy, which the keeper turns into "DNS pending" and retries from
 * its sweep.
 */
import 'dart:convert';
import 'dart:io';

import '../station/email/email_dns_io.dart';
import 'names_keeper.dart';

class DesecDns implements NamesDns {
  DesecDns({
    required this.zone,
    required String token,
    this.api = 'https://desec.io/api/v1',
    this.ttl = 900,
    this.nameServers = const ['ns1.desec.io', 'ns2.desec.org'],
    this.dnsPort = 53,
    HttpClient? client,
  })  : _token = token,
        _client = client ?? HttpClient();

  final String zone;
  final String api;

  /// deSEC's minimum for this zone is 900.
  final int ttl;

  /// The public name servers of the zone, asked directly by [shown].
  final List<String> nameServers;
  final int dnsPort;
  final String _token;
  final HttpClient _client;

  Uri get _rrsets => Uri.parse('$api/domains/$zone/rrsets/');

  @override
  Future<void> set(String label, {String? v4, String? v6}) => _put([
        {
          'subname': label,
          'type': 'A',
          'ttl': ttl,
          'records': [if (v4 != null) v4],
        },
        {
          'subname': label,
          'type': 'AAAA',
          'ttl': ttl,
          'records': [if (v6 != null) v6],
        },
      ]);

  /// Sets the TXT record of [label] to [text], in the 255-byte strings DNS
  /// carries it in; not written again when it is there already.
  Future<void> setTxt(String label, String text) async {
    final parts = [
      for (var i = 0; i < text.length; i += 255)
        '"${text.substring(i, i + 255 > text.length ? text.length : i + 255)}"'
    ].join(' ');
    await _setOne(label, 'TXT', parts);
  }

  /// Mail for [label] is taken by [host] (a whole name, no dot at its end).
  Future<void> setMx(String label, String host) =>
      _setOne(label, 'MX', '10 $host.');

  Future<void> _setOne(String label, String type, String record) async {
    final have =
        await _get(Uri.parse('$api/domains/$zone/rrsets/$label/$type/'));
    final now = have?['records'];
    if (now is List && now.length == 1 && now.single == record) return;
    await _put([
      {
        'subname': label,
        'type': type,
        'ttl': ttl < 3600 && type == 'MX' ? 3600 : ttl,
        'records': [record],
      }
    ]);
  }

  @override
  Future<List<(String?, String?)>> shown(String label) async {
    final out = <(String?, String?)>[];
    for (final ns in nameServers) {
      try {
        final at = await InternetAddress.lookup(ns);
        // IPv4 and IPv6 alike: one of them may be down here.
        final ask = EmailDns(servers: [for (final a in at) a.address], port: dnsPort);
        final v4 = await ask.a('$label.$zone'), v6 = await ask.aaaa('$label.$zone');
        out.add((v4.firstOrNull?.address, v6.firstOrNull?.address));
      } on SocketException {
        // The name of the server cannot be looked up: no answer.
      } on EmailDnsUnavailable {
        // This server says nothing now.
      }
    }
    return out;
  }

  @override
  Future<void> remove(String label) => set(label);

  @override
  Future<void> ensureCaa() async {
    final have = await _get(Uri.parse('$api/domains/$zone/rrsets/@/CAA/'));
    if (have != null) return;
    await _put([
      {
        'subname': '',
        'type': 'CAA',
        'ttl': 3600,
        'records': ['0 issue "letsencrypt.org"'],
      }
    ]);
  }

  /// The RRset as JSON, or null when there is none (404).
  Future<Map<String, dynamic>?> _get(Uri u) async {
    final req = await _client.getUrl(u).timeout(const Duration(seconds: 30));
    req.headers.set(HttpHeaders.authorizationHeader, 'Token $_token');
    final res = await req.close().timeout(const Duration(seconds: 30));
    final text = await utf8.decodeStream(res);
    if (res.statusCode == 404) return null;
    if (res.statusCode == 429) throw const NamesDnsBusy();
    if (res.statusCode != 200) throw _fail(u, res.statusCode, text);
    return jsonDecode(text) as Map<String, dynamic>;
  }

  Future<void> _put(List<Map<String, Object?>> rrsets) async {
    final req = await _client.putUrl(_rrsets).timeout(const Duration(seconds: 30));
    req.headers.set(HttpHeaders.authorizationHeader, 'Token $_token');
    req.headers.contentType = ContentType.json;
    req.write(jsonEncode(rrsets));
    final res = await req.close().timeout(const Duration(seconds: 30));
    final text = await utf8.decodeStream(res);
    if (res.statusCode == 429) throw const NamesDnsBusy();
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw _fail(_rrsets, res.statusCode, text);
    }
  }

  /// The error without the token, which deSEC never echoes but the request
  /// headers would.
  static Exception _fail(Uri u, int status, String body) => Exception(
      'deSEC ${u.path} answered $status: ${body.length > 200 ? body.substring(0, 200) : body}');

  void close() => _client.close(force: true);
}
