/// Reading a mail the gateway kept (docs/plan-email.md): its headers, its
/// plain text, its HTML as written, and the attachments it names, each a
/// sealed file of its own (an external-body part, email_gateway.dart).
///
/// Pure, and for a mail without its attachments, which is small: the
/// client reads it whole. Nothing is turned into anything: the HTML is
/// handed as the writer wrote it, for the client to show.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'email_address.dart';
import 'email_mime.dart';

/// An attachment a mail names: where it is kept and how to open it.
class EmailAttachmentRef {
  const EmailAttachmentRef({
    required this.name,
    required this.size,
    required this.file,
    required this.sha256,
    required this.type,
  });

  final String name;
  final int size;

  /// `file:<sha>.<ext>`, the sealed file.
  final String file;

  /// SHA-256 of the content, hex: with the shared key, what opens it.
  final String sha256;
  final String type;

  Map<String, Object?> toJson() => {
        'name': name,
        'size': size,
        'file': file,
        'sha256': sha256,
        'type': type,
      };
}

class EmailRead {
  EmailRead({
    this.from = '',
    this.to = const [],
    this.cc = const [],
    this.subject = '',
    this.dateMs = 0,
    this.messageId = '',
    this.inReplyTo = '',
    this.text = '',
    this.html = '',
    this.attachments = const [],
  });

  final String from;
  final List<String> to;
  final List<String> cc;
  final String subject;
  final int dateMs;
  final String messageId;
  final String inReplyTo;
  final String text;
  final String html;
  final List<EmailAttachmentRef> attachments;

  Map<String, Object?> toJson() => {
        'from': from,
        'to': to,
        'cc': cc,
        'subject': subject,
        'date': dateMs,
        'message_id': messageId,
        'in_reply_to': inReplyTo,
        'text': text,
        'html': html,
        'attachments': [for (final a in attachments) a.toJson()],
      };
}

const int _maxDepth = 12;

/// [mail] read. Never throws: what cannot be read is left out.
EmailRead emailRead(Uint8List mail) {
  final all = latin1.decode(mail);
  final (headBlock, body) = _cut(all);
  final h = MimeHeaders.parse(headBlock);
  final parts = _Parts();
  _walk(h, body, parts, 0);
  List<String> list(String? v) => [
        for (final a in (v ?? '').split(','))
          if (xprsEmailFromHeader(a) case final e?) e
      ];
  return EmailRead(
    from: xprsEmailFromHeader(h['from'] ?? '') ?? '',
    to: list(h['to']),
    cc: list(h['cc']),
    subject: mimeDecodeWords(h['subject'] ?? '').trim(),
    dateMs: emailParseDate(h['date'])?.millisecondsSinceEpoch ?? 0,
    messageId: (h['message-id'] ?? '').trim(),
    inReplyTo: (h['in-reply-to'] ?? '').trim(),
    text: parts.text ?? emailTextOfHtml(parts.html ?? ''),
    html: parts.html ?? '',
    attachments: parts.attachments,
  );
}

/// Readable text of [html], for a mail that has no plain part: blocks
/// become line breaks, tags go, the common entities are decoded. Not a
/// renderer; the HTML itself is kept for one.
///
/// One pass, whatever it is given: patterns that search on to the end from
/// every tag took seconds for a few thousand tags, and a mail is written by
/// a stranger.
String emailTextOfHtml(String html) {
  final s = html.length > _maxHtml ? html.substring(0, _maxHtml) : html;
  final low = s.toLowerCase();
  final out = StringBuffer();
  var i = 0;
  while (i < s.length) {
    final lt = s.indexOf('<', i);
    if (lt < 0) {
      out.write(_entities(s.substring(i)));
      break;
    }
    if (lt > i) out.write(_entities(s.substring(i, lt)));
    final gt = s.indexOf('>', lt);
    if (gt < 0) break; // a tag that never ends
    final end = gt - lt > 40 ? lt + 40 : gt;
    final tag = RegExp(r'^</?[a-zA-Z0-9]+')
            .stringMatch(s.substring(lt, end))
            ?.substring(1)
            .toLowerCase() ??
        '';
    i = gt + 1;
    switch (tag) {
      case 'script' || 'style' || 'head':
        // No end tag: nothing after it is text, and it is looked for once.
        final close = low.length == s.length ? low.indexOf('</$tag', i) : -1;
        final after = close < 0 ? -1 : s.indexOf('>', close);
        i = after < 0 ? s.length : after + 1;
      case 'br' || '/p' || '/div' || '/li' || '/tr' || '/h1' || '/h2' ||
            '/h3' || '/h4' || '/h5' || '/h6':
        out.write('\n');
      case 'li':
        out.write('- ');
    }
  }
  final lines = <String>[];
  for (final l in '$out'.split('\n')) {
    final t = l.trimRight();
    // One empty line between texts, not more.
    if (t.isEmpty && lines.isNotEmpty && lines.last.isEmpty) continue;
    lines.add(t);
  }
  return lines.join('\n').trim();
}

const int _maxHtml = 1024 * 1024;

String _entities(String s) => !s.contains('&')
    ? s
    : s.replaceAllMapped(RegExp(r'&(#\d{1,7}|[a-z]{2,6});'), (m) {
        final e = m[1]!;
        if (e.startsWith('#')) {
          final c = int.parse(e.substring(1));
          return c < 32 || c > 0x10ffff || (c >= 0xd800 && c < 0xe000)
              ? ' '
              : String.fromCharCode(c);
        }
        return const {
              'nbsp': ' ', 'lt': '<', 'gt': '>', 'quot': '"', //
              'apos': "'", 'amp': '&',
            }[e] ??
            m[0]!;
      });

class _Parts {
  String? text;
  String? html;
  final List<EmailAttachmentRef> attachments = [];
}

/// The header block and the body of an entity.
(String, String) _cut(String entity) {
  final crlf = entity.indexOf('\r\n\r\n');
  final lf = entity.indexOf('\n\n');
  if (crlf >= 0 && (lf < 0 || crlf < lf)) {
    return (entity.substring(0, crlf), entity.substring(crlf + 4));
  }
  if (lf >= 0) return (entity.substring(0, lf), entity.substring(lf + 2));
  return (entity, '');
}

void _walk(MimeHeaders h, String body, _Parts out, int depth) {
  if (depth > _maxDepth) return;
  final ct = MimeValue.parse(h['content-type']);
  final type = ct.value.isEmpty ? 'text/plain' : ct.value;
  if (type.startsWith('multipart/')) {
    final b = ct.params['boundary'];
    if (b == null || b.isEmpty) return;
    for (final part in _split(body, b)) {
      final (hb, pb) = _cut(part);
      _walk(MimeHeaders.parse(hb), pb, out, depth + 1);
    }
    return;
  }
  if (type == 'message/external-body' &&
      ct.params['access-type'] == 'x-xprs-file') {
    final (phantom, _) = _cut(body);
    final inner = MimeValue.parse(MimeHeaders.parse(phantom)['content-type']);
    out.attachments.add(EmailAttachmentRef(
      name: ct.params['name'] ?? 'file',
      size: int.tryParse(ct.params['size'] ?? '') ?? 0,
      file: ct.params['file'] ?? '',
      sha256: (ct.params['sha256'] ?? '').toLowerCase(),
      type: inner.value.isEmpty ? 'application/octet-stream' : inner.value,
    ));
    return;
  }
  final disposition = MimeValue.parse(h['content-disposition']).value;
  if (disposition == 'attachment') return;
  if (type != 'text/plain' && type != 'text/html') return;
  final bytes = mimeDecodeBody(body, h['content-transfer-encoding']);
  final text = mimeCharsetDecode(bytes, ct.params['charset']) ??
      utf8.decode(bytes, allowMalformed: true);
  if (type == 'text/plain') {
    out.text ??= text.replaceAll('\r\n', '\n').trimRight();
  } else {
    out.html ??= text;
  }
}

/// The parts between `--boundary` lines, without the preamble and epilogue.
List<String> _split(String body, String boundary) {
  final out = <String>[];
  final lines = body.split('\n');
  final open = '--$boundary', close = '--$boundary--';
  StringBuffer? cur;
  for (final raw in lines) {
    final line = raw.endsWith('\r') ? raw.substring(0, raw.length - 1) : raw;
    final t = line.trimRight();
    if (t == open || t == close) {
      if (cur != null) {
        var s = cur.toString();
        // The line break before a delimiter belongs to it (RFC 2046 5.1.1).
        if (s.endsWith('\r\n')) {
          s = s.substring(0, s.length - 2);
        } else if (s.endsWith('\n')) {
          s = s.substring(0, s.length - 1);
        }
        out.add(s);
      }
      if (t == close) return out;
      cur = StringBuffer();
      continue;
    }
    cur?.write('$raw\n');
  }
  return out;
}
