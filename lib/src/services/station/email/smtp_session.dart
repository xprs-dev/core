/// One SMTP conversation (RFC 5321), receiving only: the commands, their
/// order, the limits and the replies. No sockets here: the listener feeds
/// it lines and writes what it says, so a whole conversation is a unit test.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'email_address.dart';

/// What the session needs from the gateway.
abstract class SmtpHost {
  /// This server name, for the greeting and EHLO.
  String get hostname;

  /// The domains mail is taken for (`xprs.chat`), lower case.
  Set<String> get domains;

  /// The callsign `<local>@<domain>` names, when it is somebody mail can
  /// be sealed to; null otherwise.
  String? recipient(String local);

  /// Whether this connection may ask about one more recipient; each ask
  /// counts, or a stranger reads the callsign directory out of the replies.
  bool mayAsk();

  /// Whether STARTTLS can be offered on this connection now.
  bool get tlsOffered;

  /// Open the place the mail is written to.
  FutureOr<void> beginData();

  /// One line of the mail, line break included, already unstuffed.
  void dataLine(Uint8List line);

  /// The mail is complete: take it. Returns the reply line.
  Future<String> endData(String envelopeFrom, Map<String, String> rcpts);

  /// The mail is dropped (too big, connection gone, RSET).
  FutureOr<void> abortData();
}

class SmtpSession {
  SmtpSession(this.host, this.say, {this.maxBytes = 10 * 1024 * 1024});

  final SmtpHost host;

  /// Write one reply line (without the line break).
  final void Function(String line) say;

  final int maxBytes;

  /// At most this many recipients in one mail.
  static const int maxRcpts = 10;

  /// After this many refused commands the connection is closed.
  static const int maxErrors = 10;

  bool _helo = false;
  String? _from;
  final Map<String, String> _rcpts = {}; // address -> callsign
  bool _inData = false;
  int _dataBytes = 0;
  bool _tooBig = false;
  bool _bareLf = false; // a line of this mail ended in a lone LF
  bool _lastBare = false; // the last one did
  int _errors = 0;

  /// Set when the session wants the connection upgraded to TLS (after the
  /// 220 went out) or closed.
  bool wantsTls = false;
  bool wantsClose = false;

  /// True between DATA and the closing dot: lines are the mail.
  bool get inData => _inData;

  void greet() => say('220 ${host.hostname} ESMTP XPRS');

  /// After TLS is up: RFC 3207 4.2, the client starts again from EHLO.
  void tlsStarted() {
    wantsTls = false;
    _reset();
    _helo = false;
  }

  void _reset() {
    _from = null;
    _rcpts.clear();
  }

  void _refuse(String line) {
    say(line);
    if (++_errors >= maxErrors) {
      say('421 4.7.0 too many errors');
      wantsClose = true;
    }
  }

  /// One line from the client, without its line break; [crlf] says it had
  /// the whole one.
  Future<void> feed(Uint8List line, {bool crlf = true}) async {
    if (_inData) {
      if (!crlf) _bareLf = true;
      return _data(line, crlf);
    }
    final text = latin1.decode(line);
    final sp = text.indexOf(' ');
    final verb = (sp < 0 ? text : text.substring(0, sp)).toUpperCase();
    final arg = sp < 0 ? '' : text.substring(sp + 1).trim();
    switch (verb) {
      case 'EHLO':
        _helo = true;
        _reset();
        final lines = [
          host.hostname,
          'PIPELINING',
          'SIZE $maxBytes',
          '8BITMIME',
          'ENHANCEDSTATUSCODES',
          if (host.tlsOffered) 'STARTTLS',
        ];
        for (var i = 0; i < lines.length; i++) {
          say('250${i == lines.length - 1 ? ' ' : '-'}${lines[i]}');
        }
      case 'HELO':
        _helo = true;
        _reset();
        say('250 ${host.hostname}');
      case 'STARTTLS':
        if (!host.tlsOffered) return _refuse('454 4.7.0 TLS not available');
        say('220 2.0.0 ready to start TLS');
        wantsTls = true;
      case 'MAIL':
        if (!_helo) return _refuse('503 5.5.1 EHLO first');
        if (_from != null) return _refuse('503 5.5.1 nested MAIL');
        final m = RegExp(r'^FROM:\s*<([^>]*)>(.*)$', caseSensitive: false)
            .firstMatch(arg);
        if (m == null) return _refuse('501 5.5.4 MAIL FROM:<address>');
        final size = RegExp(r'SIZE=(\d+)', caseSensitive: false)
            .firstMatch(m.group(2)!);
        if (size != null && (int.tryParse(size.group(1)!) ?? 0) > maxBytes) {
          return _refuse('552 5.3.4 message too big');
        }
        _from = m.group(1)!.trim();
        say('250 2.1.0 OK');
      case 'RCPT':
        if (_from == null) return _refuse('503 5.5.1 MAIL first');
        final m = RegExp(r'^TO:\s*<([^>]*)>', caseSensitive: false)
            .firstMatch(arg);
        if (m == null) return _refuse('501 5.5.4 RCPT TO:<address>');
        final addr = xprsEmailAddress(m.group(1)!);
        if (addr == null) return _refuse('501 5.1.3 bad address');
        final at = addr.lastIndexOf('@');
        if (!host.domains.contains(addr.substring(at + 1))) {
          return _refuse('550 5.7.1 relaying denied');
        }
        if (_rcpts.length >= maxRcpts) {
          // The rest comes in another mail (RFC 5321 4.5.3.1.10): no fault.
          return say('452 4.5.3 too many recipients');
        }
        if (!host.mayAsk()) {
          return _refuse('452 4.7.1 too many recipients, try again later');
        }
        final call = host.recipient(addr.substring(0, at));
        if (call == null) return _refuse('550 5.1.1 no such callsign here');
        _rcpts[addr] = call;
        say('250 2.1.5 OK');
      case 'DATA':
        if (_from == null || _rcpts.isEmpty) {
          return _refuse('503 5.5.1 RCPT first');
        }
        await host.beginData();
        _inData = true;
        _dataBytes = 0;
        _tooBig = false;
        _bareLf = _lastBare = false;
        say('354 end with <CRLF>.<CRLF>');
      case 'RSET':
        _reset();
        say('250 2.0.0 OK');
      case 'NOOP':
        say('250 2.0.0 OK');
      case 'VRFY':
        say('252 2.5.0 send some mail, it will be tried');
      case 'QUIT':
        say('221 2.0.0 bye');
        wantsClose = true;
      default:
        _refuse('500 5.5.2 not understood');
    }
  }

  static final Uint8List _crlf = Uint8List.fromList([13, 10]);

  Future<void> _data(Uint8List line, bool crlf) async {
    // Only CRLF . CRLF ends a mail. A dot on a line ended by a lone LF is
    // how one mail hides a second behind itself (SMTP smuggling).
    if (crlf && !_lastBare && line.length == 1 && line[0] == 0x2e) {
      _inData = false;
      final from = _from ?? '';
      final rcpts = Map<String, String>.of(_rcpts);
      _reset();
      if (_tooBig) {
        await host.abortData();
        say('552 5.3.4 message too big');
        return;
      }
      if (_bareLf) {
        await host.abortData();
        say('550 5.5.2 lines end with CRLF');
        return;
      }
      say(await host.endData(from, rcpts));
      return;
    }
    _lastBare = !crlf;
    // RFC 5321 4.5.2: a leading dot was doubled by the sender.
    final body = line.isNotEmpty && line[0] == 0x2e ? line.sublist(1) : line;
    _dataBytes += body.length + 2;
    if (_dataBytes > maxBytes) {
      _tooBig = true;
      return;
    }
    host.dataLine(Uint8List.fromList([...body, ..._crlf]));
  }

  /// The connection went away: drop a half-written mail.
  Future<void> closed() async {
    if (_inData) {
      _inData = false;
      await host.abortData();
    }
  }
}
