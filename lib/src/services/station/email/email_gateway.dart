/// An e-mail gateway: a mail received for `<callsign>@<domain>` becomes XPRS
/// mail for that callsign (docs/plan-email.md, XPRS.md 3.2 and 9.11.5).
///
/// What it writes, for each recipient:
///
/// ```
/// t:message f:alice@example.org d:X1ABCD ts:<Date:> zmid:<Message-ID>
///   x:<sealed words> [n:1/3] [file:<sealed mail>.eml size:] via:X3N5K5
/// ```
///
/// - From the writer, as the other network names them (their address),
///   unsigned, `via:` the gateway that received it: a reader always sees
///   where it entered XPRS, as with a LoRa gateway.
/// - Sealed like every private message (XPRS.md 6.2), with the gateway key
///   standing in for the writer, who has none: the recipient opens it with
///   the key of the station in `via:`.
/// - A mail that is only plain text, and fits a message (nine parts at
///   most), is the words and nothing else.
/// - Anything else travels as files: the mail itself (`file:...eml`),
///   sealed the same way, with each attachment cut out of it and kept as a
///   file of its own (email_split_io.dart), so a person reads the mail
///   without downloading what came with it. The message then carries the
///   subject and the attachment list.
///
/// The gateway reads no further than that: no HTML into text, no quoted
/// replies cut. That is the client.
///
/// This file is the pure half: packets, keys, names.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:pointycastle/export.dart';
import 'package:reticulum/reticulum.dart';

import '../../xprs/xprs_body.dart' show xprsChunkAtSpaces;
import '../../xprs/xprs_packet.dart';
import '../../xprs/xprs_vocab.dart' show xprsFmtTs;

/// A person a mail is for, and the key it is sealed to.
class EmailRecipient {
  const EmailRecipient(this.callsign, this.pubHex);
  final String callsign;

  /// The 32-byte x-only public key, as hex.
  final String pubHex;
}

/// A sealed file, on disk, to keep before the packets naming it are handed
/// on.
class EmailFile {
  EmailFile(this.path, this.ext, this.name, this.token, this.size);
  final String path;
  final String ext;
  final String name;

  /// `file:<sha256 b64url>.<ext>`, as the media store names it.
  final String token;
  final int size;
}

/// What one recipient gets.
class EmailForRecipient {
  EmailForRecipient(this.callsign, this.wires, this.files);
  final String callsign;
  final List<String> wires;
  final List<EmailFile> files;
}

/// The outcome for one mail.
class EmailPrepared {
  EmailPrepared({
    this.refusal,
    this.from = '',
    this.out = const [],
    this.attachments = 0,
    this.asWords = false,
  });

  /// Why the mail is not taken (an SMTP reply line), or null.
  final String? refusal;
  final String from;
  final List<EmailForRecipient> out;
  final int attachments;

  /// True when it went as words only.
  final bool asWords;
}

/// The envelope every packet of one mail shares. 9.11.5: dated to the
/// minute and named by the other network own identifier ([messageId], or
/// the mail itself when it has none), so two gateways that receive one
/// mail write one packet.
XprsPacket emailHead({
  required String from,
  required String to,
  required DateTime? date,
  required String messageId,
  required List<int> fallbackId,
  required int nowMs,
}) {
  final now = DateTime.fromMillisecondsSinceEpoch(nowMs, isUtc: true);
  var when = date;
  if (when == null || when.difference(now).abs() > const Duration(days: 2)) {
    when = now;
  }
  when = DateTime.utc(when.year, when.month, when.day, when.hour, when.minute);
  final id = messageId.trim();
  final zmid = 'em${emailHex(crypto.sha256
          .convert(id.isEmpty ? fallbackId : utf8.encode(id))
          .bytes)
      .substring(0, 16)}';
  return XprsPacket.of({
    't': 'message',
    'f': from,
    'd': to,
    'ts': xprsFmtTs(when),
    'zmid': zmid,
  });
}

/// [text] sealed into one packet, or into numbered parts (XPRS.md 7.6, nine
/// at most), each part sealed on its own as 6.2 says, unsigned, `via:` the
/// gateway. Null when it does not fit.
List<String>? emailSealedParts(XprsPacket head, String text, BigInt d,
    Uint8List pub, String via) {
  String? seal(String clear) {
    final blob =
        XprsCrypto.encryptFor(d, pub, Uint8List.fromList(utf8.encode(clear)));
    if (blob == null) return null;
    return base64Url.encode(blob).replaceAll('=', '');
  }

  if (text.isEmpty) {
    final p = head.with_('via', via);
    return p.fits ? [p.encode()] : null;
  }
  final one = seal(text);
  if (one == null) return null;
  final whole = head.with_('x', one).with_('via', via);
  if (whole.fits) return [whole.encode()];

  final probe = head
      .with_('n', '9/9')
      .with_('x', 'x' * _b64Len(16 + 16))
      .with_('via', via);
  final capacity = ((XprsPacket.maxBytes - probe.byteLength) * 3) ~/ 4;
  if (capacity <= 0) return null;
  final chunks = xprsChunkAtSpaces(text, capacity);
  if (chunks.isEmpty || chunks.length > 9) return null;
  final wires = <String>[];
  for (var i = 0; i < chunks.length; i++) {
    final x = seal(chunks[i]);
    if (x == null) return null;
    final p = head
        .with_('n', '${i + 1}/${chunks.length}')
        .with_('x', x)
        .with_('via', via);
    if (!p.fits) return null;
    wires.add(p.encode());
  }
  return wires;
}

/// The message for a mail that travels as files: the subject and one line
/// per attachment, as many lines as fit (the mail itself has them all).
List<String>? emailNotice(XprsPacket head, String subject,
    List<(String, int)> attachments, BigInt d, Uint8List pub, String via) {
  final lines = <String>[
    if (subject.isNotEmpty) subject,
    for (final a in attachments) '${a.$1} (${emailSize(a.$2)})',
  ];
  for (var keep = lines.length; keep >= 0; keep--) {
    final wires =
        emailSealedParts(head, lines.take(keep).join('\n'), d, pub, via);
    if (wires != null) return wires;
  }
  return null;
}

/// The key and IV an attachment is sealed under, for one recipient:
/// AES-256-CBC under SHA-256(shared || SHA-256(content)), the IV the first
/// 16 bytes of SHA-256(key). The same content to the same person seals to
/// the same bytes, so it is kept once; nobody without the shared key can
/// tell what it is. The recipient finds the content hash in the mail stub.
(Uint8List, Uint8List) emailAttachmentKey(
    Uint8List shared, List<int> plainSha) {
  final key = Uint8List.fromList(
      crypto.sha256.convert([...shared, ...plainSha]).bytes);
  final iv =
      Uint8List.fromList(crypto.sha256.convert(key).bytes.sublist(0, 16));
  return (key, iv);
}

/// An attachment opened, for the client (and the tests).
Uint8List? emailOpenAttachment(
    Uint8List shared, List<int> plainSha, Uint8List sealed) {
  final (key, iv) = emailAttachmentKey(shared, plainSha);
  try {
    final c =
        PaddedBlockCipherImpl(PKCS7Padding(), CBCBlockCipher(AESEngine()));
    c.init(false,
        PaddedBlockCipherParameters(ParametersWithIV(KeyParameter(key), iv), null));
    return c.process(sealed);
  } catch (_) {
    return null;
  }
}

/// The external-body stub (RFC 2046 5.2.3) that stands in the mail for an
/// attachment kept as its own file: where it is, how big, the SHA-256 of
/// the decoded content (which, with the key both ends share, opens it),
/// then the part own content headers, so the client can put it back.
String emailAttachmentStub({
  required String name,
  required int size,
  required String fileToken,
  required String plainSha256Hex,
  required String contentHeaders,
}) {
  final n = name.replaceAll('"', "'").replaceAll(RegExp(r'[\r\n]'), ' ');
  return 'Content-Type: message/external-body; access-type=x-xprs-file;\r\n'
      ' file="$fileToken"; size=$size;\r\n'
      ' sha256=$plainSha256Hex; name="$n"\r\n'
      '\r\n'
      // The phantom headers, the blank line that ends them, and the line
      // break that belongs to the delimiter after (the body is empty).
      '$contentHeaders\r\n'
      '\r\n'
      '\r\n';
}

/// `file:<sha256 b64url>.<ext>` for a SHA-256 digest.
String emailToken(List<int> sha256, String ext) =>
    'file:${base64Url.encode(sha256).replaceAll('=', '')}.$ext';

/// The extension a file name ends in, or `bin`.
String emailExtOf(String name) {
  final dot = name.lastIndexOf('.');
  if (dot < 0) return 'bin';
  final e = name.substring(dot + 1).toLowerCase();
  return RegExp(r'^[a-z0-9]{1,8}$').hasMatch(e) ? e : 'bin';
}

String emailSize(int n) {
  if (n < 1024) return '$n B';
  if (n < 1024 * 1024) return '${(n / 1024).toStringAsFixed(0)} kB';
  return '${(n / (1024 * 1024)).toStringAsFixed(1)} MB';
}

String emailHex(List<int> b) =>
    b.map((v) => v.toRadixString(16).padLeft(2, '0')).join();

int _b64Len(int bytes) => ((bytes + 2) ~/ 3) * 4;
