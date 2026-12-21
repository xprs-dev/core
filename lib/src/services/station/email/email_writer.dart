/// The e-mail gateway writing out: a message an XPRS person addressed to an
/// e-mail address, sealed to this gateway and naming it in `relay:`
/// (XPRS.md 3.2, 9.11.5; docs/plan-email.md), becomes a mail.
///
/// - Opened with this gateway key against the writer key: only the writer
///   could have sealed it, so the opening is the proof of who wrote it, as
///   for any sealed message. The writer must be in the callsign directory.
/// - One packet only: a part of a split message is not written out.
/// - The mail is `From: <callsign>@<first domain>`. Its first line is the
///   subject when a blank line follows it, as the gateway writes mail in.
/// - Delivered inside XPRS when the address is at a domain of this gateway
///   (no SMTP), otherwise by [send]: `mock` records it and delivers nothing
///   (for tests), `off` takes nothing.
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
import '../../xprs/xprs_vocab.dart' show xprsParseTs;
import 'email_address.dart';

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
  });

  /// The XPRS identifier of the message it was written from.
  final String id;
  final String from;
  final String to;
  final String subject;
  final String text;

  /// The mail, as it would cross SMTP.
  final String mime;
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
        'mime': mime,
      };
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

  /// [p] (one of [isOurs]) opened and, when whole, written as a mail; null
  /// while parts are missing, already written, or not openable.
  EmailOut? take(XprsPacket p) {
    final writer = NostrCrypto.bareCallsign(p['f'] ?? '');
    final to = xprsEmailAddress(p['d'] ?? '');
    if (to == null || writer.isEmpty || writer.contains('@')) return null;
    final key = keyFor(writer);
    final d = gatewayScalar();
    if (key == null || d == null) {
      unopened++;
      return null;
    }
    final clear = _open(p['x'], d, key);
    if (clear == null) {
      unopened++;
      return null;
    }
    opened++;
    final whole = p.without(const {'x', 'sig', 'via'}).with_('m', clear);
    final id = xprsIdentifier(whole);
    if (!_done.add(id)) return null;
    if (_done.length > _maxDone) _done.remove(_done.first);
    final text = whole['m'] ?? '';
    final (subject, body) = _subjectOf(text);
    final from = '${writer.toLowerCase()}@${domains.first}';
    final now = _nowMs();
    return EmailOut(
      id: id,
      from: from,
      to: to,
      subject: subject,
      text: body,
      mime: _mime(from, to, subject, body,
          id: id, tsMs: (xprsParseTs(p['ts']) ?? now ~/ 1000) * 1000),
      atMs: now,
      how: domains.contains(to.substring(to.indexOf('@') + 1)) ? 'inside' : '',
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

  /// The first line is the subject when a blank line follows it.
  static (String, String) _subjectOf(String text) {
    final t = text.replaceAll('\r\n', '\n');
    final cut = t.indexOf('\n\n');
    if (cut > 0 && !t.substring(0, cut).contains('\n') && cut <= 200) {
      return (t.substring(0, cut).trim(), t.substring(cut + 2));
    }
    return ('', t);
  }

  String _mime(String from, String to, String subject, String body,
      {required String id, required int tsMs}) {
    final date = _rfc2822(DateTime.fromMillisecondsSinceEpoch(tsMs, isUtc: true));
    final b = StringBuffer()
      ..write('From: $from\r\n')
      ..write('To: $to\r\n')
      ..write('Subject: ${_encodeWord(subject)}\r\n')
      ..write('Date: $date\r\n')
      ..write('Message-ID: <$id.$tsMs@${domains.first}>\r\n')
      ..write('MIME-Version: 1.0\r\n')
      ..write('Content-Type: text/plain; charset=utf-8\r\n')
      ..write('Content-Transfer-Encoding: base64\r\n')
      ..write('\r\n');
    final enc = base64.encode(utf8.encode(body.replaceAll('\n', '\r\n')));
    for (var i = 0; i < enc.length; i += 76) {
      b.write(enc.substring(i, i + 76 > enc.length ? enc.length : i + 76));
      b.write('\r\n');
    }
    return b.toString();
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

/// A mail as a mail program would write it: plain text, optionally an HTML
/// alternative, and attachments (`(name, type, base64)`). For the test API
/// and the tests: what arrives from outside.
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
  final now = DateTime.fromMillisecondsSinceEpoch(
      nowMs ?? DateTime.now().millisecondsSinceEpoch,
      isUtc: true);
  final id = '${now.microsecondsSinceEpoch.toRadixString(36)}'
      '.${text.hashCode.toUnsigned(32).toRadixString(36)}';
  String b64Lines(List<int> bytes) {
    final enc = base64.encode(bytes);
    final b = StringBuffer();
    for (var i = 0; i < enc.length; i += 76) {
      b.write(enc.substring(i, i + 76 > enc.length ? enc.length : i + 76));
      b.write('\r\n');
    }
    return b.toString();
  }

  String textPart(String type, String body) =>
      'Content-Type: $type; charset=utf-8\r\n'
      'Content-Transfer-Encoding: base64\r\n\r\n'
      '${b64Lines(utf8.encode(body.replaceAll('\n', '\r\n')))}';

  final head = StringBuffer()
    ..write('From: $from\r\n')
    ..write('To: $to\r\n')
    ..write('Subject: ${EmailWriter._encodeWord(subject)}\r\n')
    ..write('Date: ${EmailWriter._rfc2822(now)}\r\n')
    ..write('Message-ID: <$id@$domain>\r\n')
    ..write('MIME-Version: 1.0\r\n');
  final body = html == null
      ? textPart('text/plain', text)
      : 'Content-Type: multipart/alternative; boundary="alt-$id"\r\n\r\n'
          '--alt-$id\r\n${textPart('text/plain', text)}'
          '--alt-$id\r\n${textPart('text/html', html)}'
          '--alt-$id--\r\n';
  if (attachments.isEmpty) return '$head$body';
  final b = StringBuffer('$head'
      'Content-Type: multipart/mixed; boundary="mix-$id"\r\n\r\n'
      '--mix-$id\r\n$body');
  for (final (name, type, data) in attachments) {
    b
      ..write('--mix-$id\r\n')
      ..write('Content-Type: $type; name="$name"\r\n')
      ..write('Content-Disposition: attachment; filename="$name"\r\n')
      ..write('Content-Transfer-Encoding: base64\r\n\r\n')
      ..write(b64Lines(base64.decode(data)));
  }
  b.write('--mix-$id--\r\n');
  return b.toString();
}
