/// The e-mail gateway writing out (XPRS.md 3.2, 9.11.5; docs/plan-email.md
/// "Send"): a person tells the gateway in `relay:` that a mail for an
/// address waits on their device, as a sealed `.eml` with its attachments
/// as sealed files (the incoming route reversed, xprs_email_sender.dart).
///
/// - [notice] checks the packet: signed by the writer, and what is sealed
///   in it opens with this gateway key against the writer key. The writer must be in the callsign directory.
/// - The listener fetches the files from the writer, opens them with the
///   same shared key and puts the mail back together ([emailJoin]).
/// - [out] takes the mail only when its From is the writer own address at
///   a domain of this gateway.
/// - Delivered inside XPRS when the address is at a domain of this gateway
///   (no SMTP), otherwise by the listener `send`: `mock` records it and
///   delivers nothing (for tests), `off` takes nothing.
///
/// Pure: the listener (email_listener_io.dart) feeds it packets and does
/// what it returns.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart';

import '../../xprs/xprs_id.dart';
import '../../xprs/xprs_packet.dart';
import '../../xprs/xprs_sig.dart' show XprsSigState, xprsVerify;
import 'email_address.dart';
import 'email_gateway.dart' show emailBase64Text, emailFileRef;
import 'email_read.dart';

/// One mail this gateway wrote out.
class EmailOut {
  EmailOut({
    required this.id,
    required this.from,
    required this.to,
    required this.subject,
    required this.text,
    required this.mime,
    required this.atMs,
    required this.how,
    this.size = 0,
  });

  /// The XPRS identifier of the message it was written from.
  final String id;
  final String from;
  final String to;
  final String subject;
  final String text;

  /// The mail, as it would cross SMTP, when it is small ([keepMime]);
  /// otherwise empty and [size] says how big it was.
  final String mime;

  /// Bytes of the whole mail.
  final int size;

  /// The record keeps the mail itself up to this size.
  static const int keepMime = 64 * 1024;
  final int atMs;

  /// `inside` (to a domain of this gateway), `mock` (recorded only), `smtp`.
  final String how;

  Map<String, Object?> toJson() => {
        'id': id,
        'from': from,
        'to': to,
        'subject': subject,
        'text': text,
        'at': atMs,
        'how': how,
        'size': size,
        'mime': mime,
      };
}

/// A mail a person left on their device for this gateway to send out.
class EmailNotice {
  EmailNotice({
    required this.id,
    required this.writer,
    required this.to,
    required this.file,
    required this.size,
    required this.shared,
  });

  /// The identifier of the packet that named it: what a receipt quotes.
  final String id;

  /// What the gateway remembers this mail by. The identifier is six
  /// characters and two mails can share one; the file is the mail.
  String get key => keyOf(id, file);
  static String keyOf(String id, String file) =>
      '$id.${file.replaceFirst('file:', '').split('.').first}';

  /// Their callsign: where the files are fetched from.
  final String writer;
  final String to;

  /// `file:<sha>.eml`, the sealed mail.
  final String file;
  final int? size;

  /// The key the mail and its attachments open with.
  final Uint8List shared;

  /// How often its files were asked for in vain.
  int tries = 0;
}

/// Reading and writing out, without sockets: the gateway (email_listener_io)
/// feeds it packets and does what it returns.
class EmailWriter {
  EmailWriter({
    required this.domains,
    required this.gatewayName,
    required this.gatewayScalar,
    required this.keyFor,
    int Function()? nowMs,
  }) : _nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  final Set<String> domains;
  final String Function() gatewayName;
  final BigInt? Function() gatewayScalar;
  final String? Function(String callsign) keyFor;
  final int Function() _nowMs;

  static const int _maxDone = 2000;

  final Set<String> _done = {};

  int opened = 0;
  int unopened = 0;

  /// Whether [p] is for this gateway to write out: a message to an e-mail
  /// address whose `relay:` names it.
  bool isOurs(XprsPacket p) {
    if (p.type != 'message' || p.has('n')) return false;
    if (xprsEmailAddress(p['d'] ?? '') == null) return false;
    final me = gatewayName().toUpperCase();
    if (me.isEmpty) return false;
    final relay = (p['relay'] ?? '')
        .split(',')
        .map((c) => c.trim().toUpperCase())
        .toList();
    return relay.contains(me);
  }

  /// [p] (one of [isOurs]) checked: the mail it names, to fetch from the
  /// writer; null when it names none, is a repeat, or does not open.
  EmailNotice? notice(XprsPacket p) {
    final writer = NostrCrypto.bareCallsign(p['f'] ?? '').toUpperCase();
    final to = xprsEmailAddress(p['d'] ?? '');
    final file = emailFileRef(p['file'] ?? '');
    if (to == null || file == null || writer.isEmpty || writer.contains('@')) {
      return null;
    }
    final key = keyFor(writer);
    final d = gatewayScalar();
    final shared = key == null || d == null
        ? null
        : XprsCrypto.ecdhShared(d, Uint8List.fromList(HEX.decode(key)));
    // The writer signed it, and what is sealed in it opens with their key:
    // only they could have written it. One check per mail, not per packet.
    if (shared == null ||
        xprsVerify(p, Uint8List.fromList(HEX.decode(key!))) !=
            XprsSigState.verified ||
        (p.has('x') && _open(p['x'], d!, key) == null)) {
      unopened++;
      return null;
    }
    opened++;
    final id = xprsIdentifier(p.without(const {'sig', 'via'}));
    if (!_done.add(EmailNotice.keyOf(id, file.sha256))) return null;
    if (_done.length > _maxDone) _done.remove(_done.first);
    return EmailNotice(
      id: id,
      writer: writer,
      to: to,
      file: 'file:${file.sha256}.${file.ext}',
      size: int.tryParse(p['size'] ?? ''),
      shared: shared,
    );
  }

  /// A notice whose mail could not be fetched may be tried again when it
  /// comes again.
  void forget(EmailNotice n) => _done.remove(n.key);

  /// The mail [read] (the whole of it, [size] bytes, [mime] when small)
  /// that [n] named, as written out; null when its From is not the writer.
  EmailOut? out(EmailNotice n, EmailRead read, int size, String mime) {
    final from = xprsEmailAddress(read.from);
    final at = from == null ? -1 : from.indexOf('@');
    if (from == null ||
        from.substring(0, at).toUpperCase() != n.writer ||
        !domains.contains(from.substring(at + 1))) {
      return null;
    }
    return EmailOut(
      id: n.id,
      from: from,
      to: n.to,
      subject: read.subject,
      text: read.text,
      mime: size <= EmailOut.keepMime ? mime : '',
      size: size,
      atMs: _nowMs(),
      how: domains.contains(n.to.substring(n.to.indexOf('@') + 1))
          ? 'inside'
          : '',
    );
  }

  static String? _open(String? x, BigInt d, String keyHex) {
    if (x == null || x.isEmpty) return null;
    try {
      final blob = base64Url.decode(x.padRight((x.length + 3) & ~3, '='));
      final pt = XprsCrypto.decryptFrom(
          d, Uint8List.fromList(HEX.decode(keyHex)), blob);
      return pt == null ? null : utf8.decode(pt);
    } catch (_) {
      return null;
    }
  }

  static String _encodeWord(String s) {
    if (s.codeUnits.every((c) => c >= 32 && c < 127)) return s;
    return '=?utf-8?B?${base64.encode(utf8.encode(s))}?=';
  }

  static const _days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
  static const _months = [
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'
  ];

  static String _rfc2822(DateTime t) {
    String two(int v) => v.toString().padLeft(2, '0');
    return '${_days[t.weekday - 1]}, ${t.day} ${_months[t.month - 1]} '
        '${t.year} ${two(t.hour)}:${two(t.minute)}:${two(t.second)} +0000';
  }
}

/// [text] as the body of a mail: (transfer encoding, body). Readable as it
/// is, `7bit`, or `quoted-printable` when it has other letters or long
/// lines. Never base64: a text hidden in base64 is how spam looks, and
/// Proton refused for it what it took as plain text (2026-12-22).
(String, String) emailTextBody(String text) {
  final lines = text.replaceAll('\r\n', '\n').replaceAll('\r', '\n').split('\n');
  if (lines.last.isEmpty) lines.removeLast();
  if (lines.every((l) =>
      l.length <= 900 && l.codeUnits.every((c) => c == 9 || (c >= 32 && c < 127)))) {
    return ('7bit', '${lines.join('\r\n')}\r\n');
  }
  final out = StringBuffer();
  for (final l in lines) {
    final bytes = utf8.encode(l);
    var width = 0;
    for (var i = 0; i < bytes.length; i++) {
      final c = bytes[i];
      final end = i == bytes.length - 1;
      final plain = c == 32 || c == 9 ? !end : c > 32 && c < 127 && c != 61;
      final s = plain
          ? String.fromCharCode(c)
          : '=${c.toRadixString(16).toUpperCase().padLeft(2, '0')}';
      if (width + s.length > 75) {
        out.write('=\r\n');
        width = 0;
      }
      out.write(s);
      width += s.length;
    }
    out.write('\r\n');
  }
  return ('quoted-printable', '$out');
}

/// A mail as a mail program would write it, in frames: the attachment
/// bodies (base64 lines, [emailBase64Lines]) go between them, so a caller
/// streams them from disk (xprs_email_out_io.dart) and nothing large is
/// ever whole in memory. [attachments] are `(name, type)`; one more frame
/// than attachments.
List<String> emailComposeFrames({
  required String from,
  required String to,
  required String subject,
  required String text,
  String? html,
  List<(String, String)> attachments = const [],
  String domain = 'example.org',
  int? nowMs,
  String inReplyTo = '',
}) {
  final now = DateTime.fromMillisecondsSinceEpoch(
      nowMs ?? DateTime.now().millisecondsSinceEpoch,
      isUtc: true);
  final id = '${now.microsecondsSinceEpoch.toRadixString(36)}'
      '.${text.hashCode.toUnsigned(32).toRadixString(36)}';
  String textPart(String type, String body) {
    final (how, encoded) = emailTextBody(body);
    return 'Content-Type: $type; charset=utf-8\r\n'
        'Content-Transfer-Encoding: $how\r\n\r\n$encoded';
  }

  final head = StringBuffer()
    ..write('From: $from\r\n')
    ..write('To: $to\r\n')
    ..write('Subject: ${EmailWriter._encodeWord(subject)}\r\n')
    ..write('Date: ${EmailWriter._rfc2822(now)}\r\n')
    ..write('Message-ID: <$id@$domain>\r\n');
  // What makes an answer join its conversation at the other end.
  final parent = emailMessageId(inReplyTo);
  if (parent.isNotEmpty) {
    head
      ..write('In-Reply-To: $parent\r\n')
      ..write('References: $parent\r\n');
  }
  head.write('MIME-Version: 1.0\r\n');
  final body = html == null
      ? textPart('text/plain', text)
      : 'Content-Type: multipart/alternative; boundary="alt-$id"\r\n\r\n'
          '--alt-$id\r\n${textPart('text/plain', text)}'
          '--alt-$id\r\n${textPart('text/html', html)}'
          '--alt-$id--\r\n';
  if (attachments.isEmpty) return ['$head$body'];
  String partHead((String, String) a) {
    final name = a.$1.replaceAll('"', "'").replaceAll(RegExp(r'[\r\n]'), ' ');
    return '--mix-$id\r\n'
        'Content-Type: ${a.$2}; name="$name"\r\n'
        'Content-Disposition: attachment; filename="$name"\r\n'
        'Content-Transfer-Encoding: base64\r\n\r\n';
  }

  return [
    '$head'
        'Content-Type: multipart/mixed; boundary="mix-$id"\r\n\r\n'
        '--mix-$id\r\n$body${partHead(attachments.first)}',
    for (final a in attachments.skip(1)) partHead(a),
    '--mix-$id--\r\n',
  ];
}

/// A whole mail in memory, for the test API and the tests: what arrives
/// from outside. Attachments are `(name, type, base64)`.
String emailCompose({
  required String from,
  required String to,
  required String subject,
  required String text,
  String? html,
  List<(String, String, String)> attachments = const [],
  String domain = 'example.org',
  int? nowMs,
}) {
  final frames = emailComposeFrames(
    from: from,
    to: to,
    subject: subject,
    text: text,
    html: html,
    attachments: [for (final a in attachments) (a.$1, a.$2)],
    domain: domain,
    nowMs: nowMs,
  );
  final b = StringBuffer(frames.first);
  for (var k = 0; k < attachments.length; k++) {
    b
      ..write(emailBase64Text(base64.decode(attachments[k].$3)))
      ..write(frames[k + 1]);
  }
  return b.toString();
}
