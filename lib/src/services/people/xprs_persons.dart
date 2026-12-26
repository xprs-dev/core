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
 * Their private words are opened in memory for them alone. Nothing of theirs
 * is written to disk here, and nothing enters the message topics of the wapps
 * of this device: mail for its owner would count as delivered when a stranger
 * is the only one listening.
 */
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart' show MediaRef, NostrCrypto;

import '../linkcards/xprs_card_line.dart';
import '../log_service.dart';
import '../receive/wapp_delivery.dart';
import '../station/station_host.dart';
import '../web_chat_api.dart';
import '../xprs/xprs_archive.dart';
import '../xprs/xprs_body.dart';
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

class XprsPerson {
  XprsPerson(this.call, this.key,
      {this.api, this.onNotice, int Function()? nowMs})
      : pubHex = NostrCrypto.derivePublicKey(key.toRadixString(16).padLeft(64, '0')),
        _nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  final String call;
  final BigInt key;
  final String pubHex;

  /// The station door; tests give their own.
  final WebChatApi? api;
  WebChatApi? get _api => api ?? StationHost.instance.api;

  /// What the wapps they have open hear: each the topics it asked for
  /// (`xprs.message`, `xprs.reaction`, `xprs.status`).
  final Map<Object, (Set<String>, void Function(String topic, Map<String, dynamic> row))>
      _ears = {};

  /// [who] hears what is said on [topics], a set that may still grow.
  void listen(Object who, Set<String> topics,
          void Function(String topic, Map<String, dynamic> row) fn) =>
      _ears[who] = (topics, fn);
  void unlisten(Object who) => _ears.remove(who);

  bool _heard(String topic) => _ears.values.any((e) => e.$1.contains(topic));

  /// While mail is read back: the wapp it is read for.
  Object? _only;

  void _tell(String topic, Map<String, dynamic> row) {
    for (final e in _ears.entries.toList()) {
      if (_only != null && !identical(e.key, _only)) continue;
      if (e.value.$1.contains(topic)) e.value.$2(topic, row);
    }
  }

  /// Somebody wrote to them while no wapp here shows it.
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

  /// What `hal_xprs_post` does, as this person.
  XprsSendOutcome post(Map<String, dynamic> j) {
    String f(String k) => (j[k] ?? '').toString();
    if (j['hide'] == true) {
      onNotice?.call('Hiding part of a message does not work in a terminal yet.');
      return XprsSendOutcome.malformed;
    }
    final words = f('text').isNotEmpty && f('react').isEmpty && f('withdraw').isEmpty;
    if (words && wait > 0) {
      onNotice?.call('You can send one message per minute. Please wait $wait seconds.');
      return XprsSendOutcome.malformed;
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
        as: XprsAuthor(call: call, key: key, air: (w) => unawaited(_air(w))));
    if (r.ok && words) {
      final now = _nowMs();
      _said.removeWhere((_, t) => now - t > pace.inMilliseconds);
      _said[call] = now;
    }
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
    final hosted = _api?.roomServable(g, call);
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
  void hear(XprsPacket p, {required String bearer, bool replay = false}) {
    if (!_shown.contains(p.type) || !mayRead(p)) return;
    final from = NostrCrypto.bareCallsign(p['f'] ?? '').toUpperCase();
    final to = NostrCrypto.bareCallsign(p['d'] ?? '').toUpperCase();
    final mine = from == call;
    final mail = p.type == 'message' &&
        to.isNotEmpty && !to.startsWith('X5') && !xprsIsOpenGroupName(to);
    final author = mine
        ? Uint8List.fromList(HEX.decode(pubHex))
        : XprsArchive.instance.keyResolver?.call(from);
    String? clear = p['m'] ?? '';
    if (p.has('x')) {
      // Sealed: between the two of them, so either way the other key opens it.
      final other =
          mine ? XprsArchive.instance.keyResolver?.call(to) : author;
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
      _tell(
          'xprs.${whole.type}',
          WappDelivery.packetRow(whole, sig: sig, bearer: bearer, forUs: false)
            // The station decided that this person may read the room.
            ..['inRange'] = true);
      return;
    }
    if (mine && !replay) return; // their wapp drew it as it was said
    if (!_heard('xprs.message') && !mine && !replay && !p.has('edit') && !p.has('remove')) {
      // Heard once more, over another lane: told once.
      if (_told.length > 200) _told.clear();
      if (_told.add(xprsIdentifier(whole))) onMail?.call(from);
    }
    _tell('xprs.message', {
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
      if (replay) 'history': true,
      if (mine) 'own': true,
    });
  }

  /// The packets a wapp in a terminal shows as they are heard.
  static const Set<String> _shown = {'message', 'reaction', 'status'};

  /// How much of their mail is read back at login.
  static const int mailRows = 60;

  /// Their mail, held here: read back oldest first. Opening one is a curve
  /// operation, so each is a turn of its own and the station goes on working
  /// between them.
  /// Only to the wapp [to], when it is one that asked.
  Future<void> readMail({bool Function()? while_, Object? to}) async {
    final a = XprsArchive.instance;
    // What was heard in the last seconds is still waiting to be written.
    await a.flushNow();
    final rows = <Object?, Map<String, dynamic>>{
      for (final r in [
        ...a.query(types: const ['message'], to: [call], limit: mailRows),
        ...a.query(types: const ['message'], from: call, limit: mailRows),
      ])
        if ('${r['to'] ?? ''}'.isNotEmpty) r['id']: r,
    }.values.toList()
      ..sort((x, y) => (x['ts'] as int).compareTo(y['ts'] as int));
    for (final r in rows) {
      if (while_ != null && !while_()) return;
      final p = XprsPacket.parse('${r['wire'] ?? ''}');
      final d = p?['d'] ?? '';
      if (p == null || d.startsWith('X5') || xprsIsOpenGroupName(d)) continue;
      _only = to;
      hear(p, bearer: '${r['bearer'] ?? ''}', replay: true);
      _only = null;
      await Future<void>(() {});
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
  void leave(XprsPerson p) => _here.remove(p);

  /// A packet this station heard (XprsIngest). Signatures are checked on the
  /// crypto worker first, once for everybody; handed over in a turn of its
  /// own, because the caller may be inside a wapp's host call.
  void offer(XprsPacket p, {required String bearer}) {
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
