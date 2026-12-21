/// What an e-mail gateway reads of a mail (docs/plan-email.md): header
/// fields, content types, encoded words, transfer encodings, dates. Pure.
///
/// The gateway is a dumb station: it reads the headers it routes and warns
/// by (`From:`, `Subject:`, `Date:`, `Message-ID:`, the content type), and
/// it cuts the mail at its MIME parts (email_split_io.dart). It never turns
/// HTML into text and never cuts quoted replies: what the mail says is the
/// client's to show.
library;

import 'dart:convert';
import 'dart:typed_data';

/// The header fields of one entity, names in lower case, values unfolded.
class MimeHeaders {
  MimeHeaders(this.fields);

  final List<MapEntry<String, String>> fields;

  /// The first value of [name], or null.
  String? operator [](String name) {
    final n = name.toLowerCase();
    for (final f in fields) {
      if (f.key == n) return f.value;
    }
    return null;
  }

  static MimeHeaders parse(String block) {
    final out = <MapEntry<String, String>>[];
    String? name;
    final value = StringBuffer();
    void flush() {
      if (name != null) out.add(MapEntry(name!, value.toString().trim()));
      name = null;
      value.clear();
    }

    for (final raw in block.split('\n')) {
      final line = raw.endsWith('\r') ? raw.substring(0, raw.length - 1) : raw;
      if (line.isEmpty) continue;
      if ((line.startsWith(' ') || line.startsWith('\t')) && name != null) {
        value.write(' ');
        value.write(line.trim());
        continue;
      }
      final colon = line.indexOf(':');
      if (colon <= 0) continue;
      flush();
      name = line.substring(0, colon).trim().toLowerCase();
      value.write(line.substring(colon + 1));
    }
    flush();
    return MimeHeaders(out);
  }
}

/// A content type or disposition: the value and its parameters.
class MimeValue {
  MimeValue(this.value, this.params);

  /// In lower case: `text/plain`, `attachment`.
  final String value;

  /// Names in lower case, values unquoted and decoded (RFC 2231, 2047).
  final Map<String, String> params;

  static MimeValue parse(String? header) {
    if (header == null || header.trim().isEmpty) return MimeValue('', {});
    final parts = _splitParams(header);
    final params = <String, String>{};
    for (final p in parts.skip(1)) {
      final eq = p.indexOf('=');
      if (eq <= 0) continue;
      var k = p.substring(0, eq).trim().toLowerCase();
      var v = p.substring(eq + 1).trim();
      if (v.length >= 2 && v.startsWith('"') && v.endsWith('"')) {
        v = v.substring(1, v.length - 1).replaceAll(r'\"', '"');
      }
      if (k.endsWith('*')) {
        // RFC 2231: charset'language'percent-encoded.
        k = k.substring(0, k.length - 1);
        final q = v.split("'");
        if (q.length == 3) {
          final bytes = _percentDecode(q[2]);
          v = mimeCharsetDecode(bytes, q[0]) ?? latin1.decode(bytes);
        }
      } else {
        v = mimeDecodeWords(v);
      }
      params[k] = v;
    }
    return MimeValue(parts.first.trim().toLowerCase(), params);
  }

  static List<String> _splitParams(String s) {
    final out = <String>[];
    final cur = StringBuffer();
    var quoted = false;
    for (var i = 0; i < s.length; i++) {
      final c = s[i];
      if (c == '"') quoted = !quoted;
      if (c == ';' && !quoted) {
        out.add(cur.toString());
        cur.clear();
      } else {
        cur.write(c);
      }
    }
    out.add(cur.toString());
    return out;
  }

  static Uint8List _percentDecode(String s) {
    final out = <int>[];
    for (var i = 0; i < s.length; i++) {
      if (s[i] == '%' && i + 2 < s.length) {
        final v = int.tryParse(s.substring(i + 1, i + 3), radix: 16);
        if (v != null) {
          out.add(v);
          i += 2;
          continue;
        }
      }
      out.add(s.codeUnitAt(i) & 0xff);
    }
    return Uint8List.fromList(out);
  }
}

/// [bytes] in [charset] as text, or null for a charset this gateway does not
/// read (the mail then travels whole, as its file, for the client).
String? mimeCharsetDecode(List<int> bytes, String? charset) {
  switch ((charset ?? 'us-ascii').trim().toLowerCase()) {
    case 'utf-8':
    case 'utf8':
      return utf8.decode(bytes, allowMalformed: true);
    case 'us-ascii':
    case 'ascii':
    case 'iso-8859-1':
    case 'latin1':
    case 'latin-1':
      return latin1.decode(bytes);
    default:
      return null;
  }
}

final RegExp _encodedWord =
    RegExp(r'=\?([^?\s]+)\?([bBqQ])\?([^?\s]*)\?=');

/// A header value with its RFC 2047 encoded words decoded
/// (`=?utf-8?B?...?=`). Whitespace between two encoded words goes, as the
/// RFC says; a word in a charset this gateway does not read stays as it is.
String mimeDecodeWords(String v) {
  if (!v.contains('=?')) return v;
  final out = StringBuffer();
  var at = 0;
  var lastWasWord = false;
  for (final m in _encodedWord.allMatches(v)) {
    final between = v.substring(at, m.start);
    if (!(lastWasWord && between.trim().isEmpty)) out.write(between);
    final decoded = _decodeWord(m.group(1)!, m.group(2)!, m.group(3)!);
    out.write(decoded ?? m.group(0));
    lastWasWord = decoded != null;
    at = m.end;
  }
  out.write(v.substring(at));
  return out.toString();
}

String? _decodeWord(String charset, String enc, String text) {
  List<int> bytes;
  try {
    if (enc.toLowerCase() == 'b') {
      bytes = _base64(text);
    } else {
      bytes = _qp(text.replaceAll('_', ' '), header: true);
    }
  } catch (_) {
    return null;
  }
  // RFC 2231 allows charset*language.
  return mimeCharsetDecode(bytes, charset.split('*').first);
}

Uint8List _base64(String s) {
  final clean = s.replaceAll(RegExp(r'[^A-Za-z0-9+/]'), '');
  final pad = (4 - clean.length % 4) % 4;
  if (pad == 3) return base64.decode(clean.substring(0, clean.length - 1));
  return base64.decode(clean + '=' * pad);
}

Uint8List _qp(String s, {bool header = false}) {
  final out = <int>[];
  for (var i = 0; i < s.length; i++) {
    final c = s.codeUnitAt(i);
    if (c == 0x3d /* = */) {
      if (i + 1 < s.length && (s[i + 1] == '\n' || s[i + 1] == '\r')) {
        // Soft line break.
        i++;
        if (s[i] == '\r' && i + 1 < s.length && s[i + 1] == '\n') i++;
        continue;
      }
      if (i + 2 < s.length) {
        final v = int.tryParse(s.substring(i + 1, i + 3), radix: 16);
        if (v != null) {
          out.add(v);
          i += 2;
          continue;
        }
      }
    }
    out.add(c & 0xff);
  }
  return Uint8List.fromList(out);
}

/// The bytes of a part body under its `Content-Transfer-Encoding`.
Uint8List mimeDecodeBody(String bodyLatin1, String? cte) {
  switch ((cte ?? '').trim().toLowerCase()) {
    case 'base64':
      return _base64(bodyLatin1);
    case 'quoted-printable':
      return _qp(bodyLatin1);
    default:
      return Uint8List.fromList(latin1.encode(bodyLatin1));
  }
}

/// A file extension for a MIME type, for a part that names no file.
String emailExtForType(String type) {
  switch (type) {
    case 'application/pdf':
      return 'pdf';
    case 'image/jpeg':
      return 'jpg';
    case 'image/png':
      return 'png';
    case 'image/gif':
      return 'gif';
    case 'message/rfc822':
      return 'eml';
    case 'text/calendar':
      return 'ics';
    default:
      return 'bin';
  }
}

/// The instant in a `Date:` header (RFC 5322 3.3), or null.
DateTime? emailParseDate(String? v) {
  if (v == null) return null;
  final m = RegExp(
          r'(\d{1,2})\s+([A-Za-z]{3})\s+(\d{2,4})\s+(\d{1,2}):(\d{2})(?::(\d{2}))?\s*([+-]\d{4}|[A-Za-z]{1,5})?')
      .firstMatch(v);
  if (m == null) return null;
  const months = [
    'jan', 'feb', 'mar', 'apr', 'may', 'jun',
    'jul', 'aug', 'sep', 'oct', 'nov', 'dec'
  ];
  final month = months.indexOf(m.group(2)!.toLowerCase()) + 1;
  if (month == 0) return null;
  var year = int.parse(m.group(3)!);
  if (year < 100) year += year < 50 ? 2000 : 1900;
  final t = DateTime.utc(year, month, int.parse(m.group(1)!),
      int.parse(m.group(4)!), int.parse(m.group(5)!),
      int.parse(m.group(6) ?? '0'));
  final zone = (m.group(7) ?? '').toUpperCase();
  var offsetMin = 0;
  if (zone.startsWith('+') || zone.startsWith('-')) {
    final hh = int.parse(zone.substring(1, 3));
    final mm = int.parse(zone.substring(3, 5));
    offsetMin = (hh * 60 + mm) * (zone.startsWith('-') ? -1 : 1);
  } else {
    const named = {
      'EST': -300, 'EDT': -240, 'CST': -360, 'CDT': -300,
      'MST': -420, 'MDT': -360, 'PST': -480, 'PDT': -420,
    };
    offsetMin = named[zone] ?? 0;
  }
  return t.subtract(Duration(minutes: offsetMin));
}

/// Quoted-printable bytes of one line (no line break), for a decoder that
/// works line by line.
Uint8List mimeQpLine(String line) => _qp(line);
