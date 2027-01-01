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
import 'ssh_packets.dart';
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

  /// Is what was typed at the password question a private key? On a connection
  /// that is [SshConnection.held] nothing else is given to [password].
  final bool Function(String typed)? isKey;

  /// What somebody reads on such a connection, before the question: how long
  /// it lasts, and what they can do. [newcomer]: they have no key yet.
  final String Function(Duration held, bool newcomer)? heldWords;

  /// Said before login, once (SSH_MSG_USERAUTH_BANNER). Empty: nothing.
  final String banner;

  const SshDoor({
    this.keyAllowed,
    this.guest,
    required this.session,
    this.password,
    this.ended,
    this.isKey,
    this.heldWords,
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

  /// The door found that this is a program, or somebody trying their luck.
  void blame(DoorOffence what) => _c.blame?.call(what);

  /// Somebody who was let in with nothing to prove holds an identity now:
  /// they keep their seat as if they had logged in ([DoorStage.inside]).
  void seated() => _c._seated = true;

  /// End this session with [exitStatus].
  @override
  void close([int exitStatus = 0]) {
    if (_closed) return;
    _closed = true;
    _answered(false);
    _c._channelEnd(_ch, exitStatus);
    _input.close();
    _resized.close();
  }

  bool get closed => _closed;

  /// What the program at the other end shows itself ([shown]), as it said when
  /// the session began: names of wapps. Empty for any other SSH client.
  Set<String> get own => _ch.own;

  Completer<bool>? _asked;

  /// Asks the program at the other end to show its own [name] now. True when
  /// the person is back from there, false when it did not show it. The station
  /// learns nothing else, and what it writes meanwhile is seen afterwards.
  Future<bool> shown(String name) {
    if (_closed || _asked != null || !own.contains(name)) return Future.value(false);
    final asked = _asked = Completer<bool>();
    _c._askToShow(_ch, name);
    return asked.future;
  }

  void _answered(bool yes) {
    final a = _asked;
    _asked = null;
    a?.complete(yes);
  }

  void _gone() {
    if (_closed) return;
    _closed = true;
    _answered(false);
    _input.close();
    _resized.close();
  }
}

/// What `xprs` and a station say to each other inside a session, beside SSH's
/// own words: which wapps the program shows itself, said with the session as
/// this variable (names with commas between), and the request to show one,
/// whose answer comes when the person is back from it.
const String kSshOwn = 'XPRS_OWN', kSshShowOwn = 'xprs-own';

class _Channel {
  final int local;
  final int remote;
  int remoteWindow;
  final int remoteMax;
  int localWindow;
  int consumed = 0;
  // Empty until the client asks for a terminal: a program, not a person.
  String term = '';
  int cols = 80, rows = 24;
  SshSession? session;
  Set<String> own = const {};
  final List<Uint8List> pending = [];
  bool eofSent = false, closeSent = false, closeSeen = false;
  int? endStatus;
  _Channel(this.local, this.remote, this.remoteWindow, this.remoteMax,
      this.localWindow);
}

class SshConnection implements DoorConnection {
  static const String version = 'SSH-2.0-XPRS_1.0';
  static const int maxPacket = SshPackets.maxPacket;
  static const int localWindowSize = 2 * 1024 * 1024;
  static const int localMaxPacket = 32768;

  /// What may wait here unread: little from somebody who has not logged in,
  /// and never more than the windows we gave could fill.
  static const int maxWaitingBefore = 256 * 1024;
  static const int maxWaiting = 8 * 1024 * 1024;

  /// Login tries on one connection, as OpenSSH bounds them.
  static const int maxAuthTries = 10;

  /// The same while [held]: what a client asks first, and three answers.
  static const int maxHeldTries = 4;

  /// Keys offered to a door that takes none (an agent offers all it has
  /// before the client asks for the password): not tries, up to this many.
  static const int maxKeyOffers = 20;

  /// What somebody who is not inside yet may send in all: a login is a few
  /// kilobytes.
  static const int maxBefore = 64 * 1024;

  /// Session channels opened over the life of one connection.
  static const int maxChannelsEver = 64;

  /// New keys the client may ask for in a minute, once it is inside; before
  /// that the first exchange is the only one. Each costs the station a key
  /// exchange.
  static const int maxRekeysAMinute = 10;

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

  /// Told what this client did wrong ([DoorSeats] holds its place back).
  final void Function(DoorOffence what)? blame;

  /// The place of this client is held back for so long ([DoorPenalties]):
  /// somebody with their private key logs in as always, and nobody else.
  final Duration held;
  bool get _keyOnly => held > Duration.zero;

  SshConnection({
    this.peer = '',
    this.blame,
    this.held = Duration.zero,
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
  SshKeys? _rx, _tx, _rxNext, _txNext;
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
  int _tries = 0, _keyOffers = 0, _before = 0, _channelsEver = 0;
  int _commands = 0;
  bool _heldSaid = false, _shown = false;
  bool _seated = false, _answering = false, _mayExchange = false;
  final List<int> _rekeys = [];

  @override
  DoorStage get stage => !_shown
      ? DoorStage.handshake
      : !_authed
          ? DoorStage.login
          : _loggedInBy != 'guest' || _seated
              ? DoorStage.inside
              // Let in with nothing to prove: somebody at the welcome once a
              // terminal is open, until then no further than a login.
              : _channels.values.any((c) => c.session != null)
                  ? DoorStage.newcomer
                  : DoorStage.login;

  @override
  bool get answering => _answering;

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
    if (stage != DoorStage.inside && (_before += bytes.length) > maxBefore) {
      return _disconnect(2, 'too much before the login');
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
    SshTaken? t;
    try {
      t = SshPackets.take(_buf, _rx);
    } on SshPacketException catch (e) {
      _disconnect(2, e.what);
      return null;
    }
    if (t == null) return null;
    _buf = Uint8List.sublistView(_buf, t.used);
    _rxSeq = (_rxSeq + 1) & 0xffffffff;
    return t.payload;
  }

  void _sendPacket(Uint8List payload, {bool urgent = false}) {
    if (_closed) return;
    // Between our KEXINIT and our NEWKEYS only key exchange may go out.
    if (_kexing && !urgent) {
      _heldOut.add(payload);
      return;
    }
    final out = SshPackets.seal(payload, _tx);
    _txSeq = (_txSeq + 1) & 0xffffffff;
    send(out);
  }

  static Uint8List _random(int n) => SshPackets.random(n);

  void _disconnect(int reason, String why) {
    if (_closed) return;
    // 2 and 3: the protocol was broken, or the key exchange.
    if (reason == 2 || reason == 3) blame?.call(DoorOffence.fault);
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
    // One exchange for each time it is asked for.
    if (_mayExchange || (_firstKex && _shown)) {
      return _disconnect(2, 'key exchange asked twice');
    }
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
    if (!_firstKex) {
      // New keys, asked by the client: only by somebody inside, and not in a
      // loop.
      final now = DateTime.now().millisecondsSinceEpoch;
      _rekeys.removeWhere((t) => now - t > 60000);
      if (stage != DoorStage.inside || _rekeys.length >= maxRekeysAMinute) {
        return _disconnect(2, 'too many key exchanges');
      }
      _rekeys.add(now);
    }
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
    _mayExchange = true;
    // A guessed first packet that guessed wrong is skipped (RFC 4253 7).
    _skipGuess = guess && (kex.first != k || hostAlgs.first != h);
  }

  Future<void> _onEcdhInit(Uint8List p) async {
    final r = SshReader(p, 1);
    final qc = r.string();
    if (!_mayExchange) return _disconnect(2, 'key exchange not asked for');
    _mayExchange = false;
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
    // Our part of the handshake is done. The client answers when the person
    // has said that this is the station they meant ("Are you sure you want to
    // continue connecting?"): that is the time of the login, not a program
    // that says nothing (2027-01-01: people were cut off reading it).
    _shown = true;

    Uint8List derive(String letter, int n) =>
        SshPackets.derive(letter, n, kMp, hash, _sessionId!);

    _rxNext = SshKeys(derive('C', _keyLen), derive('A', 12));
    _txNext = SshKeys(derive('D', _keyLen), derive('B', 12));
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
      case SshMsg.channelSuccess:
      case SshMsg.channelFailure:
        // The one thing asked of a client ([SshSession.shown]).
        _typed();
        _channels[SshReader(p, 1).uint32()]?.session?._answered(t == SshMsg.channelSuccess);
        return;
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

  void _failure({bool wrong = false}) {
    if (++_tries > (_keyOnly ? maxHeldTries : maxAuthTries)) {
      blame?.call(DoorOffence.tries);
      return _disconnect(14, 'too many tries');
    }
    if (wrong) blame?.call(DoorOffence.wrong);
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
    final guest = door.guest?.call(user) ?? false;
    if (_keyOnly && !_heldSaid) {
      _heldSaid = true;
      final w = door.heldWords?.call(held, guest) ?? '';
      if (w.isNotEmpty) _say(w);
    }
    if (guest) {
      return _keyOnly
          ? _disconnect(11, 'try again later')
          : _success(user, 'guest');
    }
    if (method == 'publickey' && door.keyAllowed == null) {
      // Nothing was tried: the client goes on to the password.
      if (++_keyOffers <= maxKeyOffers) _tries--;
      return _failure();
    }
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
      return _failure(wrong: true);
    }
    if (method == 'password' && door.password != null) {
      // TRUE asks to change the password, which is done from the app.
      if (r.boolean()) return _failure();
      final typed = r.text();
      // Not even looked at, so guessing from there costs nobody anything: not
      // the station, and not the person whose callsign is tried.
      if (_keyOnly && !(door.isKey?.call(typed) ?? false)) return _failure();
      final SshPasswordVerdict v;
      _answering = true;
      try {
        v = await door.password!(user, typed, peer, (t) {
          if (!_closed) _say(t);
        });
      } finally {
        _answering = false;
      }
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
      return _failure(wrong: true);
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
    if (++_channelsEver > maxChannelsEver) {
      return _disconnect(2, 'too many sessions');
    }
    // Somebody let in with nothing to prove has one session at a time. Some
    // clients ask for a second one beside the terminal (for files): that one
    // is refused, and the person at the welcome stays.
    final second = _loggedInBy == 'guest' &&
        !_seated &&
        _channels.values.any((c) => !(c.session?.closed ?? false));
    if (type != 'session' || second || _channels.length >= 8) {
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
        ok = true; // of all others: heard, not used
        if (r.text() == kSshOwn) {
          final name = RegExp(r'^[a-z0-9][a-z0-9_-]{0,31}$');
          ch.own = r.text().split(',').where(name.hasMatch).take(8).toSet();
        }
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
          // One command from somebody without an account is a slip, or a
          // client that looks where it is. The next one is a program.
          if (_loggedInBy == 'guest' &&
              !_seated &&
              (cmd != null || ch.term.isEmpty) &&
              ++_commands > 1) {
            blame?.call(DoorOffence.program);
            return _disconnect(11, 'open a terminal');
          }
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

  void _askToShow(_Channel ch, String name) => _sendPacket((SshWriter()
        ..byte(SshMsg.channelRequest)
        ..uint32(ch.remote)
        ..text(kSshShowOwn)
        ..boolean(true)
        ..text(name))
      .bytes());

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
