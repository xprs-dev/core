/// The signature this gateway puts on mail that leaves (DKIM, RFC 6376,
/// rsa-sha256, relaxed/relaxed): its key, the DNS record that publishes it,
/// and the header.
///
/// Without a signature a mail from a home connection reads as spam to most
/// providers, whatever SPF says. The predecessor of this server signed, and
/// its mail was taken from the very same line.
///
/// The key is made once and kept beside the spool. Making it and signing are
/// work for a worker, once and once per mail.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:pointycastle/export.dart';

import '../../../platform/off_thread.dart';
import 'email_dkim_io.dart' show emailBodyHash, emailHeadOf, emailRelaxed;

class EmailDkimKey {
  EmailDkimKey._(this._n, this._d, this._p, this._q);
  final String _n, _d, _p, _q;

  /// The name of the key in DNS, `xprs._domainkey.<domain>`.
  static const String selector = 'xprs';
  static final BigInt _e = BigInt.from(65537);

  static String recordName(String domain) => '$selector._domainkey.$domain';

  /// The key at [path], made there when there is none.
  static Future<EmailDkimKey> open(String path) async {
    final f = File(path);
    if (await f.exists()) {
      final m = jsonDecode(await f.readAsString()) as Map;
      return EmailDkimKey._('${m['n']}', '${m['d']}', '${m['p']}', '${m['q']}');
    }
    final (n, d, p, q) = await offThread(_make, 2048, debugLabel: 'dkim-key');
    await f.parent.create(recursive: true);
    // Readable by this server only, before anything is in it.
    final tmp = File('$path.tmp');
    await tmp.writeAsString('');
    if (!Platform.isWindows) await Process.run('chmod', ['600', tmp.path]);
    await tmp.writeAsString(jsonEncode({'n': n, 'd': d, 'p': p, 'q': q}),
        flush: true);
    await tmp.rename(path);
    return EmailDkimKey._(n, d, p, q);
  }

  static (String, String, String, String) _make(int bits) {
    final seed = Random.secure();
    final g = RSAKeyGenerator()
      ..init(ParametersWithRandom(
          RSAKeyGeneratorParameters(_e, bits, 64),
          FortunaRandom()
            ..seed(KeyParameter(Uint8List.fromList(
                List.generate(32, (_) => seed.nextInt(256)))))));
    final k = g.generateKeyPair().privateKey as RSAPrivateKey;
    String h(BigInt? v) => v!.toRadixString(16);
    return (h(k.modulus), h(k.privateExponent), h(k.p), h(k.q));
  }

  /// The public half as DNS carries it (`p=`, a SubjectPublicKeyInfo).
  late final String publicB64 = () {
    List<int> tlv(int tag, List<int> c) => [
          tag,
          if (c.length > 255) ...[0x82, c.length >> 8, c.length & 255]
          else if (c.length > 127) ...[0x81, c.length]
          else c.length,
          ...c
        ];
    List<int> integer(BigInt v) {
      var h = v.toRadixString(16);
      if (h.length.isOdd) h = '0$h';
      final b = [
        for (var i = 0; i < h.length; i += 2)
          int.parse(h.substring(i, i + 2), radix: 16)
      ];
      return tlv(2, b.first & 0x80 != 0 ? [0, ...b] : b);
    }

    final key = tlv(0x30,
        [...integer(BigInt.parse(_n, radix: 16)), ...integer(_e)]);
    const rsa = [
      0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, //
      0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05, 0x00
    ];
    return base64.encode(tlv(0x30, [...rsa, ...tlv(3, [0, ...key])]));
  }();

  /// The TXT record to publish at [recordName].
  String get record => 'v=DKIM1; k=rsa; p=$publicB64';

  /// Whether [txt] (a TXT record found there) publishes this key.
  bool isPublishedBy(String txt) =>
      txt.replaceAll(RegExp(r'\s'), '').contains('p=$publicB64');

  /// The `DKIM-Signature:` line, break included, for the mail at [path]
  /// speaking for [domain].
  Future<String> sign(String path, String domain, int nowMs) => offThread(
      _sign, (path, domain, nowMs ~/ 1000, _n, _d, _p, _q),
      debugLabel: 'dkim-sign');

  static const List<String> _signed = [
    'from', 'to', 'subject', 'date', 'message-id', 'mime-version', //
    'content-type', 'content-transfer-encoding', 'in-reply-to', 'references'
  ];

  static Future<String> _sign(
      (String, String, int, String, String, String, String) j) async {
    final (path, domain, seconds, n, d, p, q) = j;
    final h = await emailHeadOf(path);
    if (h == null) throw const FormatException('a mail without a body');
    final (fields, bodyAt) = h;
    final names = <String>[];
    final text = StringBuffer();
    for (final name in _signed) {
      for (final f in fields) {
        if (!f.toLowerCase().startsWith('$name:')) continue;
        names.add(name);
        text.write('${emailRelaxed(f)}\r\n');
        break;
      }
    }
    final bh = base64.encode(await emailBodyHash(path, bodyAt, relaxed: true));
    final head = 'DKIM-Signature: v=1; a=rsa-sha256; c=relaxed/relaxed;\r\n'
        ' d=$domain; s=$selector; t=$seconds;\r\n'
        ' h=${names.join(':')};\r\n'
        ' bh=$bh;\r\n'
        ' b=';
    text.write(emailRelaxed(head));
    BigInt big(String v) => BigInt.parse(v, radix: 16);
    final signer = RSASigner(SHA256Digest(), '0609608648016503040201')
      ..init(
          true,
          PrivateKeyParameter<RSAPrivateKey>(
              RSAPrivateKey(big(n), big(d), big(p), big(q))));
    final b = base64.encode(signer
        .generateSignature(Uint8List.fromList(latin1.encode('$text')))
        .bytes);
    final folded = StringBuffer();
    for (var i = 0; i < b.length; i += 70) {
      if (i > 0) folded.write('\r\n ');
      folded.write(b.substring(i, min(i + 70, b.length)));
    }
    return '$head$folded\r\n';
  }

  /// A short name for the log: which key this is, never what it is.
  String get fingerprint => crypto.sha256
      .convert(utf8.encode(publicB64))
      .toString()
      .substring(0, 12);
}
