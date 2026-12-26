/*
 * SshConnection -- one SSH connection, server side (RFC 4253, 4252, 4254),
 * only what a terminal needs (app/docs/plan-ssh.md, D2).
 *
 *   transport   curve25519-sha256 key exchange, an ssh-ed25519 host key,
 *               aes256-gcm@openssh.com / aes128-gcm@openssh.com, strict
 *               key exchange (kex-strict-s-v00@openssh.com), rekeying when
 *               the client asks, server-sig-algs for RSA clients
 *   login       publickey (ssh-ed25519, rsa-sha2-256, rsa-sha2-512) and
 *               password, both decided by [SshDoor]
 *   session     one or more `session` channels: pty-req, window-change,
 *               env, shell, exec, flow control by window, exit-status
 *   refused     port forwarding, agent forwarding, X11, subsystems
 *
 * Pure: bytes come in through [feed], go out through [send]; the socket is
 * the host's (ssh_server_io.dart). Nothing here keeps a clock: the host
 * closes a connection whose handshake did not finish in time.
 */
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';
import 'package:pointycastle/export.dart' as pc;

import '../../terminal/door_connection.dart';
import 'ssh_wire.dart';

/// Message numbers (RFC 4250 4.1.2, 8308).
class SshMsg {
  static const disconnect = 1, ignore = 2, unimplemented = 3, debug = 4;
  static const serviceRequest = 5, serviceAccept = 6, extInfo = 7;
  static const kexinit = 20, newkeys = 21;
  static const kexEcdhInit = 30, kexEcdhReply = 31;
  static const userauthRequest = 50, userauthFailure = 51;
  static const userauthSuccess = 52, userauthBanner = 53;
  static const userauthPkOk = 60;
  static const globalRequest = 80, requestSuccess = 81, requestFailure = 82;
  static const channelOpen = 90, channelOpenConfirmation = 91;
  static const channelOpenFailure = 92, channelWindowAdjust = 93;
  static const channelData = 94, channelExtendedData = 95;
  static const channelEof = 96, channelClose = 97, channelRequest = 98;
  static const channelSuccess = 99, channelFailure = 100;
}

/// What a password typed at login came to.
class SshPasswordVerdict {
  final bool ok;

  /// Said to the person beside the refusal the client prints itself; only
  /// for what that does not tell ("Try again in 6 h").
  final String message;

  /// What the host opened for this login, handed back with each session
  /// ([SshSession.opened]) and when the connection ends.
  final Object? opened;
  const SshPasswordVerdict(this.ok, [this.message = '', this.opened]);
}

/// The decisions a connection asks of its host.
class SshDoor {
  /// May [user] log in with this key? [keyLine] is `alg base64`, as an
  /// authorized_keys line without its comment.
  /// Null: no login by key.
  final Future<bool> Function(String user, String keyLine)? keyAllowed;

  /// The password [user] typed (the `password` method, so the client asks
  /// in its own words: "user@host's password:"), and where they are
  /// ([SshSession.peer]). `say` shows them a line while they wait for the
  /// answer. Null: keys only.
  final Future<SshPasswordVerdict> Function(
      String user, String password, String peer, void Function(String) say)? password;

  /// Is [user] let in with nothing to prove? Their session says `guest`
  /// ([SshSession.loggedInBy]); null: nobody.
  final bool Function(String user)? guest;

  /// A session channel asked for a shell or a command.
  final void Function(SshSession s) session;

  /// The connection of somebody who had logged in (by `key` or `password`) is
  /// over: told once for each login, whether or not a session was opened.
  final void Function(String user, String by, Object? opened)? ended;

  /// Said before login, once (SSH_MSG_USERAUTH_BANNER). Empty: nothing.
  final String banner;

  const SshDoor({
    this.keyAllowed,
    this.guest,
    required this.session,
    this.password,
    this.ended,
    this.banner = '',
  });
}

/// One shell or command, as the host sees it.
class SshSession implements TextSession {
  final SshConnection _c;
  final _Channel _ch;

  /// Where the client is, for counting ([DoorListener]); empty: not known.
  String get peer => _c.peer;

  /// Who logged in, and how: `key`, `password` or `guest`.
  final String user;
  final String loggedInBy;

  /// [SshPasswordVerdict.opened] of the login.
  Object? get opened => _c._opened;

  /// The command of an `exec`, null for a shell.
  final String? command;
  @override
  final String term;
  @override
  int cols;
  @override
  int rows;

  final StreamController<Uint8List> _input = StreamController(sync: true);
  final StreamController<void> _resized = StreamController.broadcast();
  bool _closed = false;

  SshSession._(this._c, this._ch, this.user, this.loggedInBy, this.command,
      this.term, this.cols, this.rows);

  /// What the person types.
  @override
  Stream<Uint8List> get input => _input.stream;

  /// The terminal changed size ([cols], [rows] are already the new ones).
  @override
  Stream<void> get resized => _resized.stream;

  void write(List<int> bytes) {
    if (!_closed) _c._channelWrite(_ch, Uint8List.fromList(bytes));
  }

  @override
  void writeText(String s) => write(utf8.encode(s));

  /// End this session with [exitStatus].
  @override
  void close([int exitStatus = 0]) {
    if (_closed) return;
    _closed = true;
    _c._channelEnd(_ch, exitStatus);
    _input.close();
    _resized.close();
  }

  bool get closed => _closed;

  void _gone() {
    if (_closed) return;
    _closed = true;
    _input.close();
    _resized.close();
  }
}

class _Channel {
  final int local;
  final int remote;
  int remoteWindow;
  final int remoteMax;
  int localWindow;
  int consumed = 0;
  String term = 'xterm';
  int cols = 80, rows = 24;
  SshSession? session;
  final List<Uint8List> pending = [];
  bool eofSent = false, closeSent = false, closeSeen = false;
  int? endStatus;
  _Channel(this.local, this.remote, this.remoteWindow, this.remoteMax,
      this.localWindow);
}

class _Keys {
  final Uint8List key;
  final Uint8List fixed; // first 4 bytes of the IV
  int counter; // last 8 bytes of the IV, as a number
  _Keys(this.key, Uint8List iv)
      : fixed = Uint8List.fromList(iv.sublist(0, 4)),
        counter = _u64(iv, 4);

  static int _u64(Uint8List b, int o) {
    var v = 0;
    for (var i = 0; i < 8; i++) {
      v = (v << 8) | b[o + i];
    }
    return v;
  }

  Uint8List nonce() {
    final n = Uint8List(12)..setRange(0, 4, fixed);
    var c = counter;
    for (var i = 11; i >= 4; i--) {
      n[i] = c & 0xff;
      c >>= 8;
    }
    return n;
  }

  void step() => counter++;
}

class SshConnection implements DoorConnection {
  static const String version = 'SSH-2.0-XPRS_1.0';
  static const int maxPacket = 35000;
  static const int localWindowSize = 2 * 1024 * 1024;
  static const int localMaxPacket = 32768;

  /// What may wait here unread: little from somebody who has not logged in,
  /// and never more than the windows we gave could fill.
  static const int maxWaitingBefore = 256 * 1024;
  static const int maxWaiting = 8 * 1024 * 1024;

  /// Login tries on one connection, as OpenSSH bounds them.
  static const int maxAuthTries = 10;

  static const _kexAlgs = ['curve25519-sha256', 'curve25519-sha256@libssh.org'];
  static const _ciphers = ['aes256-gcm@openssh.com', 'aes128-gcm@openssh.com'];
  static const _macs = ['hmac-sha2-256', 'hmac-sha2-512'];
  static const _sigAlgs = ['ssh-ed25519', 'rsa-sha2-256', 'rsa-sha2-512'];

  final SimpleKeyPair hostKey;
  final Uint8List hostPublic;
  final SshDoor door;
  final void Function(Uint8List bytes) send;
  final void Function() hangUp;
  final String peer;

  SshConnection({
    this.peer = '',
    required this.hostKey,
    required this.hostPublic,
    required this.door,
    required this.send,
    required this.hangUp,
  });

  // ---- state ----
  final BytesBuilder _in = BytesBuilder(copy: false);
  Uint8List _buf = Uint8List(0);
  String? _clientVersion;
  Uint8List? _clientKexinit, _serverKexinit;
  Uint8List? _sessionId;
  _Keys? _rx, _tx, _rxNext, _txNext;
  int _rxSeq = 0, _txSeq = 0;
  bool _strict = false, _firstKex = true, _kexing = false;
  bool _extInfo = false;
  String _cipher = '';
  int _keyLen = 32;
  bool _skipGuess = false;
  final List<Uint8List> _heldOut = [];
  bool _authed = false;
  String _user = '';
  bool _bannerSent = false;
  int _nextChannel = 0;
  final Map<int, _Channel> _channels = {};
  bool _closed = false;
  Future<void> _work = Future.value();
  int _tries = 0;

  /// True once the key exchange and the login are done.
  @override
  bool get loggedIn => _authed;

  @override
  int lastTypedMs = DateTime.now().millisecondsSinceEpoch;

  void _typed() => lastTypedMs = DateTime.now().millisecondsSinceEpoch;

  @override
  void sendAway(String why) {
    for (final ch in _channels.values) {
      ch.session?.writeText('\r\n$why\r\n');
    }
    _disconnect(11, why);
  }
  String get user => _user;

  /// SHA-256 fingerprint of the host key, as OpenSSH prints it.
  static String fingerprint(Uint8List hostPublic) {
    final blob = (SshWriter()
          ..text('ssh-ed25519')
          ..string(hostPublic))
        .bytes();
    final d = crypto.sha256.convert(blob).bytes;
    return 'SHA256:${base64.encode(d).replaceAll('=', '')}';
  }

  @override
  void start() {
    send(Uint8List.fromList(utf8.encode('$version\r\n')));
    _sendKexinit();
  }

  /// Bytes from the client. Handled in order, one packet at a time.
  @override
  void feed(Uint8List bytes) {
    if (_closed) return;
    if (_in.length + _buf.length + bytes.length >
        (_authed ? maxWaiting : maxWaitingBefore)) {
      return _disconnect(2, 'too much at once');
    }
    _in.add(bytes);
    _work = _work.then((_) => _drain()).catchError((Object e) {
      _disconnect(2, 'protocol error');
    });
  }

  Future<void> _drain() async {
    if (_closed) return;
    final more = _in.takeBytes();
    if (more.isNotEmpty) {
      final n = Uint8List(_buf.length + more.length)
        ..setRange(0, _buf.length, _buf)
        ..setRange(_buf.length, _buf.length + more.length, more);
      _buf = n;
    }
    if (_clientVersion == null) {
      final i = _buf.indexOf(10);
      if (i < 0) {
        if (_buf.length > 8192) _disconnect(2, 'no version line');
        return;
      }
      final line = utf8.decode(_buf.sublist(0, i), allowMalformed: true)
          .replaceAll('\r', '');
      _buf = Uint8List.sublistView(_buf, i + 1);
      if (!line.startsWith('SSH-')) return _drain(); // a banner line; skip
      if (!line.startsWith('SSH-2.0-') && !line.startsWith('SSH-1.99-')) {
        return _disconnect(8, 'SSH 2 only');
      }
      _clientVersion = line;
    }
    while (!_closed) {
      final p = _takePacket();
      if (p == null) return;
      await _handle(p);
    }
  }

  Uint8List? _takePacket() {
    if (_buf.length < 4) return null;
    final len = (_buf[0] << 24) | (_buf[1] << 16) | (_buf[2] << 8) | _buf[3];
    if (len > maxPacket || len < 5) {
      _disconnect(2, 'bad packet length');
      return null;
    }
    final k = _rx;
    final total = 4 + len + (k == null ? 0 : 16);
    if (_buf.length < total) return null;
    Uint8List body;
    if (k == null) {
      body = Uint8List.fromList(_buf.sublist(4, 4 + len));
    } else {
      final aad = Uint8List.fromList(_buf.sublist(0, 4));
      final g = pc.GCMBlockCipher(pc.AESEngine())
        ..init(false,
            pc.AEADParameters(pc.KeyParameter(k.key), 128, k.nonce(), aad));
      try {
        body = g.process(Uint8List.fromList(_buf.sublist(4, total)));
      } catch (_) {
        _disconnect(2, 'bad packet');
        return null;
      }
      k.step();
    }
    _buf = Uint8List.sublistView(_buf, total);
    _rxSeq = (_rxSeq + 1) & 0xffffffff;
    final pad = body[0];
    if (pad + 1 > body.length) {
      _disconnect(2, 'bad padding');
      return null;
    }
    return Uint8List.sublistView(body, 1, body.length - pad);
  }

  void _sendPacket(Uint8List payload, {bool urgent = false}) {
    if (_closed) return;
    // Between our KEXINIT and our NEWKEYS only key exchange may go out.
    if (_kexing && !urgent) {
      _heldOut.add(payload);
      return;
    }
    final k = _tx;
    final block = k == null ? 8 : 16;
    final lead = k == null ? 4 : 0; // the length counts in the clear only
    var pad = block - ((lead + 1 + payload.length) % block);
    if (pad < 4) pad += block;
    final body = Uint8List(1 + payload.length + pad);
    body[0] = pad;
    body.setRange(1, 1 + payload.length, payload);
    final rnd = _random(pad);
    body.setRange(1 + payload.length, body.length, rnd);
    final len = body.length;
    final head = Uint8List(4)
      ..[0] = (len >> 24) & 0xff
      ..[1] = (len >> 16) & 0xff
      ..[2] = (len >> 8) & 0xff
      ..[3] = len & 0xff;
    Uint8List out;
    if (k == null) {
      out = Uint8List(4 + len)
        ..setRange(0, 4, head)
        ..setRange(4, 4 + len, body);
    } else {
      final g = pc.GCMBlockCipher(pc.AESEngine())
        ..init(true,
            pc.AEADParameters(pc.KeyParameter(k.key), 128, k.nonce(), head));
      final enc = g.process(body);
      k.step();
      out = Uint8List(4 + enc.length)
        ..setRange(0, 4, head)
        ..setRange(4, 4 + enc.length, enc);
    }
    _txSeq = (_txSeq + 1) & 0xffffffff;
    send(out);
  }

  static Uint8List _random(int n) {
    final r = SecretKeyData.random(length: n).bytes;
    return Uint8List.fromList(r);
  }

  void _disconnect(int reason, String why) {
    if (_closed) return;
    final w = SshWriter()
      ..byte(SshMsg.disconnect)
      ..uint32(reason)
      ..text(why)
      ..text('');
    try {
      _kexing = false;
      _sendPacket(w.bytes(), urgent: true);
    } catch (_) {}
    _close();
  }

  void _close() {
    if (_closed) return;
    _closed = true;
    for (final ch in _channels.values) {
      ch.session?._gone();
    }
    _channels.clear();
    if (_authed) door.ended?.call(_user, _loggedInBy, _opened);
    hangUp();
  }

  /// The client went away.
  @override
  void lost() => _close();

  // ---- key exchange ----

  void _sendKexinit() {
    final w = SshWriter()
      ..byte(SshMsg.kexinit)
      ..raw(_random(16))
      ..names([..._kexAlgs, if (_firstKex) 'kex-strict-s-v00@openssh.com'])
      ..names(['ssh-ed25519'])
      ..names(_ciphers)
      ..names(_ciphers)
      ..names(_macs)
      ..names(_macs)
      ..names(['none'])
      ..names(['none'])
      ..names([])
      ..names([])
      ..boolean(false)
      ..uint32(0);
    _serverKexinit = w.bytes();
    _sendPacket(_serverKexinit!, urgent: true);
    _kexing = true;
  }

  static String? _pick(List<String> client, List<String> server) {
    for (final c in client) {
      if (server.contains(c)) return c;
    }
    return null;
  }

  Future<void> _onKexinit(Uint8List p) async {
    _clientKexinit = Uint8List.fromList(p);
    final r = SshReader(p, 17);
    final kex = r.names();
    final hostAlgs = r.names();
    final cs = r.names();
    final sc = r.names();
    r.names(); // macs c->s
    r.names(); // macs s->c
    final compCs = r.names();
    final compSc = r.names();
    r.names();
    r.names();
    final guess = r.boolean();
    if (!_kexing) _sendKexinit(); // a rekey the client started
    if (_firstKex) {
      _strict = kex.contains('kex-strict-c-v00@openssh.com');
      _extInfo = kex.contains('ext-info-c');
    }
    final k = _pick(kex, _kexAlgs);
    final h = _pick(hostAlgs, ['ssh-ed25519']);
    final c1 = _pick(cs, _ciphers);
    final c2 = _pick(sc, _ciphers);
    if (k == null || h == null || c1 == null || c2 == null || c1 != c2 ||
        _pick(compCs, ['none']) == null || _pick(compSc, ['none']) == null) {
      return _disconnect(3, 'no common algorithm (we offer $_kexAlgs, '
          'ssh-ed25519, $_ciphers)');
    }
    _cipher = c1;
    _keyLen = _cipher.startsWith('aes128') ? 16 : 32;
    // A guessed first packet that guessed wrong is skipped (RFC 4253 7).
    _skipGuess = guess && (kex.first != k || hostAlgs.first != h);
  }

  Future<void> _onEcdhInit(Uint8List p) async {
    final r = SshReader(p, 1);
    final qc = r.string();
    if (qc.length != 32) return _disconnect(3, 'bad key share');
    final x = X25519();
    final eph = await x.newKeyPair();
    final qs = Uint8List.fromList((await eph.extractPublicKey()).bytes);
    final shared = await x.sharedSecretKey(
        keyPair: eph,
        remotePublicKey: SimplePublicKey(qc, type: KeyPairType.x25519));
    final kBytes = Uint8List.fromList(await shared.extractBytes());
    if (kBytes.every((b) => b == 0)) return _disconnect(3, 'bad key share');
    final hostBlob = (SshWriter()
          ..text('ssh-ed25519')
          ..string(hostPublic))
        .bytes();
    final kMp = (SshWriter()..mpintBytes(kBytes)).bytes();
    final hw = SshWriter()
      ..text(_clientVersion!)
      ..text(version)
      ..string(_clientKexinit!)
      ..string(_serverKexinit!)
      ..string(hostBlob)
      ..string(qc)
      ..string(qs)
      ..raw(kMp);
    final hash = Uint8List.fromList(crypto.sha256.convert(hw.bytes()).bytes);
    _sessionId ??= hash;
    final sig = await Ed25519().sign(hash, keyPair: hostKey);
    final sigBlob = (SshWriter()
          ..text('ssh-ed25519')
          ..string(sig.bytes))
        .bytes();
    final reply = SshWriter()
      ..byte(SshMsg.kexEcdhReply)
      ..string(hostBlob)
      ..string(qs)
      ..string(sigBlob);
    _sendPacket(reply.bytes(), urgent: true);

    Uint8List derive(String letter, int n) {
      var out = crypto.sha256
          .convert([...kMp, ...hash, letter.codeUnitAt(0), ..._sessionId!])
          .bytes;
      while (out.length < n) {
        out = [
          ...out,
          ...crypto.sha256.convert([...kMp, ...hash, ...out]).bytes
        ];
      }
      return Uint8List.fromList(out.sublist(0, n));
    }

    _rxNext = _Keys(derive('C', _keyLen), derive('A', 12));
    _txNext = _Keys(derive('D', _keyLen), derive('B', 12));
    _sendPacket(Uint8List.fromList([SshMsg.newkeys]), urgent: true);
    _tx = _txNext;
    _txNext = null;
    if (_strict) _txSeq = 0;
    _kexing = false;
    if (_firstKex && _extInfo) {
      final e = SshWriter()
        ..byte(SshMsg.extInfo)
        ..uint32(1)
        ..text('server-sig-algs')
        ..names(_sigAlgs);
      _sendPacket(e.bytes());
    }
    final held = List.of(_heldOut);
    _heldOut.clear();
    for (final h in held) {
      _sendPacket(h);
    }
  }

  void _onNewkeys() {
    if (_rxNext == null) return _disconnect(2, 'NEWKEYS before the exchange');
    _rx = _rxNext;
    _rxNext = null;
    if (_strict) _rxSeq = 0;
    _firstKex = false;
  }

  // ---- dispatch ----

  Future<void> _handle(Uint8List p) async {
    if (p.isEmpty) return;
    final t = p[0];
    if (_skipGuess && (t == SshMsg.kexEcdhInit)) {
      _skipGuess = false;
      return;
    }
    // Strict key exchange: nothing but the exchange before the first
    // NEWKEYS (the Terrapin rule).
    final inFirst = _firstKex && _rx == null;
    if (inFirst &&
        _strict &&
        t != SshMsg.kexinit &&
        t != SshMsg.kexEcdhInit &&
        t != SshMsg.newkeys) {
      return _disconnect(3, 'unexpected message during key exchange');
    }
    switch (t) {
      case SshMsg.kexinit:
        return _onKexinit(p);
      case SshMsg.kexEcdhInit:
        return _onEcdhInit(p);
      case SshMsg.newkeys:
        return _onNewkeys();
      case SshMsg.disconnect:
        return _close();
      case SshMsg.ignore:
      case SshMsg.debug:
      case SshMsg.unimplemented:
        return;
      case SshMsg.serviceRequest:
        final s = SshReader(p, 1).text();
        if (s != 'ssh-userauth') return _disconnect(7, 'no such service');
        _sendPacket((SshWriter()
              ..byte(SshMsg.serviceAccept)
              ..text(s))
            .bytes());
        return;
      case SshMsg.userauthRequest:
        return _onAuth(p);
    }
    if (!_authed) return _disconnect(2, 'log in first');
    switch (t) {
      case SshMsg.globalRequest:
        final r = SshReader(p, 1);
        r.text();
        if (r.boolean()) {
          _sendPacket(Uint8List.fromList([SshMsg.requestFailure]));
        }
        return;
      case SshMsg.channelOpen:
        return _onChannelOpen(p);
      case SshMsg.channelRequest:
        return _onChannelRequest(p);
      case SshMsg.channelData:
        return _onChannelData(p);
      case SshMsg.channelExtendedData:
        return;
      case SshMsg.channelWindowAdjust:
        final r = SshReader(p, 1);
        final ch = _channels[r.uint32()];
        if (ch == null) return;
        ch.remoteWindow += r.uint32();
        _flush(ch);
        return;
      case SshMsg.channelEof:
        final ch = _channels[SshReader(p, 1).uint32()];
        if (ch?.session != null) ch!.session!._input.close();
        return;
      case SshMsg.channelClose:
        final ch = _channels[SshReader(p, 1).uint32()];
        if (ch == null) return;
        ch.closeSeen = true;
        ch.session?._gone();
        if (!ch.closeSent) _sendClose(ch);
        _channels.remove(ch.local);
        return;
    }
    _sendPacket((SshWriter()
          ..byte(SshMsg.unimplemented)
          ..uint32((_rxSeq - 1) & 0xffffffff))
        .bytes());
  }

  // ---- login ----

  void _failure() {
    if (++_tries > maxAuthTries) return _disconnect(14, 'too many tries');
    final m = [
      if (door.keyAllowed != null) 'publickey',
      if (door.password != null) 'password',
    ].join(',');
    _sendPacket((SshWriter()
          ..byte(SshMsg.userauthFailure)
          ..text(m)
          ..boolean(false))
        .bytes());
  }

  void _say(String text) {
    _sendPacket((SshWriter()
          ..byte(SshMsg.userauthBanner)
          ..text(text.endsWith('\n') ? text : '$text\r\n')
          ..text(''))
        .bytes());
  }

  void _success(String user, String by) {
    _authed = true;
    _user = user;
    _loggedInBy = by;
    _sendPacket(Uint8List.fromList([SshMsg.userauthSuccess]));
  }

  String _loggedInBy = '';
  Object? _opened;

  Future<void> _onAuth(Uint8List p) async {
    if (_authed) return;
    final r = SshReader(p, 1);
    final user = r.text();
    final service = r.text();
    final method = r.text();
    if (service != 'ssh-connection') return _disconnect(7, 'no such service');
    if (!_bannerSent && door.banner.isNotEmpty) {
      _bannerSent = true;
      _say(door.banner);
    }
    // The first thing a client tries is `none`, so it asks a guest nothing.
    if (door.guest?.call(user) ?? false) return _success(user, 'guest');
    if (method == 'publickey' && door.keyAllowed != null) {
      final signed = r.boolean();
      final alg = r.text();
      final blob = r.string();
      final keyType = _keyTypeOf(blob);
      if (keyType == null || !_algFits(alg, keyType)) return _failure();
      final line = '$keyType ${base64.encode(blob)}';
      if (!await door.keyAllowed!(user, line)) return _failure();
      if (!signed) {
        _sendPacket((SshWriter()
              ..byte(SshMsg.userauthPkOk)
              ..text(alg)
              ..string(blob))
            .bytes());
        return;
      }
      final sig = r.string();
      final data = (SshWriter()
            ..string(_sessionId!)
            ..byte(SshMsg.userauthRequest)
            ..text(user)
            ..text(service)
            ..text('publickey')
            ..boolean(true)
            ..text(alg)
            ..string(blob))
          .bytes();
      if (await _verify(alg, blob, sig, data)) return _success(user, 'key');
      return _failure();
    }
    if (method == 'password' && door.password != null) {
      // TRUE asks to change the password, which is done from the app.
      if (r.boolean()) return _failure();
      final v = await door.password!(user, r.text(), peer, (t) {
        if (!_closed) _say(t);
      });
      if (v.ok) {
        // Gone while it was being checked: what it opened is closed.
        if (_closed) {
          door.ended?.call(user, 'password', v.opened);
          return;
        }
        _opened = v.opened;
        return _success(user, 'password');
      }
      if (_closed) return;
      if (v.message.isNotEmpty) _say(v.message);
      return _failure();
    }
    return _failure();
  }

  static String? _keyTypeOf(Uint8List blob) {
    try {
      final t = SshReader(blob).text();
      return const ['ssh-ed25519', 'ssh-rsa'].contains(t) ? t : null;
    } catch (_) {
      return null;
    }
  }

  static bool _algFits(String alg, String keyType) => keyType == 'ssh-rsa'
      ? (alg == 'rsa-sha2-256' || alg == 'rsa-sha2-512')
      : alg == keyType;

  static Future<bool> _verify(
      String alg, Uint8List blob, Uint8List sigBlob, Uint8List data) async {
    try {
      final kr = SshReader(blob);
      kr.text();
      final sr = SshReader(sigBlob);
      if (sr.text() != alg) return false;
      final sig = sr.string();
      if (alg == 'ssh-ed25519') {
        final pub = kr.string();
        return await Ed25519().verify(data,
            signature: Signature(sig,
                publicKey: SimplePublicKey(pub, type: KeyPairType.ed25519)));
      }
      final e = kr.mpint();
      final n = kr.mpint();
      if (n.bitLength < 2048) return false;
      final signer = alg == 'rsa-sha2-512'
          ? pc.RSASigner(pc.SHA512Digest(), '0609608648016503040203')
          : pc.RSASigner(pc.SHA256Digest(), '0609608648016503040201');
      signer.init(false, pc.PublicKeyParameter<pc.RSAPublicKey>(
          pc.RSAPublicKey(n, e)));
      return signer.verifySignature(data, pc.RSASignature(sig));
    } catch (_) {
      return false;
    }
  }

  // ---- channels ----

  void _onChannelOpen(Uint8List p) {
    final r = SshReader(p, 1);
    final type = r.text();
    final sender = r.uint32();
    final window = r.uint32();
    final max = r.uint32();
    if (type != 'session' || _channels.length >= 8) {
      _sendPacket((SshWriter()
            ..byte(SshMsg.channelOpenFailure)
            ..uint32(sender)
            ..uint32(1)
            ..text('only session channels')
            ..text(''))
          .bytes());
      return;
    }
    final ch = _Channel(_nextChannel++, sender, window, max, localWindowSize);
    _channels[ch.local] = ch;
    _sendPacket((SshWriter()
          ..byte(SshMsg.channelOpenConfirmation)
          ..uint32(ch.remote)
          ..uint32(ch.local)
          ..uint32(localWindowSize)
          ..uint32(localMaxPacket))
        .bytes());
  }

  void _onChannelRequest(Uint8List p) {
    _typed();
    final r = SshReader(p, 1);
    final ch = _channels[r.uint32()];
    final type = r.text();
    final want = r.boolean();
    if (ch == null) return;
    var ok = false;
    switch (type) {
      case 'pty-req':
        ch.term = r.text();
        ch.cols = r.uint32();
        ch.rows = r.uint32();
        ok = true;
      case 'env':
        ok = true; // heard, not used
      case 'window-change':
        ch.cols = r.uint32();
        ch.rows = r.uint32();
        final s = ch.session;
        if (s != null) {
          s.cols = ch.cols;
          s.rows = ch.rows;
          s._resized.add(null);
        }
        return; // never wants a reply
      case 'shell':
      case 'exec':
        if (ch.session == null) {
          final cmd = type == 'exec' ? r.text() : null;
          final s = SshSession._(this, ch, _user, _loggedInBy, cmd, ch.term,
              ch.cols, ch.rows);
          ch.session = s;
          ok = true;
          if (want) _reply(ch, true);
          door.session(s);
          return;
        }
    }
    if (want) _reply(ch, ok);
  }

  void _reply(_Channel ch, bool ok) {
    _sendPacket((SshWriter()
          ..byte(ok ? SshMsg.channelSuccess : SshMsg.channelFailure)
          ..uint32(ch.remote))
        .bytes());
  }

  void _onChannelData(Uint8List p) {
    _typed();
    final r = SshReader(p, 1);
    final ch = _channels[r.uint32()];
    final data = r.string();
    if (ch == null) return;
    ch.localWindow -= data.length;
    ch.consumed += data.length;
    if (ch.localWindow < 0) return _disconnect(2, 'window exceeded');
    final s = ch.session;
    if (s != null && !s._input.isClosed) s._input.add(Uint8List.fromList(data));
    if (ch.consumed >= localWindowSize ~/ 2) {
      _sendPacket((SshWriter()
            ..byte(SshMsg.channelWindowAdjust)
            ..uint32(ch.remote)
            ..uint32(ch.consumed))
          .bytes());
      ch.localWindow += ch.consumed;
      ch.consumed = 0;
    }
  }

  void _channelWrite(_Channel ch, Uint8List bytes) {
    if (ch.closeSent || _closed) return;
    ch.pending.add(bytes);
    _flush(ch);
  }

  void _flush(_Channel ch) {
    while (ch.pending.isNotEmpty && ch.remoteWindow > 0) {
      final b = ch.pending.first;
      final room = [ch.remoteWindow, ch.remoteMax, localMaxPacket - 64]
          .reduce((a, c) => a < c ? a : c);
      final n = b.length <= room ? b.length : room;
      _sendPacket((SshWriter()
            ..byte(SshMsg.channelData)
            ..uint32(ch.remote)
            ..string(Uint8List.sublistView(b, 0, n)))
          .bytes());
      ch.remoteWindow -= n;
      if (n == b.length) {
        ch.pending.removeAt(0);
      } else {
        ch.pending[0] = Uint8List.sublistView(b, n);
      }
    }
    if (ch.pending.isEmpty && ch.endStatus != null && !ch.eofSent) _endNow(ch);
  }

  /// The session ended: once what it wrote is out, say how and close.
  void _channelEnd(_Channel ch, int exitStatus) {
    if (ch.endStatus != null || _closed) return;
    ch.endStatus = exitStatus;
    _flush(ch);
  }

  void _endNow(_Channel ch) {
    ch.eofSent = true;
    _sendPacket((SshWriter()
          ..byte(SshMsg.channelRequest)
          ..uint32(ch.remote)
          ..text('exit-status')
          ..boolean(false)
          ..uint32(ch.endStatus ?? 0))
        .bytes());
    _sendPacket((SshWriter()
          ..byte(SshMsg.channelEof)
          ..uint32(ch.remote))
        .bytes());
    _sendClose(ch);
  }

  void _sendClose(_Channel ch) {
    if (ch.closeSent) return;
    ch.closeSent = true;
    _sendPacket((SshWriter()
          ..byte(SshMsg.channelClose)
          ..uint32(ch.remote))
        .bytes());
    if (ch.closeSeen) _channels.remove(ch.local);
  }
}
