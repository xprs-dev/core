/// A mail about to leave for another domain: its headers written again by
/// the gateway. The mail was composed on a device the gateway does not
/// control, so it is trusted for what it says and never for who says it: a
/// second `From:`, a `Sender:`, a `Reply-To:` or a `Bcc:` put in there would
/// speak in the name of the domain. Only the headers listed go through.
///
/// Pure.
library;

import 'dart:convert';

const Set<String> _through = {
  'subject',
  'date',
  'in-reply-to',
  'references',
  'content-type',
  'content-transfer-encoding',
  'content-language',
};

final RegExp _field = RegExp(r'^([!-9;-~]+):');

/// The header block for the mail whose own is [head] (without the blank
/// line that ends it), from [from] to [to], named [id] at [domain]. Ends
/// with that blank line. [encoding] is the transfer encoding of a body
/// that was written again.
String emailOutHead(String head,
    {required String from,
    required String to,
    required String id,
    required String domain,
    String? encoding}) {
  final fields = <String>[];
  for (final line in head.split(RegExp(r'\r\n|\r|\n'))) {
    if (line.isEmpty) break;
    if (line.startsWith(' ') || line.startsWith('\t')) {
      if (fields.isNotEmpty) fields.last += '\r\n$line';
    } else {
      fields.add(line);
    }
  }
  final seen = <String>{if (encoding != null) 'content-transfer-encoding'};
  final out = StringBuffer()
    // In brackets: a bare address in `To:` counts as spam with some filters.
    ..write('From: ${from.substring(0, from.indexOf('@')).toUpperCase()} '
        '<$from>\r\n')
    ..write('To: <$to>\r\n')
    ..write('Message-ID: <$id@$domain>\r\n')
    ..write('MIME-Version: 1.0\r\n');
  if (encoding != null) {
    out.write('Content-Transfer-Encoding: $encoding\r\n');
  }
  for (final f in fields) {
    final name = _field.firstMatch(f)?.group(1)!.toLowerCase();
    if (name == null || !_through.contains(name) || !seen.add(name)) continue;
    out.write('$f\r\n');
  }
  out.write('\r\n');
  return out.toString();
}

/// The body of a mail that is one text in base64 (what the app wrote until
/// 2026-12-22), decoded; null for any other mail.
String? emailPlainOf(String head, String body) {
  final h = head.replaceAll(RegExp(r'\r?\n[ \t]+'), ' ').toLowerCase();
  if (!RegExp(r'^content-type: *text/plain; *charset="?utf-8', multiLine: true)
          .hasMatch(h) ||
      !RegExp(r'^content-transfer-encoding: *base64', multiLine: true)
          .hasMatch(h)) {
    return null;
  }
  try {
    return utf8.decode(base64.decode(body.replaceAll(RegExp(r'\s'), '')));
  } catch (_) {
    return null;
  }
}

/// Bytes of a mail made safe for DATA (RFC 5321 2.3.8, 4.5.2), fed in
/// pieces: every line break becomes CRLF, whatever it was, and a line that
/// starts with a dot gets a second one. A lone LF or CR passed on as it was
/// lets a mail carry a hidden end and a second, forged mail after it (SMTP
/// smuggling).
class EmailDotStuffer {
  /// [dots] false only makes the line breaks whole.
  EmailDotStuffer({this.dots = true});
  final bool dots;
  bool _start = true;
  bool _cr = false;

  List<int> add(List<int> bytes) {
    final out = <int>[];
    for (final c in bytes) {
      if (c == 10 && _cr) {
        _cr = false; // the LF of a CRLF already written
        continue;
      }
      _cr = c == 13;
      if (c == 13 || c == 10) {
        out
          ..add(13)
          ..add(10);
        _start = true;
        continue;
      }
      if (dots && _start && c == 0x2e) out.add(0x2e);
      _start = false;
      out.add(c);
    }
    return out;
  }

  /// What ends the mail: the line finished, and the dot.
  List<int> close() => [if (!_start) ...[13, 10], 0x2e, 13, 10];
}
