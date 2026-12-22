/// Checking the signature of a domain on a mail that arrived (DKIM, RFC
/// 6376, rsa-sha256), and the header block it is about. Read from the spool
/// in pieces, on a worker: hashing a mail and an RSA check are no work for
/// the isolate that serves.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:pointycastle/export.dart';

import '../../../util/digest_sink.dart';
import 'email_address.dart';
import 'email_dns_io.dart';
import 'email_policy.dart' show emailOrgDomain;

const int _maxHead = 256 * 1024;

final RegExp _field = RegExp(r'^[!-9;-~]+[ \t]*:');

/// The header fields of the mail at [path], raw (folds kept, no final line
/// break), and where its body starts. Null when it has no end of headers,
/// or a line there that is no field and no fold: two readers of such a
/// block can each find their own `From:`, so nobody reads it.
Future<(List<String>, int)?> emailHeadOf(String path) async {
  final f = await File(path).open();
  final Uint8List b;
  try {
    b = await f.read(_maxHead);
  } finally {
    await f.close();
  }
  final t = latin1.decode(b);
  final end = t.indexOf('\r\n\r\n');
  if (end < 0) return null;
  final fields = <String>[];
  for (final l in t.substring(0, end).split('\r\n')) {
    if ((l.startsWith(' ') || l.startsWith('\t')) && fields.isNotEmpty) {
      fields.last += '\r\n$l';
    } else if (_field.hasMatch(l) && !l.contains('\r') && !l.contains('\n')) {
      fields.add(l);
    } else {
      return null;
    }
  }
  return (fields, end + 4);
}

String _nameOf(String field) {
  final c = field.indexOf(':');
  return c < 0 ? '' : field.substring(0, c).trim().toLowerCase();
}

/// The one address in `From:`; null when there is no such header, more than
/// one, or none XPRS can carry. Two would let a reader and a check each see
/// their own.
Future<String?> emailFromOf(String path) async {
  final h = await emailHeadOf(path);
  if (h == null) return null;
  final from = [
    for (final f in h.$1)
      if (_nameOf(f) == 'from') f
  ];
  if (from.length != 1) return null;
  return xprsEmailFromHeader(
      from.single.substring(from.single.indexOf(':') + 1).trim());
}

Map<String, String> _tags(String v) {
  final out = <String, String>{};
  for (final p in v.split(';')) {
    final eq = p.indexOf('=');
    if (eq <= 0) continue;
    out[p.substring(0, eq).trim()] =
        p.substring(eq + 1).replaceAll(RegExp(r'\s+'), '');
  }
  return out;
}

/// `relaxed` for one field (RFC 6376 3.4.2), without the line break.
String emailRelaxed(String f) {
  final c = f.indexOf(':');
  final value = f
      .substring(c + 1)
      .replaceAll('\r\n', '')
      .replaceAll(RegExp(r'[ \t]+'), ' ')
      .trim();
  return '${f.substring(0, c).trim().toLowerCase()}:$value';
}

/// Whether a signature of a domain under `org` on the mail at `path`
/// checks. Throws [EmailDnsUnavailable] when a key could not be asked for.
Future<bool> emailDkimPasses((String, String, EmailDns) job) async {
  final (path, org, dns) = job;
  final h = await emailHeadOf(path);
  if (h == null) return false;
  final (fields, bodyAt) = h;
  var tried = 0;
  for (var i = 0; i < fields.length; i++) {
    if (_nameOf(fields[i]) != 'dkim-signature') continue;
    final t = _tags(fields[i].substring(fields[i].indexOf(':') + 1));
    final d = (t['d'] ?? '').toLowerCase();
    if (d.isEmpty || emailOrgDomain(d) != org) continue;
    if (++tried > 4) return false;
    if (t['v'] != '1' || (t['a'] ?? '').toLowerCase() != 'rsa-sha256') continue;
    // `l=` signs only the start of the body: anything can follow it.
    if (t.containsKey('l') || (t['s'] ?? '').isEmpty) continue;
    final until = int.tryParse(t['x'] ?? '');
    if (until != null &&
        until * 1000 < DateTime.now().millisecondsSinceEpoch) {
      continue;
    }
    final names = (t['h'] ?? '').toLowerCase().split(':');
    if (!names.contains('from')) continue;
    final canon = (t['c'] ?? 'simple/simple').toLowerCase().split('/');
    final body = await emailBodyHash(path, bodyAt,
        relaxed: canon.length > 1 && canon[1] == 'relaxed');
    if (base64.encode(body) != t['bh']) continue;
    final key = await _key(dns, '${t['s']}._domainkey.$d');
    if (key == null) continue;
    if (_signed(fields, i, names, canon[0] == 'relaxed', t['b'] ?? '', key)) {
      return true;
    }
  }
  return false;
}

bool _signed(List<String> fields, int sig, List<String> names, bool relaxed,
    String b, RSAPublicKey key) {
  String canon(String f) => relaxed ? emailRelaxed(f) : f;
  final out = StringBuffer();
  final used = <int>{sig};
  for (final n in names) {
    for (var i = fields.length - 1; i >= 0; i--) {
      if (_nameOf(fields[i]) != n || !used.add(i)) continue;
      out.write('${canon(fields[i])}\r\n');
      break;
    }
  }
  // The signature itself, with its own value left out.
  out.write(canon(fields[sig].replaceFirstMapped(
      RegExp(r'([;:]\s*b\s*=)[^;]*'), (m) => m.group(1)!)));
  try {
    final v = RSASigner(SHA256Digest(), '0609608648016503040201')
      ..init(false, PublicKeyParameter<RSAPublicKey>(key));
    return v.verifySignature(Uint8List.fromList(latin1.encode(out.toString())),
        RSASignature(base64.decode(base64.normalize(b))));
  } catch (_) {
    return false;
  }
}

Future<RSAPublicKey?> _key(EmailDns dns, String name) async {
  for (final r in await dns.txt(name)) {
    final t = _tags(r);
    final p = t['p'] ?? '';
    if (p.isEmpty || (t['k'] ?? 'rsa').toLowerCase() != 'rsa') continue;
    try {
      final (n, e) = _spki(base64.decode(base64.normalize(p)));
      // 1024 is the least still in use; a shorter key proves nothing.
      if (n.bitLength >= 1024 && n.bitLength <= 8192) return RSAPublicKey(n, e);
    } catch (_) {}
  }
  return null;
}

/// Modulus and exponent of a SubjectPublicKeyInfo or a bare RSAPublicKey.
(BigInt, BigInt) _spki(Uint8List der) {
  (int, int, int) at(int i) {
    var len = der[i + 1], head = 2;
    if (len & 0x80 != 0) {
      final n = len & 0x7f;
      len = 0;
      for (var k = 0; k < n; k++) {
        len = (len << 8) | der[i + 2 + k];
      }
      head += n;
    }
    return (der[i], i + head, len); // tag, content, length
  }

  BigInt integer(int from, int len) {
    var v = BigInt.zero;
    for (final b in der.sublist(from, from + len)) {
      v = (v << 8) | BigInt.from(b);
    }
    return v;
  }

  var (tag, c, _) = at(0);
  if (tag != 0x30) throw const FormatException('key');
  if (der[c] == 0x30) {
    final (_, ac, al) = at(c); // the algorithm
    final (bt, bc, _) = at(ac + al); // the bit string
    if (bt != 0x03) throw const FormatException('key');
    (tag, c, _) = at(bc + 1);
  }
  final (_, nc, nl) = at(c);
  final (_, ec, el) = at(nc + nl);
  return (integer(nc, nl), integer(ec, el));
}

/// SHA-256 of the body from [start], as signed: `simple` or `relaxed`
/// (RFC 6376 3.4.3, 3.4.4).
Future<List<int>> emailBodyHash(String path, int start,
    {required bool relaxed}) async {
  final digest = DigestSink();
  final hash = crypto.sha256.startChunkedConversion(digest);
  var empties = 0, any = false;
  void line(List<int> l) {
    var v = l;
    if (relaxed) {
      final r = <int>[];
      var gap = false;
      for (final c in l) {
        if (c == 32 || c == 9) {
          gap = true;
          continue;
        }
        if (gap) r.add(32);
        gap = false;
        r.add(c);
      }
      v = r;
    }
    if (v.isEmpty) {
      empties++;
      return;
    }
    for (; empties > 0; empties--) {
      hash.add(const [13, 10]);
    }
    hash.add([...v, 13, 10]);
    any = true;
  }

  final buf = <int>[];
  await for (final chunk in File(path).openRead(start)) {
    for (final c in chunk) {
      if (c != 10) {
        buf.add(c);
        continue;
      }
      if (buf.isNotEmpty && buf.last == 13) buf.removeLast();
      line(buf);
      buf.clear();
    }
  }
  if (buf.isNotEmpty) line(buf);
  if (!any && !relaxed) hash.add(const [13, 10]);
  hash.close();
  return digest.value!.bytes;
}
