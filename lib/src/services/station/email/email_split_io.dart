/// Cutting a mail at its MIME parts and sealing it, streamed from disk
/// (docs/plan-email.md).
///
/// A server may have little memory, so no mail is ever whole on the heap:
///
/// 1. **Split, once per mail.** The spooled mail is read line by line. The
///    mail without its attachments goes to a template file, each attachment
///    (decoded from base64 or quoted-printable) to a file of its own, its
///    SHA-256 taken on the way.
/// 2. **Seal, once per recipient.** Each attachment file is encrypted to a
///    sealed file; the template is encrypted to the sealed mail, each
///    attachment replaced by its external-body stub as it streams past.
///
/// Memory held: a line (at most [_maxLine]) and a header block (at most
/// [_maxHeaders]), whatever the size of the mail. Runs on a worker
/// (email_listener_io.dart); the stored files are read in pieces by the
/// listener.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:hex/hex.dart';
import 'package:pointycastle/export.dart';
import 'package:reticulum/reticulum.dart';

import '../../../util/digest_sink.dart';
import 'email_address.dart';
import 'email_gateway.dart';
import 'email_mime.dart';

const int _maxLine = 64 * 1024;
const int _maxHeaders = 256 * 1024;
const int _maxDepth = 12;
const int _maxAttachments = 100;

/// A text mail up to this size may go as words; larger is a file anyway
/// (one sealed packet holds far less).
const int _maxWords = 16 * 1024;

/// Read the mail at [path], seal it for [to], and say what to keep and
/// hand on. Temporary files go in [workDir] (the caller removes it).
///
/// The same cut serves mail going out (xprs_email_sender.dart): the
/// writer seals for the gateway ([to] is the gateway, [gatewayScalar] the
/// writer key), [asFile] always, and [close] finishes the notice as the
/// writer packet (`f:` the writer, `relay:` the gateway, signed).
/// [vettedFrom] is the sender a check at the door already settled.
Future<EmailPrepared> emailPrepareFile({
  required String path,
  required String workDir,
  required String envelopeFrom,
  required List<EmailRecipient> to,
  required BigInt gatewayScalar,
  required String gatewayName,
  required int nowMs,
  bool asFile = false,
  String? vettedFrom,
  EmailClose? close,
}) async {
  await Directory(workDir).create(recursive: true);
  final split = _Split(workDir);
  await split.run(path);
  final top = split.top ?? MimeHeaders(const []);
  // A mail from outside is from the address that was checked at the door,
  // never from another reading of it.
  final from = vettedFrom ??
      xprsEmailFromHeader(top['from'] ?? '') ??
      xprsEmailAddress(envelopeFrom);
  if (from == null) {
    return EmailPrepared(refusal: '550 5.1.7 no sender address XPRS can carry');
  }
  final subject = mimeDecodeWords(top['subject'] ?? '').trim();
  final words = split.words();

  final out = <EmailForRecipient>[];
  var asWords = false;
  for (var ri = 0; ri < to.length; ri++) {
    final r = to[ri];
    final pub = Uint8List.fromList(HEX.decode(r.pubHex));
    final head = emailHead(
      from: from,
      to: r.callsign,
      date: emailParseDate(top['date']),
      messageId: top['message-id'] ?? '',
      fallbackId: split.digest,
      nowMs: nowMs,
    );
    if (words != null && !asFile) {
      final text = subject.isEmpty ? words : '$subject\n\n$words';
      final wires =
          emailSealedParts(head, text, gatewayScalar, pub, gatewayName);
      if (wires != null) {
        out.add(EmailForRecipient(r.callsign, wires, const []));
        asWords = true;
        continue;
      }
    }
    final shared = XprsCrypto.ecdhShared(gatewayScalar, pub);
    if (shared == null) {
      return EmailPrepared(refusal: '451 4.3.0 could not seal the mail');
    }
    final files = <EmailFile>[];
    final stubs = <String>[];
    for (var i = 0; i < split.atts.length; i++) {
      final a = split.atts[i];
      final (key, iv) = emailAttachmentKey(shared, a.sha);
      final ext = emailExtOf(a.name);
      final sealedPath = '$workDir/r$ri-a$i';
      final f = _HashedFile(sealedPath);
      final cbc = _Cbc(key, iv, f.add);
      await for (final chunk in File(a.path).openRead()) {
        cbc.add(chunk);
        await f.breathe();
      }
      cbc.close();
      final sha = await f.close();
      final token = emailToken(sha, ext);
      files.add(EmailFile(sealedPath, ext, a.name, token, f.size));
      stubs.add(emailAttachmentStub(
        name: a.name,
        size: a.size,
        fileToken: token,
        plainSha256Hex: emailHex(a.sha),
        contentHeaders: a.contentHeaders,
      ));
    }
    final mailPath = '$workDir/r$ri-mail';
    final f = _HashedFile(mailPath);
    final iv = Uint8List.fromList(
        List.generate(16, (_) => _rng.nextInt(256)));
    f.add(iv);
    final cbc = _Cbc(shared, iv, f.add);
    await for (final line in _lines(split.templatePath)) {
      final at = _markerIndex(line);
      if (at != null && at < stubs.length) {
        cbc.add(latin1.encode(stubs[at]));
      } else {
        cbc.add(line);
      }
      await f.breathe();
    }
    cbc.close();
    final mailToken = emailToken(await f.close(), 'eml');
    files.insert(0, EmailFile(mailPath, 'eml', 'mail.eml', mailToken, f.size));
    final notice = emailNotice(
      // The field holds `<sha>.<ext>` (XPRS.md 7.7), not the token.
      head.with_('file', mailToken.substring(5)).with_('size', '${f.size}'),
      subject,
      [for (final a in split.atts) (a.name, a.size)],
      gatewayScalar,
      pub,
      gatewayName,
      close: close,
    );
    if (notice == null) {
      return EmailPrepared(refusal: '451 4.3.0 could not seal the mail');
    }
    out.add(EmailForRecipient(r.callsign, notice, files));
  }
  return EmailPrepared(
    from: from,
    out: out,
    attachments: split.atts.length,
    asWords: asWords,
  );
}

final Random _rng = Random.secure();

/// Lines of a file, each with its line break; a line longer than
/// [_maxLine] comes in pieces.
Stream<Uint8List> _lines(String path) async* {
  var carry = Uint8List(0);
  await for (final chunk in File(path).openRead()) {
    final data = carry.isEmpty
        ? (chunk is Uint8List ? chunk : Uint8List.fromList(chunk))
        : ((BytesBuilder(copy: false)
              ..add(carry)
              ..add(chunk))
            .takeBytes());
    var start = 0;
    for (var i = 0; i < data.length; i++) {
      if (data[i] == 10) {
        yield Uint8List.sublistView(data, start, i + 1);
        start = i + 1;
      }
    }
    if (data.length - start > _maxLine) {
      yield Uint8List.sublistView(data, start);
      start = data.length;
    }
    carry = Uint8List.sublistView(data, start);
  }
  if (carry.isNotEmpty) yield carry;
}

/// [line] without its line break, and the line break.
(Uint8List, Uint8List) _cutEol(Uint8List line) {
  var end = line.length;
  if (end > 0 && line[end - 1] == 10) end--;
  if (end > 0 && line[end - 1] == 13) end--;
  return (
    Uint8List.sublistView(line, 0, end),
    Uint8List.sublistView(line, end)
  );
}

Uint8List _marker(int i) =>
    Uint8List.fromList(latin1.encode('\x00XPRS-ATTACHMENT-$i\x00\r\n'));

int? _markerIndex(Uint8List line) {
  if (line.isEmpty || line[0] != 0) return null;
  final m = RegExp(r'^\x00XPRS-ATTACHMENT-(\d+)\x00')
      .firstMatch(latin1.decode(line));
  return m == null ? null : int.parse(m.group(1)!);
}

class _Attachment {
  _Attachment(this.name, this.contentHeaders, this.path);
  final String name;
  final String contentHeaders;
  final String path;
  int size = 0;
  List<int> sha = const [];
}

enum _State { headers, copy, attach }

class _Split {
  _Split(this.dir) : templatePath = '$dir/template';

  final String dir;
  final String templatePath;
  MimeHeaders? top;
  final List<_Attachment> atts = [];

  /// SHA-256 of the whole mail, its identifier when it names none.
  List<int> digest = const [];

  late _HashedFile _tpl;
  final List<String> _stack = [];
  _State _state = _State.headers;
  final BytesBuilder _head = BytesBuilder(copy: true);
  bool _headOverflow = false;

  // The attachment being written.
  _HashedFile? _att;
  _Decoder? _dec;

  // The words of a plain text mail, while it may still be one.
  BytesBuilder? _words;
  String _wordsCte = '';
  String? _wordsCharset;
  bool _wordsOverflow = false;

  Future<void> run(String path) async {
    _tpl = _HashedFile(templatePath);
    final whole = DigestSink();
    final sha = crypto.sha256.startChunkedConversion(whole);
    await for (final line in _lines(path)) {
      sha.add(line);
      await _line(line);
      await _tpl.breathe();
      await _att?.breathe();
    }
    sha.close();
    digest = whole.value?.bytes ?? const [];
    if (_state == _State.attach) await _endAttachment();
    if (_state == _State.headers) _flushHead();
    await _tpl.close();
  }

  /// The words, when the mail is nothing but plain text this gateway reads.
  String? words() {
    final w = _words;
    if (w == null || _wordsOverflow || atts.isNotEmpty) return null;
    final bytes = mimeDecodeBody(latin1.decode(w.toBytes()), _wordsCte);
    return mimeCharsetDecode(bytes, _wordsCharset)
        ?.replaceAll('\r\n', '\n')
        .trim();
  }

  Future<void> _line(Uint8List line) async {
    final (content, eol) = _cutEol(line);
    if (_stack.isNotEmpty && content.length >= 3 && content[0] == 0x2d) {
      final t = latin1.decode(content).trimRight();
      for (var k = _stack.length - 1; k >= 0; k--) {
        final b = '--${_stack[k]}';
        if (t != b && t != '$b--') continue;
        if (_state == _State.attach) await _endAttachment();
        if (_state == _State.headers) _flushHead();
        _stack.length = k + 1;
        _tpl.add(line);
        if (t == '$b--') {
          _stack.removeLast();
          _state = _State.copy;
        } else {
          _state = _State.headers;
        }
        return;
      }
    }
    switch (_state) {
      case _State.headers:
        if (content.isEmpty) {
          await _entity(line);
        } else if (_head.length + line.length > _maxHeaders) {
          _headOverflow = true;
          _flushHead();
          _tpl.add(line);
          _state = _State.copy;
        } else {
          _head.add(line);
        }
      case _State.copy:
        _tpl.add(line);
        final w = _words;
        if (w != null && !_wordsOverflow) {
          if (w.length + line.length > _maxWords) {
            _wordsOverflow = true;
          } else {
            w.add(line);
          }
        }
      case _State.attach:
        _dec!.line(content, eol);
    }
  }

  void _flushHead() {
    _tpl.add(_head.takeBytes());
  }

  /// The blank line after an entity header block: what is this part?
  Future<void> _entity(Uint8List blank) async {
    final raw = _head.takeBytes();
    final block = latin1.decode(raw);
    final h = MimeHeaders.parse(block);
    final isTop = top == null;
    if (isTop) top = h;
    final ct = MimeValue.parse(h['content-type']);
    final cd = MimeValue.parse(h['content-disposition']);
    final boundary = ct.params['boundary'];
    if (ct.value.startsWith('multipart/') &&
        boundary != null &&
        boundary.isNotEmpty &&
        _stack.length < _maxDepth) {
      _tpl.add(raw);
      _tpl.add(blank);
      _stack.add(boundary);
      _state = _State.copy;
      return;
    }
    if (_isAttachment(ct, cd) && atts.length < _maxAttachments && !_headOverflow) {
      final content = <String>[];
      final other = <String>[];
      for (final l in _headerLines(block)) {
        final low = l.toLowerCase();
        if (low.startsWith('content-transfer-encoding:')) continue;
        (low.startsWith('content-') ? content : other).add(l);
      }
      final name = cd.params['filename'] ??
          ct.params['name'] ??
          'part${atts.length + 1}.${emailExtForType(ct.value)}';
      final a = _Attachment(
          name, content.join('\r\n'), '$dir/plain${atts.length}');
      for (final l in other) {
        _tpl.add(latin1.encode('$l\r\n'));
      }
      _tpl.add(_marker(atts.length));
      atts.add(a);
      final f = _att = _HashedFile(a.path);
      _dec = _Decoder.of(h['content-transfer-encoding'], f.add);
      _state = _State.attach;
      return;
    }
    _tpl.add(raw);
    _tpl.add(blank);
    _state = _State.copy;
    if (isTop &&
        (ct.value.isEmpty || ct.value == 'text/plain') &&
        cd.value != 'attachment') {
      _words = BytesBuilder(copy: true);
      _wordsCte = (h['content-transfer-encoding'] ?? '').trim().toLowerCase();
      _wordsCharset = ct.params['charset'];
    }
  }

  Future<void> _endAttachment() async {
    _dec?.finish();
    _dec = null;
    final f = _att;
    _att = null;
    if (f == null) return;
    final a = atts.last;
    a.sha = await f.close();
    a.size = f.size;
    _state = _State.copy;
  }
}

bool _isAttachment(MimeValue ct, MimeValue cd) {
  if (cd.value == 'attachment') return true;
  final type = ct.value.isEmpty ? 'text/plain' : ct.value;
  if (type.startsWith('multipart/')) return false;
  if (type.startsWith('text/')) return false;
  return true;
}

/// The physical header lines of [block], each with its folded continuation.
List<String> _headerLines(String block) {
  final out = <String>[];
  for (final raw in block.split('\n')) {
    final line = raw.endsWith('\r') ? raw.substring(0, raw.length - 1) : raw;
    if (line.isEmpty) continue;
    if ((line.startsWith(' ') || line.startsWith('\t')) && out.isNotEmpty) {
      out[out.length - 1] = '${out.last}\r\n$line';
    } else {
      out.add(line);
    }
  }
  return out;
}

/// A part body decoded line by line. The line break before a delimiter
/// belongs to the delimiter (RFC 2046 5.1.1), so each decoder holds the
/// last one back until another line comes.
abstract class _Decoder {
  void line(Uint8List content, Uint8List eol);
  void finish();

  static _Decoder of(String? cte, void Function(Uint8List) out) {
    switch ((cte ?? '').trim().toLowerCase()) {
      case 'base64':
        return _B64(out);
      case 'quoted-printable':
        return _Qp(out);
      default:
        return _Same(out);
    }
  }
}

class _B64 implements _Decoder {
  _B64(this.out) {
    _sink = base64.decoder.startChunkedConversion(_ByteOut(out));
  }
  final void Function(Uint8List) out;
  late final StringConversionSink _sink;
  bool _broken = false;
  final StringBuffer _carry = StringBuffer();

  @override
  void line(Uint8List content, Uint8List eol) {
    if (_broken) return;
    final clean = latin1.decode(content).replaceAll(RegExp(r'[^A-Za-z0-9+/=]'), '');
    _carry.write(clean);
    // Whole quanta only, so a line of odd length does not end the input.
    final s = _carry.toString();
    final whole = s.length - s.length % 4;
    if (whole == 0) return;
    _carry.clear();
    _carry.write(s.substring(whole));
    try {
      _sink.add(s.substring(0, whole));
    } catch (_) {
      _broken = true;
    }
  }

  @override
  void finish() {
    if (_broken) return;
    try {
      final rest = _carry.toString();
      if (rest.isNotEmpty) {
        _sink.add(rest + '=' * ((4 - rest.length % 4) % 4));
      }
      _sink.close();
    } catch (_) {}
  }
}

class _Qp implements _Decoder {
  _Qp(this.out);
  final void Function(Uint8List) out;
  bool _newline = false;
  static final Uint8List _crlf = Uint8List.fromList([13, 10]);

  @override
  void line(Uint8List content, Uint8List eol) {
    if (_newline) out(_crlf);
    var s = latin1.decode(content).trimRight();
    final soft = s.endsWith('=');
    if (soft) s = s.substring(0, s.length - 1);
    out(mimeQpLine(s));
    _newline = !soft;
  }

  @override
  void finish() {}
}

class _Same implements _Decoder {
  _Same(this.out);
  final void Function(Uint8List) out;
  Uint8List? _eol;

  @override
  void line(Uint8List content, Uint8List eol) {
    final held = _eol;
    if (held != null && held.isNotEmpty) out(held);
    out(content);
    _eol = eol;
  }

  @override
  void finish() {}
}

class _ByteOut implements Sink<List<int>> {
  _ByteOut(this.out);
  final void Function(Uint8List) out;
  @override
  void add(List<int> data) =>
      out(data is Uint8List ? data : Uint8List.fromList(data));
  @override
  void close() {}
}

/// A file written in order, its SHA-256 and size taken on the way.
class _HashedFile {
  _HashedFile(String path) : _sink = File(path).openWrite() {
    _sha = crypto.sha256.startChunkedConversion(_digest);
  }
  final IOSink _sink;
  final DigestSink _digest = DigestSink();
  late final ByteConversionSink _sha;
  int size = 0;
  int _unflushed = 0;

  void add(List<int> b) {
    if (b.isEmpty) return;
    _sink.add(b);
    _sha.add(b);
    size += b.length;
    _unflushed += b.length;
  }

  /// Let the disk catch up after a megabyte, so the writer never holds
  /// more than that.
  Future<void> breathe() async {
    if (_unflushed < 1024 * 1024) return;
    _unflushed = 0;
    await _sink.flush();
  }

  Future<List<int>> close() async {
    await _sink.close();
    _sha.close();
    return _digest.value?.bytes ?? const [];
  }
}

/// AES-256-CBC with PKCS#7 padding, fed in pieces of any length.
class _Cbc {
  _Cbc(Uint8List key, Uint8List iv, this._out) {
    _c.init(true, ParametersWithIV(KeyParameter(key), iv));
  }
  final CBCBlockCipher _c = CBCBlockCipher(AESEngine());
  final void Function(Uint8List) _out;
  final BytesBuilder _pending = BytesBuilder(copy: true);

  void add(List<int> data) {
    _pending.add(data);
    if (_pending.length < 16) return;
    final all = _pending.takeBytes();
    final full = all.length - all.length % 16;
    final out = Uint8List(full);
    for (var o = 0; o < full; o += 16) {
      _c.processBlock(all, o, out, o);
    }
    _pending.add(Uint8List.sublistView(all, full));
    _out(out);
  }

  void close() {
    final rest = _pending.takeBytes();
    final pad = 16 - rest.length;
    final last = Uint8List(16)
      ..setRange(0, rest.length, rest)
      ..fillRange(rest.length, 16, pad);
    final out = Uint8List(16);
    _c.processBlock(last, 0, out, 0);
    _out(out);
  }
}
