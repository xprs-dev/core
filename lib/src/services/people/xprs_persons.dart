/*
 * XprsPerson -- somebody logged in on this station with their own key, while
 * they are (app/docs/plan-ssh.md): what they may read here, what they say, and
 * what is said to them. A station has an owner; everybody else who uses XPRS
 * through it by hand is one of these.
 *
 * They are a visitor of the station, as a browser on its page is, only without
 * the browser: what they say is signed with their key and handed to the same
 * door (WebChatApi `/api/xprs/send`), which checks the signature, the rooms,
 * the moderation and the pace, and refuses to let anybody speak as the station.
 *
 * This station is only where they sit. Their mail is read from the archives they
 * declared as well as from this one, and what they do goes to those archives
 * ([XprsPersonArchives], XprsPersonCopies).
 *
 * Their private words are filed here sealed, as everybody's, and opened in
 * memory for them alone. Nothing of theirs is written to disk in the clear, and nothing enters the message topics of the wapps
 * of this device: mail for its owner would count as delivered when a stranger
 * is the only one listening.
 */
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart' show MediaRef, NostrCrypto;

import '../../platform/key_value_store.dart';
import '../bridges/email/xprs_email_bridge.dart';
import '../bridges/email/xprs_email_reader.dart';
import '../bridges/email/xprs_email_sender.dart';
import '../linkcards/xprs_card_line.dart';
import '../log_service.dart';
import '../mesh/mesh_service.dart';
import '../preferences_service.dart';
import '../receive/wapp_delivery.dart';
import '../station/station_api.dart';
import '../station/station_host.dart';
import '../web_chat_api.dart';
import '../xprs/xprs_archive.dart';
import '../xprs/xprs_body.dart';
import '../xprs/xprs_fetch.dart';
import '../xprs/xprs_group_index.dart' show xprsIsOpenGroupName;
import '../xprs/xprs_group_read.dart';
import '../xprs/xprs_groups.dart';
import '../xprs/xprs_id.dart';
import '../xprs/xprs_packet.dart';
import '../xprs/xprs_parts.dart';
import '../xprs/xprs_profiles.dart';
import '../xprs/xprs_publisher.dart';
import '../xprs/xprs_send.dart';
import '../xprs/xprs_sig.dart';
import '../xprs/xprs_vocab.dart';
import '../xprs/xprs_wapp_answers.dart';
import 'xprs_notices.dart';
import 'xprs_person_archives.dart';

class XprsPerson {
  XprsPerson(this.call, BigInt key,
      {this.api, this.onNotice, int Function()? nowMs, XprsPersonArchives? archives})
      : _archives = archives,
        _key = key,
        kvLock = null,
        pubHex = NostrCrypto.derivePublicKey(key.toRadixString(16).padLeft(64, '0')),
        _nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  /// Somebody who visits this station from a device of their own (the
  /// station API, a session proven with their key): the key stays there.
  /// They read what a visitor reads and use what a wapp keeps for them
  /// ([kvLock]); nothing is said or signed as them here ([hasKey]).
  XprsPerson.visitor(this.call, this.pubHex,
      {this.kvLock, this.api, this.onNotice, int Function()? nowMs})
      : _key = null,
        _nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  final String call;
  final BigInt? _key;

  /// Their private key, while they are logged in with it.
  BigInt get key => _key ?? (throw StateError('$call is a visitor: their key is not here'));
  bool get hasKey => _key != null;

  /// What opens what their wapps keep here ([personKvLock]), given by a
  /// visitor in place of the key it is made from; null: made from [key].
  final Uint8List? kvLock;

  /// A visitor's device, while it is there to say what they say here
  /// (station_text.dart hands it over with the next answer). Null: nothing
  /// is said for a visitor.
  void Function(Map<String, dynamic> post)? onDevicePost;
  final String pubHex;

  /// The station door; tests give their own.
  final WebChatApi? api;
  WebChatApi? get _api => api ?? StationHost.instance.api;
  WebChatApi? get station => _api;

  /// What the wapps they have open hear: each the topics it asked for
  /// (`xprs.message`, `xprs.reaction`, `xprs.status`).
  final Map<Object, (Set<String>, void Function(String topic, Map<String, dynamic> row))>
      _ears = {};

  /// [who] hears what is said on [topics], a set that may still grow.
  void listen(Object who, Set<String> topics,
          void Function(String topic, Map<String, dynamic> row) fn) =>
      _ears[who] = (topics, fn);
  void unlisten(Object who) => _ears.remove(who);

  // ---- their archives ----

  XprsPersonArchives? _archives;
  XprsPersonArchives get archives => _archives ??= XprsPersonArchives(
      call,
      StationVisitor(
          call: call,
          identityWire: () =>
              XprsPublisher.instance.identityWire(call, npub, key: key),
          sign: (w) {
            final p = XprsPacket.parse(w);
            return p == null ? null : xprsSign(p, key).encode();
          }),
      mailGateway: () => account.gateway);

  /// So many messages came from [archive], that this station did not have.
  void Function(String archive, int messages)? onArchive;

  /// They are in: what their archives hold is fetched, while they go on.
  Future<void> begin() async {
    _cameMs;
    await announce();
    if (_gone) return;
    await _readHere();
    await fromArchives();
    if (_gone || archives.all.isEmpty) return;
    // What comes in while they are here is told to the archives, not to us.
    _again = Timer.periodic(whileHere, (_) => check());
  }

  /// How often the archives are asked while the person is here: the pace of a
  /// phone somebody is looking at (architecture.md 4).
  static const Duration whileHere = Duration(minutes: 2);
  Timer? _again;
  late final int _cameMs = _nowMs();

  bool _gone = false;
  bool get gone => _gone;

  /// They left: what was opened for them is forgotten.
  void end() {
    _gone = true;
    _again?.cancel();
    final r = _reader;
    if (r != null) XprsEmailSender.instance.unlisten(call, _emailMoved);
    _reader = null;
    _mail.clear();
    _unopened.clear();
    _ears.clear();
  }

  int _archivesAtMs = 0;
  Future<void>? _fetching;

  /// What their archives hold and this station does not, handed to the wapps
  /// they have open. [sinceMs]: only newer.
  Future<void> fromArchives({int? sinceMs}) =>
      _fetching ??= _fromArchives(sinceMs).whenComplete(() {
        _fetching = null;
      });

  Future<void> _fromArchives(int? sinceMs) async {
    _archivesAtMs = _nowMs();
    final first = sinceMs == null, came = _cameMs;
    final work = <Future<void>>[];
    await archives.read((archive, rows) {
      work.add(() async {
        var n = 0;
        for (final r in rows) {
          if (_gone) return;
          final p = XprsPacket.parse('${r['wire'] ?? ''}');
          if (p == null || !_raw(p)) continue;
          final before = _mail.length;
          // Said since they came: news, like what is heard here.
          final news = !first && (xprsParseTs(p['ts']) ?? 0) > came - 60000;
          hear(p, bearer: 'internet', replay: !news, from_: archive);
          if (_mail.length > before) n++;
          await Future<void>(() {});
        }
        if (n > 0 && first && !_gone) onArchive?.call(archive, n);
      }());
    }, sinceMs: sinceMs, talk: (l) => l.forEach(XprsNotices.instance.note));
    await Future.wait(work);
  }

  /// How often a person who opens their mail again makes the archives work.
  static const Duration askAgain = Duration(seconds: 15);

  /// Somebody is looking at their mail: what is new is asked for.
  void check() {
    if (_gone || _nowMs() - _archivesAtMs < askAgain.inMilliseconds) return;
    // A little further back than the last time: a mail may take a moment to
    // be filed where it arrives.
    unawaited(fromArchives(
        sinceMs: _archivesAtMs - const Duration(minutes: 10).inMilliseconds));
  }

  /// Names [archive] as where their words and their mail are kept (9.12), and
  /// two more it knows (12.8.3): for somebody whose identity was made here and
  /// has none yet.
  Future<bool> keepAt(String archive) async {
    final three = MeshService.instance.threeArchives();
    final names = three.contains(archive.toUpperCase()) ? three : [archive, ...three.skip(1)];
    final p = xprsSign(
        XprsPacket.of({'t': 'mailbox', 'f': call, 'ts': xprsNowTs(), ...xprsArchiveFields(names.join(','))}),
        key);
    return p.fits && await _air([p.encode()]);
  }

  // ---- their e-mail (app/docs/plan-email.md) ----

  /// Their address at the archive of theirs that is an e-mail gateway. This
  /// station comes first when it is one and they declared it, and stands in
  /// when no archive of theirs is.
  XprsEmailAccount get account => XprsEmailBridge.instance.accountOf(call, key,
      at: XprsEmailBridge.here != null &&
              archives.copies.holdersOf(call).any(archives.copies.isHere)
          ? null
          : _archives?.emailGateway);

  /// Identities made on this station, and when. One costs nothing to make, so
  /// for [newFor] it writes e-mail only inside the domain: whoever makes them
  /// to mail strangers in bulk is not let out (the owner, 2026-12-26).
  static const Duration newFor = Duration(days: 3);
  static const String _madeKey = 'terminal.made';
  static KeyValueStore? Function() store = () => PreferencesService.instanceSync?.store;
  static Map<String, dynamic> _made() {
    try {
      return jsonDecode(store()?.getString(_madeKey) ?? '{}') as Map<String, dynamic>;
    } catch (_) {
      return {};
    }
  }

  /// [call] was made here now.
  static void noteMade(String call, {int? nowMs}) {
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final m = _made()..removeWhere((_, t) => now - (t as num) > newFor.inMilliseconds);
    m[call] = now;
    unawaited(store()?.setString(_madeKey, jsonEncode(m)));
  }

  /// Until when this person writes only inside the domain, or null.
  DateTime? get newUntil {
    final t = _made()[call];
    if (t is! num || _nowMs() - t >= newFor.inMilliseconds) return null;
    return DateTime.fromMillisecondsSinceEpoch(t.toInt() + newFor.inMilliseconds);
  }

  bool _sendMail(String to, String text, String re, String id) {
    final a = account, until = newUntil;
    if (until != null && !to.toLowerCase().endsWith('@${a.domain}')) {
      String two(int n) => '$n'.padLeft(2, '0');
      onNotice?.call('A new identity can write to addresses outside ${a.domain} '
          'from ${until.year}-${two(until.month)}-${two(until.day)} '
          '${two(until.hour)}:${two(until.minute)}.');
      return false;
    }
    return XprsEmailSender.instance
        .sendAs(a, to, text, re, id, air: (w) => unawaited(_air([w])));
  }

  XprsEmailReader? _reader;
  XprsEmailReader get reader {
    final have = _reader;
    if (have != null) return have;
    XprsEmailSender.instance.listen(call, _emailMoved);
    return _reader = XprsEmailReader.of(key,
        changed: _emailMoved,
        from: (ref, put, {required from, required max}) =>
            archives.file(ref, put, from: from, max: max));
  }

  void _emailMoved() => _tell('core.email', const {});

  /// What `hal_email` answers this person: a number, or what is written as
  /// JSON (the app's own verb, wapp_engine.dart, is the reference).
  Object? email(Map<String, dynamic> req) {
    String s(String k) => '${req[k] ?? ''}';
    final size = int.tryParse(s('size'));
    final a = account;
    final sender = XprsEmailSender.instance;
    switch (s('op')) {
      case 'state':
        return {
          'enabled': true,
          'receive': true,
          'send': true,
          'domain': a.domain,
          'gateway': a.gateway,
          'address': a.address,
          'may_send': a.maySend,
          'status': {'reachable': a.gatewayKey != null, 'receives': true,
            'sends': a.sendsOut ? 'on' : 'off', 'checked': _nowMs()},
        };
      case 'check':
        check();
        return 0;
      case 'open':
        reader.open(s('file'), gateway: s('gateway'), size: size, auto: req['auto'] == true);
        return 0;
      case 'mail':
        return reader.mail(s('file'));
      case 'attachment':
        reader.openAttachment(
            file: s('file'),
            sha256: s('sha256'),
            name: s('name'),
            gateway: s('gateway'),
            size: size,
            type: s('type'));
        return 0;
      case 'attachment_state':
        return reader.attachment(s('file'));
      case 'sending':
        reader; // from now on they are told
        final st = sender.standing(by: call, gateway: a.gateway);
        sender.clearSent(by: call);
        return st;
      case 'unsent':
        final u = sender.unsentOf(call);
        sender.clearUnsent(by: call);
        return u;
    }
    return -1;
  }

  bool _heard(String topic) => _ears.values.any((e) => e.$1.contains(topic));

  void _tell(String topic, Map<String, dynamic> row) {
    for (final (topics, fn) in _ears.values.toList()) {
      if (topics.contains(topic)) fn(topic, row);
    }
  }

  /// Somebody wrote to them while no wapp here shows it. An address: by e-mail.
  void Function(String from)? onMail;
  final Set<String> _told = {};

  /// Why something they said did not go out.
  void Function(String why)? onNotice;

  final int Function() _nowMs;
  String get _peer => '${WebChatApi.terminalPeer}$call';
  String get npub => NostrCrypto.encodeNpub(pubHex);

  // ---- saying ----

  /// One message a minute, however many sessions the person has open. What is
  /// not words (a like, taking something back) is left to the station's own
  /// pace.
  static const Duration pace = Duration(minutes: 1);
  static final Map<String, int> _said = {};

  /// Seconds until [call] may say something again; 0: now.
  int get wait {
    final left = pace.inMilliseconds - (_nowMs() - (_said[call] ?? -1 << 40));
    return left <= 0 ? 0 : (left + 999) ~/ 1000;
  }

  /// For tests.
  static void debugForgetPace() => _said.clear();

  /// [words] as they are sent: with a summary of the page behind their first
  /// link and its small picture attached, from the one place link cards come
  /// from (the station's, as for its web page). Whoever reads them contacts
  /// nobody. The words alone when there is no link, or the page says nothing
  /// in time.
  /// To one person ([to]) the words are sealed, and a picture that would leave
  /// no room for the link whole stays out.
  Future<String> compose(String words, {String? to}) async {
    final url = xprsFirstUrl(words);
    final card = _api?.linkCard;
    if (url == null || card == null || words.contains('file:')) return words;
    try {
      final c = await card(url).timeout(cardWait);
      if (c['ok'] != true) return words;
      final out = xprsWithCard(words, '${c['line'] ?? ''}');
      final pic = MediaRef.parse('${c['file'] ?? ''}');
      if (pic == null ||
          (to != null &&
              !xprsSealedKeepsWords(out,
                  from: call, to: to, file: pic.token.substring(5)))) {
        return out;
      }
      // The station holds the picture: others find it there.
      _api?.fileKept?.call(pic.sha256Hex);
      return '$out ${pic.token}';
    } catch (_) {
      return words;
    }
  }

  /// How long a page may take before the words go without it.
  static const Duration cardWait = Duration(seconds: 12);

  /// They said something at another station: the pace is one for all.
  void noteSaid() {
    final now = _nowMs();
    _said.removeWhere((_, t) => now - t > pace.inMilliseconds);
    _said[call] = now;
  }

  /// What `hal_xprs_post` does, as this person. [also]: who gets the signed wires
  /// beside this station and the archives they are for anyway.
  XprsSendOutcome post(Map<String, dynamic> j, {void Function(List<String> wires)? also}) {
    String f(String k) => (j[k] ?? '').toString();
    if (!hasKey && onDevicePost == null) {
      // A visitor signs on their own device; nothing is said for them here.
      onNotice?.call('Writing to others works from your own device, or after a login with your key.');
      return XprsSendOutcome.malformed;
    }
    if (j['hide'] == true) {
      onNotice?.call('Hiding part of a message does not work in a terminal yet.');
      return XprsSendOutcome.malformed;
    }
    final words = f('text').isNotEmpty && f('react').isEmpty && f('withdraw').isEmpty;
    if (words && wait > 0) {
      onNotice?.call('You can send one message per minute. Please wait $wait seconds.');
      return XprsSendOutcome.malformed;
    }
    if (!hasKey) {
      // Their key is on their device: it gets what was asked and says it
      // there, composed and signed as everything they say is (XprsSend.post).
      // Here it is on its way, as a message held for a key is.
      onDevicePost!(j);
      if (words) noteSaid();
      return const XprsSendOutcome(form: 'h', id: '', parts: 1);
    }
    final want = (j['want'] as num?)?.toInt() ?? 0;
    final r = XprsSend.instance.post(
        to: f('to').trim(),
        scope: f('scope').trim().toLowerCase(),
        text: f('text'),
        replyTo: f('r'),
        react: f('react'),
        editOf: f('edit'),
        withdraw: f('withdraw'),
        private: (want & 1) != 0,
        joinRequest: (want & 4) != 0,
        kind: f('kind').trim().toLowerCase(),
        tag: f('tag'),
        as: XprsAuthor(
            call: call,
            key: key,
            air: (w) {
              unawaited(_air(w));
              also?.call(w);
            },
            mail: _sendMail));
    if (r.ok && words) noteSaid();
    return r;
  }

  Future<bool> _air(List<String> wires) async {
    final a = _api;
    if (a == null) {
      onNotice?.call('Your message was not sent. This server takes no messages.');
      return false;
    }
    for (final w in wires) {
      final r = await a.handle(
          'POST', '/api/xprs/send', const {}, jsonEncode({'wire': w}),
          peer: _peer);
      if (r.status >= 300) {
        onNotice?.call('Your message was not sent: ${r.json['error'] ?? r.status}');
        return false;
      }
    }
    return true;
  }

  /// Say who this is, where the station has not heard the key yet: without it
  /// nobody can check what they sign.
  Future<void> announce() async {
    if (_api == null || XprsArchive.instance.keyResolver?.call(call) != null) {
      return;
    }
    final w = XprsPublisher.instance.identityWire(call, npub, key: key);
    if (w != null) await _air([w]);
  }

  // ---- their profile (XPRS.md 6.3.2) ----

  String get nick => XprsProfiles.instance.nickFor(call) ?? '';
  String get about => XprsProfiles.instance.decorationFor(call)?.about ?? '';

  /// State the name and the line about them, signed, for everybody. The
  /// picture, set on a phone, stays.
  Future<bool> setProfile({String? nick, String? about}) async {
    // One statement holds the name, the line and the picture. What this
    // station never heard would be taken from them by the new one, so their
    // archives are asked first.
    await archives.known();
    final d = XprsProfiles.instance.decorationFor(call);
    final wires = XprsPublisher.composeDecoration(
        call: call,
        nick: nick ?? d?.nick ?? '',
        about: about ?? d?.about ?? '',
        fileToken: d?.picture?.token ?? '',
        ts: xprsNowTs(),
        signingKey: key);
    return wires.isNotEmpty && await _air(wires);
  }

  // ---- reading ----

  /// Whether [p] is theirs to read here: what was said to everybody in a room
  /// this station shows visitors, an open or public group, a group they are
  /// in, and their own mail. Everything else is somebody else's.
  bool mayRead(XprsPacket p) {
    final from = NostrCrypto.bareCallsign(p['f'] ?? '').toUpperCase();
    final to = (p['d'] ?? '').trim().toUpperCase();
    if (to.isEmpty) {
      final s = (p['scope'] ?? '').trim();
      final room = s == 'local' || s == 'regional' ? s : 'global';
      return _api?.mayReadRoom(room, _peer, call) ?? room != 'local';
    }
    if (from == call || NostrCrypto.bareCallsign(to).toUpperCase() == call) {
      return true;
    }
    return to.startsWith('X5') ? mayReadGroup(to) : xprsIsOpenGroupName(to);
  }

  bool mayReadGroup(String g) {
    final hosted = _api?.roomReadable(g, call);
    if (hosted != null) return hosted;
    final role = XprsGroups.instance.rosterOf(g).roles[call] ?? XprsRole.none;
    return role == XprsRole.member ||
        role == XprsRole.mod ||
        role == XprsRole.admin ||
        XprsGroupRead.instance.isPublic(g);
  }

  List<Map<String, dynamic>> history(String ask) {
    final q = XprsHistoryAsk.parse(ask);
    // What was heard in the last seconds goes to be written.
    XprsArchive.instance.flushBeforeRead();
    // A group they open is read as a visitor of the page reads it: one this
    // station never kept is fetched from who holds it.
    for (final g in q.to ?? const <String>[]) {
      if (g.startsWith('X5') || xprsIsOpenGroupName(g)) _api?.onGroupRead?.call(g);
    }
    // Somebody's words may be in other archives than this one: opening them
    // here is the cue to fetch them, as in the app (XprsFetch).
    final about = q.about;
    if (about.isNotEmpty) {
      XprsFetch.instance.requestStation(about, reason: 'terminal');
    }
    return _readable(q);
  }

  List<Map<String, dynamic>> _readable(XprsHistoryAsk q) => xprsWappRows([
        for (final r in q.rows(reader: call))
          if (XprsPacket.parse('${r['wire'] ?? ''}') case final p? when mayRead(p))
            // `own` in the archive is this station's; here it is this person's.
            // A bot of the server was read as the reader's own words.
            {...r, 'own': NostrCrypto.bareCallsign(p['f'] ?? '').toUpperCase() == call}
      ], ownForeign: (_) => false);

  List<Map<String, dynamic>> groups() {
    final g = XprsGroups.instance;
    return xprsWappGroups(
        me: call,
        mine: {
          for (final c in g.known)
            if (g.rosterOf(c).admin == call) c: g.nickOf(c)
        },
        followed: const {},
        only: (c) => mayReadGroup(c) || g.rosterOf(c).offers.containsKey(call));
  }

  List<Map<String, String>> roster(String g) =>
      !xprsIsOpenGroupName(g) && !mayReadGroup(g)
          ? const []
          : xprsWappRoster(g,
              me: call, admin: XprsGroups.instance.rosterOf(g).admin == call);

  // ---- what is said while they are here ----

  final XprsPartTable _parts = XprsPartTable();

  /// [p], heard now or ([replay]) read back: handed on when it is theirs.
  void hear(XprsPacket p,
      {required String bearer, bool replay = false, String from_ = ''}) {
    if (_gone || !_shown.contains(p.type) || !mayRead(p)) return;
    // An e-mail address is written as it is; a callsign in capitals.
    String name(String? c) => (c ?? '').contains('@')
        ? c!.trim().toLowerCase()
        : NostrCrypto.bareCallsign(c ?? '').toUpperCase();
    final from = name(p['f']);
    final to = name(p['d']);
    final mine = from == call;
    // Sealed for them, or the notice of an e-mail: their own device opens it.
    if (!hasKey && (p.has('x') || from.contains('@') || to.contains('@'))) return;
    // E-mail is sealed between the person and the gateway: the address at the
    // other end has no key (XPRS.md 9.11.5).
    final byMail = from.contains('@') || to.contains('@');
    final gateway = !byMail
        ? ''
        : mine
            ? (p['relay'] ?? '').split(',').first.trim().toUpperCase()
            : XprsEmailBridge.instance.gatewayFor(p, ownKey: key);
    final mail = p.type == 'message' &&
        to.isNotEmpty && !to.startsWith('X5') && !xprsIsOpenGroupName(to);
    final author = mine
        ? Uint8List.fromList(HEX.decode(pubHex))
        : XprsArchive.instance.keyResolver?.call(from);
    String? clear = p['m'] ?? '';
    if (p.has('x')) {
      // Sealed: between the two of them, so either way the other key opens it.
      final Uint8List? other;
      if (byMail) {
        final k = XprsEmailBridge.instance.keyOf(gateway);
        other = k == null ? null : Uint8List.fromList(HEX.decode(k));
      } else {
        other = mine ? XprsArchive.instance.keyResolver?.call(to) : author;
        if (other == null && mail) return _needsKey(mine ? to : from, p, from_);
      }
      clear = !mail || other == null
          ? null
          : xprsReadBody(p, ownKey: key, senderKeyHex: HEX.encode(other)).clear;
      if (clear == null) return;
    }
    var whole = p;
    if (p.has('n')) {
      final done = _parts.offer(p, clear: clear);
      if (done == null) return;
      clear = done.text;
      whole = done.sig == null ? done.packet : done.packet.with_('sig', done.sig!);
    }
    // Opening it is the proof of who wrote it (9.2).
    final sig = p.has('x')
        ? XprsSigState.verified.name
        : whole.has('sig')
            ? xprsVerify(whole, author).name
            : XprsSigState.unsigned.name;
    if (sig == XprsSigState.forged.name) return;
    if (!mail) {
      if (mine && !replay && whole.type == 'message') return;
      final row = WappDelivery.packetRow(whole, sig: sig, bearer: bearer, forUs: false)
        // The station decided that this person may read the room.
        ..['inRange'] = true;
      // One about a message between two is wanted by a wapp opened later.
      if (to.isNotEmpty && !to.startsWith('X5') && !xprsIsOpenGroupName(to)) {
        // Their own like, read back: Chat draws it where it was given. Heard now,
        // it was drawn as they gave it.
        _hold('xprs.${whole.type}', xprsIdentifier(whole), mine ? {...row, 'own': true} : row);
      }
      _tell('xprs.${whole.type}', mine && replay ? {...row, 'own': true} : row);
      return;
    }
    if (mine && !replay) _raw(p);
    if (!_heard('xprs.message') && !mine && !replay && !p.has('edit') && !p.has('remove')) {
      // Heard once more, over another lane: told once.
      if (_told.length > 200) _told.clear();
      if (_told.add(xprsIdentifier(whole))) onMail?.call(from);
    }
    final row = {
      'id': xprsIdentifier(whole),
      'type': 'message',
      'from': mine ? to : from,
      'call': mine ? to : from,
      'sig': sig,
      'to': '',
      'content': (whole['remove'] ?? '') == 'message' ? '' : clear,
      'title': '',
      'ts': xprsParseTs(p['ts']),
      'forUs': true,
      'bearer': bearer,
      'rssi': 0,
      'file': p['file'] ?? '',
      'size': p['size'] ?? '',
      'name': p['name'] ?? '',
      'obfuscated': p.has('xr'),
      'sealed': p.has('x'),
      'edit': p['edit'] ?? '',
      'remove': (p['remove'] ?? '') == 'message' ? (p['r'] ?? '') : '',
      'r': p.has('remove') ? '' : (p['r'] ?? ''),
      'tag': whole['tag'] ?? p['tag'] ?? '',
      if (byMail) 'network': 'email',
      if (byMail) 'gateway': gateway,
      if (replay) 'history': true,
      if (mine) 'own': true,
    };
    // Told live now, read back to a wapp opened later.
    _hold('xprs.message', '${row['id']}', {...row, 'history': true});
    if (mine && !replay) return; // their wapp drew it as it was said
    _tell('xprs.message', row);
  }

  /// What was opened for them since they came, for the wapps they open: in
  /// memory, the newest [held].
  final Map<String, (String, Map<String, dynamic>)> _mail = {};
  static const int held = 1500;
  void _hold(String topic, String id, Map<String, dynamic> row) {
    _mail['$topic $id ${row['edit'] ?? ''}${row['remove'] ?? ''}'] = (topic, row);
    if (_mail.length > held) _mail.remove(_mail.keys.first);
  }

  /// The packets looked at already, by what they are: opening one costs a
  /// curve operation, and several archives hold the same. False: seen before.
  final Set<String> _seen = {};
  bool _raw(XprsPacket p) {
    if (_seen.length > 6000) _seen.clear();
    return _seen.add('${xprsIdentifier(p)} ${p['n'] ?? ''}');
  }

  /// Sealed by somebody whose key this station has not heard: the archives are
  /// asked for it, [archive] first, and then it is opened.
  final Map<String, List<XprsPacket>> _unopened = {};
  void _needsKey(String who, XprsPacket p, String archive) {
    final waiting = _unopened[who];
    if (waiting != null) {
      if (waiting.length < 200) waiting.add(p);
      return;
    }
    if (_unopened.length >= 50) return;
    _unopened[who] = [p];
    unawaited(XprsFetch.instance
        .requestKeys(who, reason: 'a message for $call', first: [
      if (archive.isNotEmpty) archive,
      ...xprsVia(p).reversed,
    ]).then((_) {
      final l = _unopened.remove(who) ?? const [];
      if (_gone || XprsArchive.instance.keyResolver?.call(who) == null) return;
      for (final q in l) {
        hear(q, bearer: 'internet', replay: true);
      }
    }));
  }

  /// The packets a wapp in a terminal shows as they are heard.
  static const Set<String> _shown = {'message', 'reaction', 'status'};

  /// How much of their mail is opened at login, and of a conversation when they
  /// go into it. The rest stays on disk.
  static const int mailRows = 60, talkRows = 200;

  /// The newest of what [other] and they said to each other, from the disk, for
  /// the wapps that listen: what is shown already is not opened again.
  Future<void> readWith(String other) async {
    final a = XprsArchive.instance;
    if (_gone || other.isEmpty || other.startsWith('#') || other.contains('@')) return;
    await a.flushNow();
    const types = ['message', 'reaction'];
    final rows = [
      ...await a.queryLater(types: types, from: other, to: [call], limit: talkRows),
      ...await a.queryLater(types: types, from: call, to: [other], limit: talkRows),
    ]..sort((x, y) => (x['ts'] as int).compareTo(y['ts'] as int));
    for (final r in rows) {
      if (_gone) return;
      final p = XprsPacket.parse('${r['wire'] ?? ''}');
      if (p == null || !_raw(p)) continue;
      hear(p, bearer: '${r['bearer'] ?? ''}', replay: true);
      await Future<void>(() {});
    }
  }

  Future<void>? _here;

  /// Their mail held on this station, opened once a login, oldest first.
  /// Opening one is a curve operation, so each is a turn of its own and the
  /// station goes on working between them. They are looked up on the archive's
  /// reading thread.
  Future<void> _readHere() => _here ??= () async {
        final a = XprsArchive.instance;
        // What was heard in the last seconds is still waiting to be written.
        await a.flushNow();
        const types = ['message', 'reaction'];
        final rows = <Object?, Map<String, dynamic>>{
          for (final r in [
            ...await a.queryLater(types: types, to: [call], limit: mailRows),
            // Apart: a busy conversation must not push out the letters.
            ...await a.queryLater(types: const ['message'], to: [call], fromEmail: true, limit: mailRows),
            ...await a.queryLater(types: types, from: call, limit: mailRows),
          ])
            if ('${r['to'] ?? ''}'.isNotEmpty) r['id']: r,
        }.values.toList()
          ..sort((x, y) => (x['ts'] as int).compareTo(y['ts'] as int));
        for (final r in rows) {
          if (_gone) return;
          final p = XprsPacket.parse('${r['wire'] ?? ''}');
          final to = p?['d'] ?? '';
          if (p == null || to.startsWith('X5') || xprsIsOpenGroupName(to) || !_raw(p)) continue;
          hear(p, bearer: '${r['bearer'] ?? ''}', replay: true);
          await Future<void>(() {});
        }
      }();

  /// When [row] was said, epoch ms: a message says it as a number, a like as its
  /// packet does.
  static int timeOf(Map<String, dynamic> row) => switch (row['ts']) {
        final num n => n.toInt(),
        final Object? t => xprsParseTs('${t ?? ''}') ?? 0,
      };

  /// Their mail as far as it was opened: (topic, row), theirs and to them.
  Iterable<(String, Map<String, dynamic>)> get mail => _mail.values;

  /// Done when what this station holds of it is opened.
  Future<void> mailHere() => _readHere();

  /// What is known of their mail, for [who], a wapp just opened that listens
  /// ([listen]); what their archives add later comes as it arrives.
  Future<void> readMail({required Object who, bool Function()? while_}) async {
    if (!hasKey) onNotice?.call('Private messages are sealed for you. Your own device opens them, in Chat.');
    await _readHere();
    final rows = _mail.values.toList()..sort((x, y) => timeOf(x.$2).compareTo(timeOf(y.$2)));
    for (final (topic, row) in rows) {
      if (while_ != null && !while_()) return;
      final ear = _ears[who];
      if (ear != null && ear.$1.contains(topic)) ear.$2(topic, row);
    }
  }
}

/// Everybody logged in on this station now.
class XprsPersons {
  XprsPersons._();
  static final XprsPersons instance = XprsPersons._();

  final Set<XprsPerson> _here = {};
  Iterable<XprsPerson> get here => _here;

  void enter(XprsPerson p) => _here.add(p);
  void leave(XprsPerson p) {
    _here.remove(p);
    p.end();
  }

  /// A packet this station heard (XprsIngest). Signatures are checked on the
  /// crypto worker first, once for everybody; handed over in a turn of its
  /// own, because the caller may be inside a wapp's host call.
  void offer(XprsPacket p, {required String bearer}) {
    XprsNotices.instance.note(p);
    if (_here.isEmpty || !XprsPerson._shown.contains(p.type)) return;
    final key = p.has('sig')
        ? XprsArchive.instance.keyResolver
            ?.call(NostrCrypto.bareCallsign(p['f'] ?? ''))
        : null;
    unawaited(Future(() => xprsWarmVerdict(p, key)).then((_) {
      for (final who in _here.toList()) {
        try {
          who.hear(p, bearer: bearer);
        } catch (e) {
          LogService.instance.add('terminal: ${p.type} not shown: $e');
        }
      }
    }));
  }
}
