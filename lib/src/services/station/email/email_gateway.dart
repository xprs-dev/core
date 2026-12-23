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
/// - A mail that is only plain text, and fits one packet, is the words and
///   nothing else. Mail is never split into parts.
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

/// The envelope every packet of one mail shares: dated to the minute it
/// came in, and named by the other network own identifier ([messageId], or
/// the mail itself when it has none), by which a second copy is known.
///
/// The arrival, not the `Date:` of the mail: devices ask "what is new since"
/// (architecture.md 4, "E-mail is asked for"), and a mail that spent an hour
/// at the server of its writer would be older than the last ask and never
/// found. The mail itself keeps its own date.
XprsPacket emailHead({
  required String from,
  required String to,
  required String messageId,
  required List<int> fallbackId,
  required int nowMs,
}) {
  final now = DateTime.fromMillisecondsSinceEpoch(nowMs, isUtc: true);
  final when =
      DateTime.utc(now.year, now.month, now.day, now.hour, now.minute);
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

/// How a packet of a mail is finished: the wire, or null when it does not
/// fit one packet.
typedef EmailClose = String? Function(XprsPacket p);

/// [text] sealed into ONE packet (XPRS.md 6.2), unsigned, `via:` the
/// gateway; null when it does not fit one. Mail is never split: what does
/// not fit travels as the mail file (owner, 2026-12-21). [close] finishes
/// the packet another way (a person writing out: `relay:` and signed).
List<String>? emailSealedParts(XprsPacket head, String text, BigInt d,
    Uint8List pub, String via, {EmailClose? close}) {
  String? fin(XprsPacket p) {
    if (close != null) return close(p);
    final v = p.with_('via', via);
    return v.fits ? v.encode() : null;
  }

  if (text.isEmpty) {
    final w = fin(head);
    return w == null ? null : [w];
  }
  final blob =
      XprsCrypto.encryptFor(d, pub, Uint8List.fromList(utf8.encode(text)));
  if (blob == null) return null;
  final w = fin(head.with_('x', base64Url.encode(blob).replaceAll('=', '')));
  return w == null ? null : [w];
}

/// The one packet for a mail that travels as a file: "a new e-mail", with
/// the subject and the attachment list sealed in it, as much as fits one
/// packet (the mail file has it all).
List<String>? emailNotice(XprsPacket head, String subject,
    List<(String, int)> attachments, BigInt d, Uint8List pub, String via,
    {EmailClose? close}) {
  final lines = <String>[
    if (subject.isNotEmpty) subject,
    for (final a in attachments) '${a.$1} (${emailSize(a.$2)})',
  ];
  for (var keep = lines.length; keep >= 0; keep--) {
    final wires = emailSealedParts(
        head, lines.take(keep).join('\n'), d, pub, via, close: close);
    if (wires != null) return wires;
    // The subject alone too long: shorter, rather than nothing.
    if (keep == 1 && subject.isNotEmpty) {
      for (var n = subject.length - 8; n > 8; n -= 8) {
        final w = emailSealedParts(
            head, '${subject.substring(0, n)}...', d, pub, via, close: close);
        if (w != null) return w;
      }
    }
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
  final clean = name.replaceAll('"', "'").replaceAll(RegExp(r'[\x00-\x1f]'), ' ');
  // Any alphabet but plain ASCII goes as RFC 2231 has it.
  final n = clean.codeUnits.every((c) => c < 127)
      ? 'name="$clean"'
      : "name*=UTF-8''${Uri.encodeComponent(clean)}";
  return 'Content-Type: message/external-body; access-type=x-xprs-file;\r\n'
      ' file="$fileToken"; size=$size;\r\n'
      ' sha256=$plainSha256Hex; $n\r\n'
      '\r\n'
      // The phantom headers, the blank line that ends them, and the line
      // break that belongs to the delimiter after (the body is empty).
      '$contentHeaders\r\n'
      '\r\n'
      '\r\n';
}

/// The file a packet `file:` names (XPRS.md 7.7: `<sha>.<ext>`), also
/// read in the token form `file:<sha>.<ext>`; null when it is neither.
MediaRef? emailFileRef(String v) =>
    MediaRef.parse(v.startsWith('file:') ? v : 'file:$v');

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

/// AES-256-CBC with PKCS#7 padding over [input], in pieces; [iv] null means
/// the input starts with it. The last block is held back to take the
/// padding off. False when it does not open.
Future<bool> emailCbcOpen(Stream<List<int>> input, Uint8List key,
    Uint8List? iv, void Function(Uint8List) out) async {
  final pending = BytesBuilder(copy: true);
  CBCBlockCipher? c;
  Uint8List? last;
  void start(Uint8List v) {
    c = CBCBlockCipher(AESEngine())
      ..init(false, ParametersWithIV(KeyParameter(key), v));
  }

  if (iv != null) start(iv);
  await for (final chunk in input) {
    pending.add(chunk);
    if (c == null) {
      if (pending.length < 16) continue;
      final all = pending.takeBytes();
      start(Uint8List.sublistView(all, 0, 16));
      pending.add(Uint8List.sublistView(all, 16));
    }
    if (pending.length < 32) continue;
    final all = pending.takeBytes();
    // Keep at least one whole block back for the end.
    var full = all.length - all.length % 16;
    if (full == all.length) full -= 16;
    final dec = Uint8List(full);
    for (var o = 0; o < full; o += 16) {
      c!.processBlock(all, o, dec, o);
    }
    pending.add(Uint8List.sublistView(all, full));
    if (last != null) out(last);
    last = dec;
  }
  final rest = pending.takeBytes();
  if (c == null || rest.length != 16) return false;
  final tail = Uint8List(16);
  c!.processBlock(rest, 0, tail, 0);
  final pad = tail[15];
  if (pad < 1 || pad > 16) return false;
  for (var i = 16 - pad; i < 16; i++) {
    if (tail[i] != pad) return false;
  }
  if (last != null) out(last);
  out(Uint8List.sublistView(tail, 0, 16 - pad));
  return true;
}

/// [bytes] in base64, 76 characters a line, each line ending CRLF (RFC
/// 2045 6.8); an empty input is one empty line.
String emailBase64Text(List<int> bytes) {
  final enc = base64.encode(bytes);
  if (enc.isEmpty) return '\r\n';
  final b = StringBuffer();
  for (var i = 0; i < enc.length; i += 76) {
    b
      ..write(enc.substring(i, i + 76 > enc.length ? enc.length : i + 76))
      ..write('\r\n');
  }
  return b.toString();
}

/// Base64 lines as [emailBase64Text] writes them, fed in pieces: 57
/// bytes make one line, so only a line is held between [add]s.
class EmailBase64Encoder {
  final List<int> _carry = [];
  bool _any = false;

  /// The whole lines [bytes] completes.
  String add(List<int> bytes) {
    _carry.addAll(bytes);
    final whole = _carry.length - _carry.length % 57;
    if (whole == 0) return '';
    _any = true;
    final out = emailBase64Text(_carry.sublist(0, whole));
    _carry.removeRange(0, whole);
    return out;
  }

  /// The last line (an empty input is one empty line).
  String close() {
    final out = _carry.isNotEmpty || !_any ? emailBase64Text(_carry) : '';
    _carry.clear();
    return out;
  }
}

/// [input] in base64 lines, streamed ([EmailBase64Encoder]).
Stream<String> emailBase64Lines(Stream<List<int>> input) async* {
  final e = EmailBase64Encoder();
  await for (final chunk in input) {
    final lines = e.add(chunk);
    if (lines.isNotEmpty) yield lines;
  }
  yield e.close();
}

const String _stubHead =
    'Content-Type: message/external-body; access-type=x-xprs-file;\r\n';

/// How a mail is put back together from [template] (the reverse of the
/// cut, email_split_io.dart): text to copy as it is, and after each piece
/// but the last the attachment `file=` whose content goes there in base64
/// ([emailBase64Lines]). Each stub becomes its own content headers and a
/// base64 transfer encoding; the content itself is the caller to stream.
/// Null when a stub is malformed.
List<(String, String?)>? emailJoinPlan(Uint8List template) {
  final t = latin1.decode(template);
  final out = <(String, String?)>[];
  var pos = 0;
  var text = StringBuffer();
  while (true) {
    final i = t.indexOf(_stubHead, pos);
    if (i < 0) break;
    final j = t.indexOf('\r\n\r\n', i);
    if (j < 0) return null;
    final file = RegExp(r'file="([^"]+)"').firstMatch(t.substring(i, j));
    final k = t.indexOf('\r\n\r\n\r\n', j + 4);
    if (file == null || k < 0) return null;
    text
      ..write(t.substring(pos, i))
      ..write(t.substring(j + 4, k))
      ..write('\r\nContent-Transfer-Encoding: base64\r\n\r\n');
    out.add((text.toString(), file.group(1)!));
    text = StringBuffer();
    pos = k + 6;
  }
  text.write(t.substring(pos));
  out.add((text.toString(), null));
  return out;
}

/// One mail going out, for the worker that writes and seals it
/// (xprs_email_out_io.dart): who writes ([self], their key [writer], their
/// address [from]), to whom, the words, the attachments as
/// `(name, type, path)` work files, and the gateway it is sealed to.
typedef EmailOutJob = ({
  String workDir,
  String self,
  BigInt writer,
  String from,
  String to,
  String subject,
  String text,
  List<(String, String, String)> attachments,
  String domain,
  String gateway,
  String gatewayPubHex,
  int nowMs,
  String inReplyTo,
});

/// What the worker made: the one packet to send, and the sealed files to
/// keep first, as `(path, ext, token)`.
typedef EmailOutMade = ({String wire, List<(String, String, String)> files});
