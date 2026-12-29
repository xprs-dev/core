/*
 * SshClient -- one SSH connection, client side (RFC 4253, 4252, 4254): what
 * the `xprs` command speaks to a station's terminal door, the same door
 * `ssh` reaches (app/docs/plan-ssh.md, F).
 *
 *   transport   curve25519-sha256, an ssh-ed25519 host key, AES-GCM, strict
 *               key exchange; a new exchange after [rekeyBytes], or when the
 *               server asks
 *   login       `none` first (a station lets a newcomer in at once), then
 *               `password`, asked of the host program each time
 *   session     one `session` channel with a pty and a shell: what the
 *               person types goes out through [write], what the station
 *               writes comes on [output]
 *
 * Pure, as the server half is: bytes come in through [feed] and go out
 * through [send]; the socket, the keyboard and the screen are the host
 * program's (ssh_client_io.dart). Nothing here keeps a clock.
 */
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';

import 'ssh_connection.dart' show SshMsg, SshConnection, kSshOwn, kSshShowOwn;
import 'ssh_packets.dart';
import 'ssh_wire.dart';

/// What a connection asks of the program that runs it.
class SshClientAsk {
  /// Is this the station meant? [fingerprint] as OpenSSH prints it. Asked
  /// once, before anything is sent under the keys.
  final Future<bool> Function(Uint8List hostPublic, String fingerprint)
      hostKey;

  /// The password (or the nsec) of [user]; null: the person gave up.
  /// [again] is true after a refusal.
  final Future<String?> Function(String user, bool again) password;

  /// A line the station says before or during the login.
  final void Function(String text) say;

  /// As whom to log in, asked once after the station proved its key and
  /// before any name is sent; null (the function or its answer): the name
  /// the client was made with.
  final Future<String?> Function()? login;

  /// What this program shows itself, by the name of the wapp, when the station
  /// asks for it: done when the person is back, false when it was not shown.
  /// The station is told these names and the answer, and nothing else. What it
  /// writes meanwhile waits in [SshClient.output] when that is paused.
  final Map<String, Future<bool> Function()> own;

  const SshClientAsk({
    required this.hostKey,
    required this.password,
    required this.say,
    this.login,
    this.own = const {},
  });
}

/// How a connection ended.
class SshClientEnd {
  /// The exit status the station gave; null when it ended any other way.
  final int? exitStatus;

  /// Why, when it was not the session ending by itself; empty otherwise.
  final String why;
  const SshClientEnd(this.exitStatus, [this.why = '']);
  bool get clean => exitStatus != null && why.isEmpty;
}

class SshClient {
  static const String version = 'SSH-2.0-XPRS_1.0';
  static const int localWindowSize = 2 * 1024 * 1024;
  static const int localMaxPacket = 32768;

  /// What may wait here unread: never more than the window we gave.
  static const int maxWaiting = 8 * 1024 * 1024;

  static const _kexAlgs = ['curve25519-sha256', 'curve25519-sha256@libssh.org'];
  static const _ciphers = ['aes256-gcm@openssh.com', 'aes128-gcm@openssh.com'];
  static const _macs = ['hmac-sha2-256', 'hmac-sha2-512'];

  /// The name sent at login; [SshClientAsk.login] may change it before.
  String user;
  final SshClientAsk ask;
  final void Function(Uint8List bytes) send;
  final void Function() hangUp;
  final String term;
  int cols, rows;

  /// A new key exchange after this many bytes either way (RFC 4253 9).
  final int rekeyBytes;

  SshClient({
    required this.user,
    required this.ask,
    required this.send,
    required this.hangUp,
    this.term = 'xterm',
    this.cols = 80,
    this.rows = 24,
    this.rekeyBytes = 1 << 30,
  });

  // ---- what the host program reads ----

  final StreamController<Uint8List> _output = StreamController(sync: true);
  final Completer<SshClientEnd> _done = Completer();
  final Completer<void> _shell = Completer();

  /// What the station writes to the terminal.
  Stream<Uint8List> get output => _output.stream;

  /// Completes when the connection is over, however it ended.
  Future<SshClientEnd> get done => _done.future;

  /// Completes when the shell is open; with an error when it never opened.
  Future<void> get shellOpen => _shell.future;

  /// How the station let us in: `none` (a newcomer) or `password`.
  String loggedInBy = '';

  /// The key the station showed, once the exchange is done.
  Uint8List? hostPublic;

  // ---- state ----
  final BytesBuilder _in = BytesBuilder(copy: false);
  Uint8List _buf = Uint8List(0);
  String? _serverVersion;
  Uint8List? _clientKexinit, _serverKexinit;
  Uint8List? _sessionId;
  SimpleKeyPair? _eph;
  Uint8List? _ephPublic;
  SshKeys? _rx, _tx, _rxNext;
  int _rxSeq = 0;
  bool _strict = false, _firstKex = true, _kexing = false;
  int _keyLen = 32;
  final List<Uint8List> _heldOut = [];
  bool _authed = false, _triedNone = false, _askedOnce = false;
  bool _closed = false;
  Future<void> _work = Future.value();
  int _sinceKex = 0;

  // The one session channel.
  static const int _local = 0;
  int? _remote;
  int _remoteWindow = 0, _remoteMax = 0;
  int _localWindow = localWindowSize, _consumed = 0;
  final List<Uint8List> _pending = [];
  int? _exitStatus;
  bool _closeSent = false;

  void start() {
    send(Uint8List.fromList(utf8.encode('$version\r\n')));
    _sendKexinit();
  }

  /// Bytes from the station. Handled in order, one packet at a time.
  void feed(Uint8List bytes) {
    if (_closed) return;
    if (_in.length + _buf.length + bytes.length > maxWaiting) {
      return _disconnect(2, 'too much at once');
    }
    _in.add(bytes);
    _work = _work.then((_) => _drain()).catchError((Object e) {
      _disconnect(2, 'protocol error');
    });
  }

  /// The station went away.
  void lost() => _close('the connection was lost');

  /// The person leaves, or the program gives up and says [why]: tell the
  /// station and close.
  void leave([String why = '']) => _disconnectWith(11, 'bye', why);

  /// What the person typed.
  void write(List<int> bytes) {
    if (_closed || _closeSent || bytes.isEmpty) return;
    _pending.add(Uint8List.fromList(bytes));
    _flush();
  }

  /// The terminal changed size.
  void resize(int cols, int rows) {
    this.cols = cols;
    this.rows = rows;
    final r = _remote;
    if (r == null || _closed || !_shell.isCompleted) return;
    _sendPacket((SshWriter()
          ..byte(SshMsg.channelRequest)
          ..uint32(r)
          ..text('window-change')
          ..boolean(false)
          ..uint32(cols)
          ..uint32(rows)
          ..uint32(0)
          ..uint32(0))
        .bytes());
  }

  // ---- packets ----

  Future<void> _drain() async {
    if (_closed) return;
    final more = _in.takeBytes();
    if (more.isNotEmpty) {
      final n = Uint8List(_buf.length + more.length)
        ..setRange(0, _buf.length, _buf)
        ..setRange(_buf.length, _buf.length + more.length, more);
      _buf = n;
    }
    while (_serverVersion == null) {
      final i = _buf.indexOf(10);
      if (i < 0) {
        if (_buf.length > 8192) _disconnect(2, 'no version line');
        return;
      }
      final line = utf8
          .decode(_buf.sublist(0, i), allowMalformed: true)
          .replaceAll('\r', '');
      _buf = Uint8List.sublistView(_buf, i + 1);
      if (!line.startsWith('SSH-')) continue; // a line before the version
      if (!line.startsWith('SSH-2.0-') && !line.startsWith('SSH-1.99-')) {
        return _disconnect(8, 'SSH 2 only');
      }
      _serverVersion = line;
    }
    while (!_closed) {
      SshTaken? t;
      try {
        t = SshPackets.take(_buf, _rx);
      } on SshPacketException catch (e) {
        return _disconnect(2, e.what);
      }
      if (t == null) return;
      _buf = Uint8List.sublistView(_buf, t.used);
      _rxSeq = (_rxSeq + 1) & 0xffffffff;
      _sinceKex += t.used;
      await _handle(t.payload);
    }
  }

  void _sendPacket(Uint8List payload, {bool urgent = false}) {
    if (_closed) return;
    // Between our KEXINIT and our NEWKEYS only key exchange may go out.
    if (_kexing && !urgent) {
      _heldOut.add(payload);
      return;
    }
    final out = SshPackets.seal(payload, _tx);
    _sinceKex += out.length;
    send(out);
    if (!_kexing && _authed && _sinceKex > rekeyBytes) _sendKexinit();
  }

  void _disconnect(int reason, String why) =>
      _disconnectWith(reason, why, why);

  void _disconnectWith(int reason, String said, String why) {
    if (_closed) return;
    final w = SshWriter()
      ..byte(SshMsg.disconnect)
      ..uint32(reason)
      ..text(said)
      ..text('');
    try {
      _kexing = false;
      _sendPacket(w.bytes(), urgent: true);
    } catch (_) {}
    _close(why);
  }

  void _close(String why) {
    if (_closed) return;
    _closed = true;
    if (!_shell.isCompleted) {
      _shell.completeError(StateError(why.isEmpty ? 'closed' : why));
      // Whoever runs the connection reads [done]; nobody need await this.
      _shell.future.ignore();
    }
    _output.close();
    if (!_done.isCompleted) _done.complete(SshClientEnd(_exitStatus, why));
    hangUp();
  }

  // ---- key exchange ----

  void _sendKexinit() {
    final w = SshWriter()
      ..byte(SshMsg.kexinit)
      ..raw(SshPackets.random(16))
      ..names([..._kexAlgs, if (_firstKex) 'kex-strict-c-v00@openssh.com'])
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
    _clientKexinit = w.bytes();
    _kexing = true;
    _sinceKex = 0;
    _sendPacket(_clientKexinit!, urgent: true);
  }

  static String? _pick(List<String> ours, List<String> theirs) {
    for (final c in ours) {
      if (theirs.contains(c)) return c;
    }
    return null;
  }

  Future<void> _onKexinit(Uint8List p) async {
    _serverKexinit = Uint8List.fromList(p);
    final r = SshReader(p, 17);
    final kex = r.names();
    final hostAlgs = r.names();
    final cs = r.names();
    final sc = r.names();
    r.names(); // macs c->s
    r.names(); // macs s->c
    final compCs = r.names();
    final compSc = r.names();
    if (!_kexing) _sendKexinit(); // a new exchange the station started
    if (_firstKex) _strict = kex.contains('kex-strict-s-v00@openssh.com');
    final k = _pick(_kexAlgs, kex);
    final h = _pick(['ssh-ed25519'], hostAlgs);
    final c1 = _pick(_ciphers, cs);
    final c2 = _pick(_ciphers, sc);
    if (k == null ||
        h == null ||
        c1 == null ||
        c2 == null ||
        c1 != c2 ||
        !compCs.contains('none') ||
        !compSc.contains('none')) {
      return _disconnect(3, 'no common algorithm');
    }
    _keyLen = c1.startsWith('aes128') ? 16 : 32;
    final x = X25519();
    _eph = await x.newKeyPair();
    _ephPublic = Uint8List.fromList((await _eph!.extractPublicKey()).bytes);
    _sendPacket(
        (SshWriter()
              ..byte(SshMsg.kexEcdhInit)
              ..string(_ephPublic!))
            .bytes(),
        urgent: true);
  }

  Future<void> _onEcdhReply(Uint8List p) async {
    final eph = _eph;
    if (eph == null) return _disconnect(3, 'a reply nobody asked for');
    _eph = null;
    final r = SshReader(p, 1);
    final hostBlob = r.string();
    final qs = r.string();
    final sigBlob = r.string();
    final hr = SshReader(hostBlob);
    if (hr.text() != 'ssh-ed25519') return _disconnect(3, 'bad host key');
    final pub = Uint8List.fromList(hr.string());
    if (pub.length != 32 || qs.length != 32) {
      return _disconnect(3, 'bad key share');
    }
    final shared = await X25519().sharedSecretKey(
        keyPair: eph,
        remotePublicKey: SimplePublicKey(qs, type: KeyPairType.x25519));
    final kBytes = Uint8List.fromList(await shared.extractBytes());
    if (kBytes.every((b) => b == 0)) return _disconnect(3, 'bad key share');
    final kMp = (SshWriter()..mpintBytes(kBytes)).bytes();
    final hw = SshWriter()
      ..text(version)
      ..text(_serverVersion!)
      ..string(_clientKexinit!)
      ..string(_serverKexinit!)
      ..string(hostBlob)
      ..string(_ephPublic!)
      ..string(qs)
      ..raw(kMp);
    final hash = Uint8List.fromList(crypto.sha256.convert(hw.bytes()).bytes);
    final sr = SshReader(sigBlob);
    if (sr.text() != 'ssh-ed25519') return _disconnect(3, 'bad signature');
    final ok = await Ed25519().verify(hash,
        signature: Signature(sr.string(),
            publicKey: SimplePublicKey(pub, type: KeyPairType.ed25519)));
    if (!ok) return _disconnect(3, 'the station did not prove its key');
    final known = hostPublic;
    if (known == null) {
      // Before anything goes out under these keys: is it the station meant?
      if (!await ask.hostKey(pub, SshConnection.fingerprint(pub))) {
        return _disconnectWith(11, 'bye', 'the key of the station was refused');
      }
      if (_closed) return;
      hostPublic = pub;
    } else if (!_same(known, pub)) {
      return _disconnect(3, 'the key of the station changed');
    }
    final sid = _sessionId ??= hash;
    final next = SshKeys(SshPackets.derive('C', _keyLen, kMp, hash, sid),
        SshPackets.derive('A', 12, kMp, hash, sid));
    _rxNext = SshKeys(SshPackets.derive('D', _keyLen, kMp, hash, sid),
        SshPackets.derive('B', 12, kMp, hash, sid));
    // NEWKEYS itself still goes out under the keys in use until now.
    _sendPacket(Uint8List.fromList([SshMsg.newkeys]), urgent: true);
    _tx = next;
    _kexing = false;
    final held = List.of(_heldOut);
    _heldOut.clear();
    for (final h in held) {
      _sendPacket(h);
    }
  }

  static bool _same(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    var d = 0;
    for (var i = 0; i < a.length; i++) {
      d |= a[i] ^ b[i];
    }
    return d == 0;
  }

  void _onNewkeys() {
    if (_rxNext == null) return _disconnect(2, 'NEWKEYS before the exchange');
    _rx = _rxNext;
    _rxNext = null;
    if (_strict) _rxSeq = 0;
    if (_firstKex) {
      _firstKex = false;
      _sendPacket((SshWriter()
            ..byte(SshMsg.serviceRequest)
            ..text('ssh-userauth'))
          .bytes());
    }
  }

  // ---- dispatch ----

  Future<void> _handle(Uint8List p) async {
    if (p.isEmpty) return;
    final t = p[0];
    // Strict key exchange: nothing but the exchange before the first
    // NEWKEYS (the Terrapin rule).
    if (_firstKex &&
        _rx == null &&
        _strict &&
        t != SshMsg.kexinit &&
        t != SshMsg.kexEcdhReply &&
        t != SshMsg.newkeys) {
      return _disconnect(3, 'unexpected message during key exchange');
    }
    switch (t) {
      case SshMsg.kexinit:
        return _onKexinit(p);
      case SshMsg.kexEcdhReply:
        return _onEcdhReply(p);
      case SshMsg.newkeys:
        return _onNewkeys();
      case SshMsg.disconnect:
        final r = SshReader(p, 1);
        r.uint32();
        final why = r.done ? '' : r.text();
        return _close(_exitStatus != null ? '' : why);
      case SshMsg.ignore:
      case SshMsg.debug:
      case SshMsg.unimplemented:
      case SshMsg.extInfo:
        return;
      case SshMsg.serviceAccept:
        return _beginLogin();
      case SshMsg.userauthBanner:
        ask.say(SshReader(p, 1).text());
        return;
      case SshMsg.userauthSuccess:
        _authed = true;
        loggedInBy = _askedOnce ? 'password' : 'none';
        return _openSession();
      case SshMsg.userauthFailure:
        return _onAuthFailure(p);
    }
    if (!_authed) return _disconnect(2, 'unexpected message before login');
    switch (t) {
      case SshMsg.globalRequest:
        final r = SshReader(p, 1);
        r.text();
        if (r.boolean()) {
          _sendPacket(Uint8List.fromList([SshMsg.requestFailure]));
        }
        return;
      case SshMsg.requestSuccess:
      case SshMsg.requestFailure:
        return;
      case SshMsg.channelOpen:
        // Nothing may be opened towards the person's machine.
        final r = SshReader(p, 1);
        r.text();
        _sendPacket((SshWriter()
              ..byte(SshMsg.channelOpenFailure)
              ..uint32(r.uint32())
              ..uint32(1)
              ..text('not offered')
              ..text(''))
            .bytes());
        return;
      case SshMsg.channelOpenConfirmation:
        return _onOpened(p);
      case SshMsg.channelOpenFailure:
        final r = SshReader(p, 1);
        r.uint32();
        r.uint32();
        return _disconnectWith(
            11, 'bye', 'the station opened no session: ${r.text()}');
      case SshMsg.channelWindowAdjust:
        final r = SshReader(p, 1);
        r.uint32();
        _remoteWindow += r.uint32();
        _flush();
        return;
      case SshMsg.channelData:
        return _onData(p, 5);
      case SshMsg.channelExtendedData:
        return _onData(p, 9);
      case SshMsg.channelSuccess:
        if (!_shell.isCompleted) _shell.complete();
        return;
      case SshMsg.channelFailure:
        if (!_shell.isCompleted) {
          return _disconnectWith(11, 'bye', 'the station gave no shell');
        }
        return;
      case SshMsg.channelRequest:
        final r = SshReader(p, 1);
        r.uint32();
        final type = r.text();
        final want = r.boolean();
        if (type == 'exit-status') _exitStatus = r.uint32();
        if (type == kSshShowOwn && want) return unawaited(_showOwn(r.text()));
        if (want) _answer(false);
        return;
      case SshMsg.channelEof:
        return;
      case SshMsg.channelClose:
        _sendClose();
        _exitStatus ??= 0;
        return _disconnectWith(11, 'bye', '');
    }
    _sendPacket((SshWriter()
          ..byte(SshMsg.unimplemented)
          ..uint32((_rxSeq - 1) & 0xffffffff))
        .bytes());
  }

  // ---- login ----

  Future<void> _beginLogin() async {
    if (_triedNone) return;
    _triedNone = true;
    final name = await ask.login?.call();
    if (_closed) return;
    if (name != null && name.isNotEmpty) user = name;
    _sendAuth('none');
  }

  void _sendAuth(String method, [String? password]) {
    final w = SshWriter()
      ..byte(SshMsg.userauthRequest)
      ..text(user)
      ..text('ssh-connection')
      ..text(method);
    if (password != null) {
      w
        ..boolean(false)
        ..text(password);
    }
    _sendPacket(w.bytes());
  }

  void _onAuthFailure(Uint8List p) {
    final methods = SshReader(p, 1).names();
    if (!_triedNone) return;
    if (!methods.contains('password')) {
      return _disconnectWith(
          14, 'bye', 'the station offers no login this program knows');
    }
    final again = _askedOnce;
    _askedOnce = true;
    // Not awaited by the packets that follow: a station that closes the
    // connection while the person types is heard at once.
    unawaited(_askPassword(again));
  }

  Future<void> _askPassword(bool again) async {
    final pw = await ask.password(user, again);
    if (_closed) return;
    if (pw == null) return _disconnectWith(14, 'bye', 'not logged in');
    _sendAuth('password', pw);
  }

  // ---- the session ----

  void _openSession() {
    _sendPacket((SshWriter()
          ..byte(SshMsg.channelOpen)
          ..text('session')
          ..uint32(_local)
          ..uint32(localWindowSize)
          ..uint32(localMaxPacket))
        .bytes());
  }

  void _onOpened(Uint8List p) {
    final r = SshReader(p, 1);
    r.uint32();
    _remote = r.uint32();
    _remoteWindow = r.uint32();
    _remoteMax = r.uint32();
    _sendPacket((SshWriter()
          ..byte(SshMsg.channelRequest)
          ..uint32(_remote!)
          ..text('pty-req')
          ..boolean(false)
          ..text(term)
          ..uint32(cols)
          ..uint32(rows)
          ..uint32(0)
          ..uint32(0)
          ..string(const [0]))
        .bytes());
    if (ask.own.isNotEmpty) {
      _sendPacket((SshWriter()
            ..byte(SshMsg.channelRequest)
            ..uint32(_remote!)
            ..text('env')
            ..boolean(false)
            ..text(kSshOwn)
            ..text(ask.own.keys.join(',')))
          .bytes());
    }
    _sendPacket((SshWriter()
          ..byte(SshMsg.channelRequest)
          ..uint32(_remote!)
          ..text('shell')
          ..boolean(true))
        .bytes());
    _flush();
  }

  void _answer(bool ok) => _sendPacket((SshWriter()
        ..byte(ok ? SshMsg.channelSuccess : SshMsg.channelFailure)
        ..uint32(_remote ?? 0))
      .bytes());

  bool _showing = false;

  /// The station asked for something this program shows itself.
  Future<void> _showOwn(String name) async {
    final show = _showing ? null : ask.own[name];
    if (show == null) return _answer(false);
    var ok = false;
    _showing = true;
    try {
      ok = await show();
    } catch (_) {
      // It is told that nothing was shown, and goes on.
    }
    _showing = false;
    if (_closed) return;
    _giveWindow();
    _answer(ok);
  }

  void _onData(Uint8List p, int at) {
    final data = SshReader(p, at).string();
    _localWindow -= data.length;
    _consumed += data.length;
    if (_localWindow < 0) return _disconnect(2, 'window exceeded');
    if (!_output.isClosed) _output.add(Uint8List.fromList(data));
    // Not while nobody reads it: more than a window never waits here.
    if (!_showing) _giveWindow();
  }

  void _giveWindow() {
    if (_consumed < localWindowSize ~/ 2) return;
    _sendPacket((SshWriter()
          ..byte(SshMsg.channelWindowAdjust)
          ..uint32(_remote!)
          ..uint32(_consumed))
        .bytes());
    _localWindow += _consumed;
    _consumed = 0;
  }

  void _flush() {
    final r = _remote;
    if (r == null) return;
    while (_pending.isNotEmpty && _remoteWindow > 0 && !_closed) {
      final b = _pending.first;
      final room = [_remoteWindow, _remoteMax, localMaxPacket - 64]
          .reduce((a, c) => a < c ? a : c);
      final n = b.length <= room ? b.length : room;
      _sendPacket((SshWriter()
            ..byte(SshMsg.channelData)
            ..uint32(r)
            ..string(Uint8List.sublistView(b, 0, n)))
          .bytes());
      _remoteWindow -= n;
      if (n == b.length) {
        _pending.removeAt(0);
      } else {
        _pending[0] = Uint8List.sublistView(b, n);
      }
    }
  }

  void _sendClose() {
    final r = _remote;
    if (_closeSent || r == null) return;
    _closeSent = true;
    _sendPacket((SshWriter()
          ..byte(SshMsg.channelClose)
          ..uint32(r))
        .bytes());
  }
}
