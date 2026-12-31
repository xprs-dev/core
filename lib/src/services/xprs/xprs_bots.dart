/*
 * XprsBots -- the bots this install runs (XPRS.md 3.3).
 *
 * A bot is a station with an `X2` callsign: a keypair of its own, "whose
 * private half the machine that runs it holds". This is that holding. What
 * the bot DOES is a wapp's business (what a command word means, what to
 * answer); everything that needs the key or the wire is here:
 *
 *   - making the key, and keeping it with the profile that owns the bot
 *     (`xprs/bots.json` in the profile's storage, encrypted when the profile
 *     is). A wapp names a bot by callsign and never sees the key;
 *   - signing what the bot says: the publisher asks [scalarFor] for a wire
 *     whose `f:` is one of ours (the third signer beside the person's `X1`
 *     and the device's `X3`);
 *   - the gate of section 11.4 for what is addressed to it, in the order the
 *     firmware and XprsDeviceAdmin use: a command is never carried (`via:`),
 *     its signature verifies, it is fresh (300 s, or `until:`), its sender is
 *     on the bot's list, and a repeat is answered again and acted on once.
 *     Every refusal is said out loud with the code 11.1 gives it;
 *   - the budget of section 30.2: so many packets an hour from one sender,
 *     `429` past it;
 *   - opening a message sealed to the bot (6.2), which only the key can.
 *
 * What passes is handed to whoever runs bots on [topic], one row per packet,
 * and the answer comes back through [say]. A bot that is switched off hears
 * nothing and says nothing.
 *
 * Nothing here knows a wapp (docs/architecture.md 3): `runner` is a word the
 * owner of the bot wrote and reads back.
 */
library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart'
    show NostrCrypto, NostrKeyGenerator;

import '../bridges/xprs_router.dart';
import '../../profile/device_identity.dart';
import '../../profile/profile_service.dart';
import '../events/wapp_event_broker.dart';
import '../linkcards/xprs_card_line.dart';
import '../log_service.dart';
import '../receive/wapp_delivery.dart';
import 'xprs_lxmf_bridge.dart';
import 'xprs_archive.dart';
import 'xprs_carried.dart';
import 'xprs_bot_archive.dart';
import 'xprs_body.dart';
import 'xprs_id.dart';
import 'xprs_mailbox.dart' show XprsMailbox;
import 'xprs_origin.dart';
import 'xprs_packet.dart';
import 'xprs_parts.dart';
import 'xprs_presence.dart' show xprsNetworkOf;
import 'xprs_publisher.dart';
import 'xprs_sig.dart';
import 'xprs_vocab.dart';

/// One bot: what anybody may know of it. The key is not here.
class XprsBot {
  XprsBot({
    required this.callsign,
    required this.npub,
    this.nick = '',
    this.about = '',
    this.runner = '',
    this.on = false,
    this.allow = 'owner',
    this.talk = 'all',
    this.reach = 'global',
    this.perHour = XprsBots.defaultPerHour,
    Map<String, List<String>>? ids,
  }) : ids = ids ?? {};

  final String callsign;
  final String npub;

  /// The name it gives itself in its `t:identity` (6.3.1).
  String nick;

  /// A line about itself (6.3.2): what it does, which words it knows.
  String about;

  /// Whoever runs it, in that owner's own words. Opaque here.
  String runner;

  /// Running: it hears what is addressed to it and may speak.
  bool on;

  /// Who may COMMAND it (11.4): `owner` (the profiles on this device),
  /// `all`, or a comma-separated list of callsigns (the owners are always
  /// on it). Anybody may write to it; this is about `t:command`.
  String allow;

  /// Who it ANSWERS when written to: `all`, `owner`, or a comma-separated
  /// list of callsigns (the owners are always on it). Somebody not on it
  /// gets no answer and no receipt: the bot is not there for them.
  String talk;

  /// How far it reaches (9.11): `global`, `regional` or `local`. It is
  /// announced with that scope, so only stations within it learn it is
  /// there, and it takes only what arrived on a bearer of that class or a
  /// narrower one: a `local` bot answers the room it is in and nothing that
  /// came over the internet.
  String reach;

  /// Packets it takes from one sender in an hour (30.2).
  int perHour;

  /// Its other identities (6.3.3), per `idtype:`: its accounts on other
  /// networks, as a person states theirs from the profile. Aired with its
  /// key binding, one signed packet per kind.
  Map<String, List<String>> ids;

  Map<String, dynamic> toJson() => {
        'callsign': callsign,
        'npub': npub,
        'nick': nick,
        'about': about,
        'runner': runner,
        'on': on,
        'allow': allow,
        'talk': talk,
        'reach': reach,
        'perHour': perHour,
        if (ids.isNotEmpty) 'ids': ids,
      };
}

class XprsBots {
  XprsBots._();
  static final XprsBots instance = XprsBots._();

  /// What a runner subscribes to: one row per packet that passed the gate.
  static const String topic = 'xprs.bot';

  /// The list changed (made, removed, switched, renamed).
  static const String changedTopic = 'core.bots';

  static const int defaultPerHour = 30;
  static const int maxBots = 16;
  static const String _file = 'xprs/bots.json';

  /// 11.4: a command is good for 300 seconds from its `ts:`.
  static const int commandWindowMs = 300 * 1000;

  final Map<String, XprsBot> _bots = {};
  final Map<String, String> _nsec = {};
  final Map<String, BigInt> _scalar = {};
  bool _loaded = false;
  final Map<String, int> _announcedAt = {};

  // ── seams, so the whole gate runs in a unit test ──────────────────────

  /// Read and write the stored list. Default: each bot's own archive
  /// (XprsBotArchive, `bots/bot_<CALL>.zx`), its key and gate under
  /// `identity`.
  Future<Map<String, dynamic>?> Function() read = _readArchives;
  Future<void> Function(Map<String, dynamic> doc) write = _writeArchives;

  /// The messages a bot was handed, by identifier, oldest first: read once
  /// per run and written as each is handed over, in the bot's own archive
  /// (`heard`). Kept in memory alone, every restart forgot them, and the
  /// copies other stations still held were answered all over again: one
  /// question got four answers on four days (n5, 2026-12-26).
  List<String> Function(String call) readHeard = _readHeard;
  void Function(String call, List<String> ids) writeHeard = _writeHeard;

  static List<String> _readHeard(String call) {
    try {
      final v = jsonDecode(XprsBotArchive.of(call)?.text('heard') ?? '[]');
      return v is List ? [for (final id in v) '$id'] : const [];
    } catch (_) {
      return const [];
    }
  }

  static void _writeHeard(String call, List<String> ids) =>
      XprsBotArchive.of(call)?.putJson('heard', ids);

  /// A removed bot's archive goes, whole.
  Future<void> Function(String call) forget = XprsBotArchive.delete;

  /// Air one composed wire (the publisher signs it by its `f:`).
  Future<void> Function(String wire)? air;

  /// Air a wire exactly as it is, unsigned: another network's words a bot
  /// carried in as a gateway (XPRS.md 9.11.5).
  Future<void> Function(String wire)? airAsIs;

  /// The card of a link (`xprsLinkCardJson`, the one maker), for a message a
  /// bot carries in from another network: a reader sees what a link is
  /// before opening it, and only this station asked the site. Null: links
  /// are carried bare.
  Future<Map<String, dynamic>> Function(String url)? linkCard;

  /// The sender's public key (x-only), or null when it is not known.
  Uint8List? Function(String callsign) keyOf =
      (c) => XprsArchive.instance.keyResolver?.call(c);

  /// Teach the key resolver a bot's key (callsign, x-only hex): a station
  /// never hears its own announcement, and the person on this phone seals
  /// to the bot and checks what it signs like anybody else.
  void Function(String callsign, String pubHex)? bind;

  /// Ask the network for [callsign]'s key (its `t:identity`), when a
  /// message sealed by somebody unknown arrives.
  void Function(String callsign)? askKey;

  /// Where to write to this install over Reticulum (`lx:`), which is where
  /// its bots are reached too. Null when it has no address.
  String? Function()? lx;

  /// Where this install's mail is kept (9.12), in order of preference: a
  /// bot is reached where its host is, so it names the same stations.
  List<String> Function()? holds;

  /// Hand one wire to one station by name (a holder of mail, an archiver).
  Future<bool> Function(String call, String wire)? handTo;

  /// Everybody besides the sender who holds a copy of [source] and must
  /// hear its receipt (the relays in `via:`, the sender's mailboxes).
  List<String> Function(XprsPacket source, String bot)? receiptHolders;

  /// The callsigns that own every bot here: the profiles on this device.
  List<String> Function() owners = () => DeviceIdentity.instance.localOwners();

  /// Hand a row to the runners. Returns how many took it.
  int Function(String topic, String json) publish =
      (t, j) => WappEventBroker.instance.publish('core', t, j);

  int Function() nowMs = () => DateTime.now().millisecondsSinceEpoch;

  // ── counters, for /api and the log ────────────────────────────────────
  int delivered = 0;
  int refused = 0;
  int overBudget = 0;
  int repeats = 0;
  int outOfReach = 0;
  int unopened = 0;
  int notAnswered = 0;

  static Future<Map<String, dynamic>?> _readArchives() async {
    await _moveList();
    final list = <Map<String, dynamic>>[];
    for (final c in await XprsBotArchive.calls()) {
      final id = XprsBotArchive.of(c)?.json('identity');
      if (id != null) list.add(id);
    }
    return {'bots': list};
  }

  static Future<void> _writeArchives(Map<String, dynamic> doc) async {
    for (final e in (doc['bots'] as List? ?? const [])) {
      if (e is! Map) continue;
      XprsBotArchive.of((e['callsign'] ?? '').toString())?.putJson('identity', e);
    }
  }

  /// Bots made before each was its own archive were one list
  /// (`xprs/bots.json`): each goes into its archive once, keys included,
  /// and the list is deleted.
  static Future<void> _moveList() async {
    final st = ProfileService.instance.activeProfileStorage();
    if (st == null || !await st.exists(_file)) return;
    try {
      final doc = await st.readJson(_file);
      await _writeArchives(doc ?? const {});
      await st.delete(_file);
      LogService.instance.add('bots: moved into their archives');
    } catch (e) {
      LogService.instance.add('bots: the old list did not move: $e');
    }
  }

  static String _norm(String c) =>
      NostrCrypto.bareCallsign(c).trim().toUpperCase();

  /// Load the profile's bots. Idempotent; call again after a profile switch
  /// with [reload]. A caller that comes while a load is reading waits for
  /// it: the list is empty until the read is in, and the server's bot host,
  /// asking during MeshService's reload at start, found no bots to run.
  Future<void> ensure({bool reload = false}) {
    final busy = _loading;
    if (busy != null && !reload) return busy;
    if (_loaded && !reload) return Future<void>.value();
    final f = _loading = _load(reload);
    return f.whenComplete(() {
      if (identical(_loading, f)) _loading = null;
    });
  }

  Future<void>? _loading;

  Future<void> _load(bool reload) async {
    _loaded = true;
    // Another profile's archives are not this one's.
    if (reload) XprsBotArchive.closeAll();
    _bots.clear();
    _nsec.clear();
    _scalar.clear();
    final doc = await read();
    final list = doc?['bots'];
    if (list is! List) return;
    for (final e in list) {
      if (e is! Map) continue;
      final nsec = (e['nsec'] ?? '').toString();
      final npub = (e['npub'] ?? '').toString();
      final call = _norm((e['callsign'] ?? '').toString());
      if (!call.startsWith('X2') ||
          NostrKeyGenerator.derivePublicKey(nsec) != npub) {
        continue;
      }
      final d = _scalarOf(nsec);
      if (d == null) continue;
      _bots[call] = XprsBot(
        callsign: call,
        npub: npub,
        nick: (e['nick'] ?? '').toString(),
        about: (e['about'] ?? '').toString(),
        runner: (e['runner'] ?? '').toString(),
        on: e['on'] == true,
        allow: (e['allow'] ?? 'owner').toString(),
        talk: (e['talk'] ?? 'all').toString(),
        reach: _cleanReach((e['reach'] ?? 'global').toString()),
        perHour: (e['perHour'] as num?)?.toInt() ?? defaultPerHour,
        ids: _idsOf(e['ids']),
      );
      _nsec[call] = nsec;
      _scalar[call] = d;
      _bind(call, npub);
    }
  }

  static Map<String, List<String>> _idsOf(Object? v) => {
        if (v is Map)
          for (final e in v.entries)
            if (e.value is List) '${e.key}': [for (final x in e.value) '$x'],
      };

  void _bind(String call, String npub) {
    final hex = NostrKeyGenerator.getPublicKeyHex(npub);
    if (hex != null) bind?.call(call, hex);
  }

  static BigInt? _scalarOf(String nsec) {
    try {
      var d = BigInt.zero;
      for (final b in HEX.decode(NostrCrypto.decodeNsec(nsec))) {
        d = (d << 8) | BigInt.from(b);
      }
      return d;
    } catch (_) {
      return null;
    }
  }

  Future<void> _save() async {
    await write({
      'bots': [
        for (final b in _bots.values) {...b.toJson(), 'nsec': _nsec[b.callsign]},
      ],
    });
    publish(changedTopic, jsonEncode({'bots': _bots.length}));
  }

  // ── the list ──────────────────────────────────────────────────────────

  List<XprsBot> get all =>
      _bots.values.toList()..sort((a, b) => a.callsign.compareTo(b.callsign));

  XprsBot? bot(String call) => _bots[_norm(call)];

  /// Is [call] a bot of ours, running or not?
  bool isOurs(String call) => _bots.containsKey(_norm(call));

  /// Is [call] a bot of ours that is running? One map lookup: the receive
  /// funnel asks this for every packet with an `X2` in `d:`.
  bool runs(String call) => _bots[_norm(call)]?.on ?? false;

  /// Is [npub] the key of a bot of ours? A group a bot administers signs
  /// its identity with it (`k:`, XPRS.md 10.1), under the group's callsign.
  bool ownsKey(String npub) {
    final k = npub.trim();
    if (k.isEmpty) return false;
    for (final b in _bots.values) {
      if (b.npub == k) return true;
    }
    return false;
  }

  /// The key a wire from [from] is signed with, or null when [from] is not
  /// a running bot of ours.
  BigInt? scalarFor(String from) {
    final c = _norm(from);
    return (_bots[c]?.on ?? false) ? _scalar[c] : null;
  }

  /// Make a bot: a fresh key and the `X2` callsign it derives. Off until
  /// [update] switches it on. Null when the list is full.
  Future<XprsBot?> create({String nick = '', String runner = ''}) async {
    await ensure();
    if (_bots.length >= maxBots) return null;
    final keys = NostrKeyGenerator.generateKeyPair(
        callsignLength: NostrCrypto.kDefaultCallsignLength);
    final call = _norm(NostrKeyGenerator.deriveMobileCallsign(keys.npub,
        length: NostrCrypto.kDefaultCallsignLength));
    final d = _scalarOf(keys.nsec);
    if (d == null || _bots.containsKey(call)) return null;
    final b = XprsBot(
        callsign: call,
        npub: keys.npub,
        nick: xprsNickValue(nick),
        runner: runner);
    _bots[call] = b;
    _nsec[call] = keys.nsec;
    _scalar[call] = d;
    _bind(call, keys.npub);
    await _save();
    LogService.instance.add('bots: made $call');
    return b;
  }

  /// Make a bot from a key made elsewhere (a vanity key ground on a GPU):
  /// the `X2` callsign its npub derives at [length] characters. Off until
  /// [update] switches it on. Null when the key does not decode, the list
  /// is full or that callsign is already a bot here.
  Future<XprsBot?> adopt(
      {required String nsec,
      int length = NostrCrypto.kDefaultCallsignLength,
      String nick = '',
      String runner = ''}) async {
    await ensure();
    if (_bots.length >= maxBots) return null;
    String? npub;
    try {
      npub = NostrKeyGenerator.derivePublicKey(nsec.trim());
    } catch (_) {
      return null;
    }
    final d = _scalarOf(nsec.trim());
    if (d == null || npub == null || !npub.startsWith('npub1')) return null;
    final call =
        _norm(NostrKeyGenerator.deriveMobileCallsign(npub, length: length));
    if (!call.startsWith('X2') || _bots.containsKey(call)) return null;
    final b = XprsBot(
        callsign: call, npub: npub, nick: xprsNickValue(nick), runner: runner);
    _bots[call] = b;
    _nsec[call] = nsec.trim();
    _scalar[call] = d;
    _bind(call, npub);
    await _save();
    LogService.instance.add('bots: adopted $call');
    return b;
  }

  /// Change what the owner may change. Switching a bot on airs its key
  /// binding, so the first thing it says can be verified.
  Future<bool> update(String call,
      {String? nick,
      String? about,
      String? runner,
      bool? on,
      String? allow,
      String? talk,
      String? reach,
      int? perHour,
      String? idtype,
      List<String>? values}) async {
    await ensure();
    final b = _bots[_norm(call)];
    if (b == null) return false;
    final wasOn = b.on;
    final oldNick = b.nick;
    final oldReach = b.reach;
    if (nick != null) b.nick = xprsNickValue(nick);
    if (about != null) b.about = about.trim();
    if (runner != null) b.runner = runner;
    if (on != null) b.on = on;
    if (allow != null) b.allow = _cleanAllow(allow);
    if (talk != null) b.talk = _cleanAllow(talk, otherwise: 'all');
    if (reach != null) b.reach = _cleanReach(reach);
    if (perHour != null) b.perHour = perHour.clamp(1, 3600);
    // One kind of its other identities (6.3.3); none withdraws the kind.
    final kind = idtype?.trim().toLowerCase() ?? '';
    final idsChanged = kind.isNotEmpty;
    if (idsChanged) b.ids[kind] = [...?values];
    await _save();
    if (b.on &&
        (!wasOn || b.nick != oldNick || b.reach != oldReach || idsChanged)) {
      await announce(b.callsign, force: true);
    }
    return true;
  }

  Future<bool> remove(String call) async {
    await ensure();
    final c = _norm(call);
    if (_bots.remove(c) == null) return false;
    _nsec.remove(c);
    _scalar.remove(c);
    _meter.remove(c);
    await _save();
    await forget(c);
    LogService.instance.add('bots: removed $c');
    return true;
  }

  static String _cleanReach(String v) {
    final w = v.trim().toLowerCase();
    return (w == 'local' || w == 'regional') ? w : 'global';
  }

  static XprsReach _reachOf(XprsBot b) => switch (b.reach) {
        'local' => XprsReach.local,
        'regional' => XprsReach.regional,
        _ => XprsReach.global,
      };

  /// ` scope:<reach>` for a bot that is not global (absent means global).
  static String? _scopeOf(XprsBot b) => b.reach == 'global' ? null : b.reach;

  static String _cleanAllow(String v, {String otherwise = 'owner'}) {
    final w = v.trim().toLowerCase();
    if (w == 'owner' || w == 'all') return w;
    final calls = v
        .split(',')
        .map(_norm)
        .where((c) => c.isNotEmpty)
        .toSet()
        .take(16)
        .join(',');
    return calls.isEmpty ? otherwise : calls;
  }

  // ── saying ────────────────────────────────────────────────────────────

  /// The bot's key binding (6.3), with the name it gives itself: signed
  /// with its own key, so whoever hears it can check everything after.
  String? identityWire(String call) {
    final b = _bots[_norm(call)];
    final d = _scalar[_norm(call)];
    if (b == null || d == null) return null;
    final at = (lx?.call() ?? '').trim();
    var p = XprsPacket.of({
      't': 'identity',
      'f': b.callsign,
      'ts': xprsNowTs(nowMs()),
      'k': b.npub,
      'nick': b.nick,
      'lx': at,
      'scope': _scopeOf(b),
    });
    p = xprsSign(p, d);
    return p.fits ? p.encode() : null;
  }

  /// Its other identities (6.3.3), one signed packet per kind, as far as
  /// it reaches. An emptied kind goes out once as `data:-` and is then
  /// forgotten.
  List<String> statedWires(String call) {
    final c = _norm(call);
    final b = _bots[c];
    final d = _scalar[c];
    if (b == null || d == null) return const [];
    final out = <String>[];
    for (final e in b.ids.entries.toList()) {
      final w = XprsPublisher.composeIdentityStatement(
          call: b.callsign,
          idtype: e.key,
          values: e.value,
          ts: xprsNowTs(nowMs()),
          signingKey: d,
          scope: _scopeOf(b) ?? '');
      if (w != null) out.add(w);
      if (e.value.isEmpty) b.ids.remove(e.key);
    }
    return out;
  }

  /// The bot's `t:mailbox` (9.12): the stations that keep its mail while
  /// its host is away. None when the host named none.
  List<String> mailboxWires(String call) {
    final c = _norm(call);
    final d = _scalar[c];
    final list = [
      for (final h in holds?.call() ?? const <String>[])
        if (_norm(h).isNotEmpty && _norm(h) != c) _norm(h),
    ];
    if (d == null) return const [];
    final b = _bots[c];
    final scope = b == null ? null : _scopeOf(b), ts = xprsNowTs(nowMs());
    return [
      for (final l in XprsMailbox.pieces(list, self: c, since: scope))
        xprsSign(
            XprsPacket.of({
              't': 'mailbox', 'f': c, 'ts': ts, ...xprsArchiveFields(l.join(',')), 'scope': scope,
            }),
            d).encode()
    ];
  }

  /// Air a running bot's key binding and where its mail is kept, and leave
  /// both with those stations: a station that never shared a radio with the
  /// host then knows the bot's key, and where to write to it (the copy
  /// arrives from the host's own address).
  Future<void> announce(String call, {bool force = false}) async {
    if (!runs(call)) return;
    // Several things ask for an announcement at start (the mesh coming up,
    // the identity cadence): one a minute is all the air owes any of them.
    final c = _norm(call);
    final last = _announcedAt[c];
    final now = nowMs();
    if (!force && last != null && now - last < 60 * 1000) return;
    _announcedAt[c] = now;
    final wires = [identityWire(call), ...mailboxWires(call), ...statedWires(call)]
        .whereType<String>();
    for (final w in wires) {
      await air?.call(w);
      for (final h in holds?.call() ?? const <String>[]) {
        try {
          await handTo?.call(_norm(h), w);
        } catch (_) {}
      }
    }
  }

  /// Air the key binding of every running bot (at start, and on the
  /// identity cadence of whoever calls it).
  Future<void> announceAll() async {
    await ensure();
    for (final b in all) {
      if (b.on) await announce(b.callsign);
    }
  }

  /// Something a bot says: [wire] must parse and its `f:` must be a running
  /// bot of ours. The publisher signs it. A `t:result` is remembered against
  /// the command it names, to be said again if the command is repeated
  /// (11.4). Returns 0, or -1 (does not parse), -2 (not a running bot of
  /// ours), -3 (not a bot's to say: its key binding, or a wire that brings
  /// a signature), -4 (the answer to a sealed message could not be sealed),
  /// -5 (carried words the group does not take from this gateway).
  ///
  /// [gateway] is the running bot saying it. When `f:` is somebody of
  /// another network (a `TG…` callsign), the bot is a gateway (9.11.5): the
  /// words go to the closed group in `d:` only, unsigned, with `via:` naming
  /// the bot, and only where that group states the other network's group
  /// and takes posts from the bot (the group door, [WappDelivery]).
  int say(String wire, {String gateway = ''}) {
    var p = XprsPacket.parse(wire.trim());
    if (p == null) return -1;
    final from = _norm(p['f'] ?? '');
    final gw = _norm(gateway);
    if (gw.isNotEmpty && gw != from && xprsNetworkOf(from) != null) {
      return _carry(p, gw);
    }
    if (!runs(from)) return -2;
    if (p.type == 'identity' || p.has('sig')) return -3;
    // The time is the core's to write: a runner has no clock of its own.
    // And an answer is never dated before what it answers: two machines
    // inside the same second would otherwise show the reply first.
    if (!p.has('ts')) {
      var at = nowMs();
      final asked = _meter[from]?.askedAt[(p['r'] ?? '').trim().toLowerCase()];
      if (asked != null && at < asked + 1000) at = asked + 1000;
      p = p.with_('ts', xprsNowTs(at));
    }
    // What it says goes no further than it reaches (9.11).
    final me = _bots[from]!;
    if (me.reach != 'global' && !p.has('scope')) {
      p = p.with_('scope', me.reach);
    }
    final f = air;
    final m = _meterOf(from);
    final r = (p['r'] ?? '').trim().toLowerCase();
    // The answer to a relayed command goes back the way it came (11.4).
    final road = m.back[r];
    if (p.type == 'result' && road != null && !p.has('relay')) {
      p = p.with_('relay', road);
    }
    if (p.type == 'result') {
      if (r.isNotEmpty) _remember(from, r, p.encode());
    } else if (p.type == 'message' && m.sealed.contains(r)) {
      // What was written to it sealed is answered sealed (6.2): the reply
      // to a private message is not said in the open.
      final to = _norm(p['d'] ?? '');
      final k = keyOf(to);
      final d = _scalar[from];
      if (k != null && d != null) {
        final built = xprsBuildDirect(
            head: p.without({'m'}),
            text: p['m'] ?? '',
            private: true,
            recipientKeyHex: HEX.encode(k),
            signingKey: d);
        if (built.ok) {
          for (final part in built.packets) {
            f?.call(part.encode());
          }
          return 0;
        }
      }
      return -4; // it cannot be sealed, so it is not said
    }
    f?.call(p.encode());
    return 0;
  }

  /// Another network's words into a group, carried by bot [gw] (9.11.5).
  int _carry(XprsPacket p, String gw) {
    if (!runs(gw)) return -2;
    if (p.has('sig') || p.has('x') || p.has('via')) return -3;
    // Their name crosses too (9.11.5): an unsigned identity with a name and
    // nothing else, which no key and no group stands behind.
    if (p.type == 'identity') {
      if (!p.has('nick') ||
          p.fields.any((e) => !const {'t', 'f', 'ts', 'nick'}.contains(e.key))) {
        return -3;
      }
      final nick = xprsNickValue(p['nick'] ?? '');
      if (nick.isEmpty) return -3;
      p = p.with_('nick', nick);
      if (!p.has('ts')) p = p.with_('ts', xprsNowTs(nowMs()));
      p = p.with_('via', gw);
      // Kept, as their words are: it is served beside them.
      XprsArchive.instance.admit(p, bearer: 'local', own: true);
      airAsIs?.call(p.encode());
      return 0;
    }
    if (p.type != 'message' && p.type != 'reaction') return -3;
    final to = _norm(p['d'] ?? '');
    if (!to.startsWith('X5')) return -5;
    if (!p.has('ts')) p = p.with_('ts', xprsNowTs(nowMs()));
    // Their words in XPRS lines (7.6), as every bridge writes them, so a
    // copy carried by a person's own session is the same packet.
    if (p.has('m')) {
      final words = XprsLxmfBridge.wordsOf(p['m']!);
      if (words.isEmpty) return -1;
      p = p.with_('m', words);
    }
    final from = _norm(p['f'] ?? '');
    if (!WappDelivery.groupAuthorMayPost(to, from,
        tsMs: xprsParseTs(p['ts']), gateway: gw)) {
      return -5;
    }
    // One after the other in a group: an answer names the message it answers
    // by the copy held, and that one may still be waiting for its card.
    final url = _cardUrl(p);
    final busy = _carrying[to];
    if (url == null && busy == null) {
      _carried(p, to, gw);
      return 0;
    }
    final q = p;
    late final Future<void> mine;
    mine = (busy ?? Future<void>.value()).then((_) async {
      _carried(url == null ? q : await _withCard(q, url), to, gw);
    }).catchError((Object e) {
      LogService.instance.add('bots: a carried message was not said: $e');
    }).whenComplete(() {
      if (identical(_carrying[to], mine)) _carrying.remove(to);
    });
    _carrying[to] = mine;
    return 0;
  }

  /// Per group, the last carried message on its way out.
  final Map<String, Future<void>> _carrying = {};

  /// How long a message waits for its link's card before it goes without.
  static const Duration cardWait = Duration(seconds: 15);

  /// The link of [p] to make a card for: words of a message that has none
  /// yet and no file of its own.
  String? _cardUrl(XprsPacket p) {
    if (linkCard == null || p.type != 'message' || p.has('file')) return null;
    final m = p['m'] ?? '';
    return m.contains('\u2028\u2028$kCardQuote') ? null : xprsFirstUrl(m);
  }

  /// [p] with the card of [url] after its words and its picture as the
  /// message's file; [p] itself when there is no card, or no room for it.
  Future<XprsPacket> _withCard(XprsPacket p, String url) async {
    Map<String, dynamic> card;
    try {
      card = await linkCard!(url).timeout(cardWait);
    } catch (_) {
      return p;
    }
    if (card['ok'] != true) return p;
    final words = xprsWithCard(p['m'] ?? '', '${card['line'] ?? ''}');
    if (words == p['m']) return p;
    final worded = p.with_('m', words);
    final token = '${card['file'] ?? ''}';
    bool goes(XprsPacket q) {
      // As it leaves: with the gateway named.
      final r = q.has('via') ? q : q.with_('via', 'X' * 7);
      return r.fits || xprsPartsOf(r).isNotEmpty;
    }

    if (token.startsWith('file:')) {
      // The picture as a field when all is one packet. In parts it would
      // take its room in every one of them, and an address must fit a part
      // whole: there it is a word of the message, which readers draw the
      // same (7.7.7).
      final field = worded.with_('file', token.substring(5));
      if ((field.has('via') ? field : field.with_('via', 'X' * 7)).fits) {
        return field;
      }
      final word = p.with_('m', '$words $token');
      if (goes(word)) return word;
    }
    return goes(worded) ? worded : p;
  }

  void _carried(XprsPacket p, String to, String gw) {
    // A reply names the message it answers by that network's id of it
    // ("<chat>-<message>"), or by its identifier when that message came
    // from XPRS. The first becomes the identifier of the copy this station
    // holds; a message nobody here holds is answered by nothing.
    final r = p['r'] ?? '';
    if (RegExp(r'^\d+-\d+$').hasMatch(r)) {
      final id = xprsCarriedIdOf(to, r);
      // A like of a message nobody here holds is a like of nothing.
      if (id == null && p.type == 'reaction') return;
      p = id == null ? p.without(const {'r'}) : p.with_('r', id);
    }
    p = p.with_('via', gw);
    // Ours to keep and serve, as everything this station says (12).
    XprsArchive.instance.admit(p, bearer: 'local', own: true);
    airAsIs?.call(p.encode());
    onCarried?.call(p, gw);
  }

  /// Told of each message a bot here brought in from another network, in whose
  /// name it knows who wrote it.
  void Function(XprsPacket p, String bot)? onCarried;

  /// The answer of somebody of a third network, said in group [room] by [bot],
  /// which carried in what it answers (XprsRouter): unsigned, with its network
  /// named, as any gateway writes it. The bot answers for it in the group. False
  /// when the bot may not post there.
  bool answer(XprsCrossing c, String room, String bot) {
    final to = _norm(room), gw = _norm(bot), w = c.words;
    if (!runs(gw)) return false;
    var p = xprsCarriedMessage(
        from: c.as,
        to: to,
        words: XprsLxmfBridge.wordsOf(w.text),
        id: w.id,
        atMs: nowMs(),
        station: gw,
        scope: '',
        origin: {
          if (w.link.isNotEmpty) 'link': w.link,
          if (w.hz > 0) 'freq': xprsFreq(w.hz),
          if (xprsNetworkOf(c.as) != w.network) 'znet': w.network,
          if (w.simulated) 'zsim': '1',
        });
    if (c.answers.isNotEmpty) p = p.with_('r', c.answers);
    if (!p.fits || !WappDelivery.groupAuthorMayPost(to, c.as, tsMs: xprsParseTs(p['ts']), gateway: gw, network: w.network)) {
      return false;
    }
    XprsArchive.instance.admit(p, bearer: 'local', own: true);
    WappDelivery.instance.deliverPacket(p, bearer: 'local', forUs: false);
    // What was only simulated stays on this station.
    if (!w.simulated) airAsIs?.call(p.encode());
    return true;
  }

  // ── Cards for links carried before there were any ──────────────────────

  final Set<String> _carding = {};

  /// One group after the other: the maker takes four pages at a time and
  /// refuses the rest, and what is said now needs it too.
  Future<void> _cardTurn = Future.value();

  /// Say again, with its link's card, every message bot [gw] carried into
  /// group [to] without one: a correction (7.8.1) by the same author through
  /// the same gateway, so a reader changes the message where it stands.
  /// Newest first, one at a time; a message corrected already is left. The
  /// number of messages to do, or -1 when it is running.
  int cardOld(String to, String gw, {int max = 1000}) {
    final group = _norm(to);
    if (linkCard == null || !runs(gw) || !_carding.add(group)) return -1;
    final done = <String>{}, todo = <XprsPacket>[];
    final held = [
      // Said in the last seconds, and not written yet.
      ...XprsArchive.instance.unwritten
          .where((p) => p.type == 'message' && _norm(p['d'] ?? '') == group),
      for (final row in XprsArchive.instance
          .query(to: [group], types: const ['message'], limit: max * 2))
        ?XprsPacket.parse('${row['wire']}'),
    ];
    for (final p in held) {
      if (xprsVia(p).firstOrNull?.toUpperCase() != _norm(gw)) continue;
      final e = p['edit'];
      if (e != null) {
        done.add(e);
      } else if (!p.has('n') && _cardUrl(p) != null && todo.length < max) {
        todo.add(p);
      }
    }
    // Each once, though it may be on both lists.
    todo.retainWhere((p) => done.add(xprsIdentifier(p)));
    if (todo.isEmpty) {
      _carding.remove(group);
      return 0;
    }
    _cardTurn = _cardTurn.then((_) async {
      var said = 0;
      try {
        for (final p in todo) {
          final q = await _withCard(p, _cardUrl(p)!);
          if (identical(q, p)) continue;
          // Without the other network's id of it: a second packet of one
          // `zmid:` is a second translation, and dropped as such.
          final fix = q
              .without(const {'zmid', 'r', 'via'})
              .with_('edit', xprsIdentifier(p))
              .with_('ts', xprsNowTs(nowMs()))
              .with_('via', _norm(gw));
          XprsArchive.instance.admit(fix, bearer: 'local', own: true);
          await airAsIs?.call(fix.encode());
          said++;
          // Two in a second by one author would be one message's parts.
          await Future<void>.delayed(const Duration(milliseconds: 1100));
        }
      } finally {
        _carding.remove(group);
        LogService.instance.add('bots: cards for $group: $said of '
            '${todo.length} links carried before');
      }
    }).catchError((Object e) {
      LogService.instance.add('bots: cards for $group stopped: $e');
    });
    return todo.length;
  }

  // ── hearing ───────────────────────────────────────────────────────────

  /// Per bot: the commands answered (id to the last result said), and how
  /// many packets each sender was let through this hour.
  final Map<String, _Meter> _meter = {};

  void _remember(String bot, String id, String wire) {
    final m = _meterOf(bot);
    m.answered.remove(id);
    if (m.answered.length >= 64) m.answered.remove(m.answered.keys.first);
    m.answered[id] = wire;
  }

  static bool _listed(String list, String from) {
    if (list == 'all') return true;
    if (list == 'owner') return false;
    return list.split(',').contains(from);
  }

  bool _mayCommand(XprsBot b, String from) =>
      owners().map(_norm).contains(from) || _listed(b.allow, from);

  bool _mayTalk(XprsBot b, String from) =>
      owners().map(_norm).contains(from) || _listed(b.talk, from);

  void _refuse(XprsBot b, XprsPacket cmd, int code, String why) {
    refused++;
    final to = _norm(cmd['f'] ?? '');
    if (to.isEmpty) return;
    air?.call(XprsPacket.of({
      't': 'result',
      'f': b.callsign,
      'd': to,
      'ts': xprsNowTs(nowMs()),
      'r': xprsIdentifier(cmd),
      'code': '$code',
      'relay': xprsVia(cmd).reversed.join(','),
      'm': why,
    }).encode());
  }

  /// A packet off any lane. True when its `d:` is a bot of ours: it is then
  /// this station's own traffic, never somebody else's mail to carry. What
  /// passes the gate is published on [topic].
  bool offer(XprsPacket p, {required String bearer}) {
    final to = _norm(p['d'] ?? '');
    if (!to.startsWith('X2')) return false;
    final b = _bots[to];
    if (b == null) return false;
    if (!b.on) return true;
    final from = _norm(p['f'] ?? '');
    if (from.isEmpty || from == to) return true;
    final type = p.type;
    if (type != 'command' && type != 'message' && type != 'request') {
      return true;
    }
    // A part of a split message is not a message (6.6): anything but words
    // is written to a bot in one packet.
    if (p.has('n') && type != 'message') return true;
    // Out of its reach (9.11): what came over a wider bearer than the bot
    // was given is not for it, and it says nothing back that way.
    if (!xprsReachAdmits(_reachOf(b), xprsBearerReach(bearer))) {
      outOfReach++;
      return true;
    }
    // Somebody it does not answer: no reply and no receipt.
    if (type != 'command' && !_mayTalk(b, _norm(NostrCrypto.bareCallsign(from)))) {
      notAnswered++;
      return true;
    }
    final m = _meterOf(to);
    // Words longer than one packet (6.6): each part is opened and kept until
    // the set is whole, and the bot is handed the message, never a part of
    // one, as a person's wapp is. A part that cannot be opened yet is not
    // taken, so the sender's next copy completes the set once their key is
    // here. (Until 2026-12-23 every part was dropped: a bot answered a
    // short line and said nothing at all to a sentence.)
    String? joined;
    var joinedSealed = false;
    XprsSigState? joinedSig;
    if (p.has('n')) {
      final k = keyOf(from);
      final part = xprsReadBody(p,
          ownKey: _scalar[to], senderKeyHex: k == null ? null : HEX.encode(k));
      if (p.has('x') && part.clear == null) {
        unopened++;
        if (k == null) askKey?.call(from);
        return true;
      }
      final whole = m.parts.offer(p, clear: part.clear ?? '');
      if (whole == null) return true;
      joined = whole.text;
      joinedSealed = whole.privacy == XprsPrivacy.sealed;
      // Opening it is the proof of who wrote it (9.2); a plain set is signed
      // once, over the packet the parts make (9.1.1).
      joinedSig = joinedSealed
          ? XprsSigState.verified
          : whole.sig == null
              ? XprsSigState.unsigned
              : xprsVerify(whole.packet.with_('sig', whole.sig!), k);
      if (joinedSig == XprsSigState.forged) {
        refused++;
        return true;
      }
      p = whole.packet;
    }
    final id = xprsIdentifier(p);

    final sig = joinedSig ??
        (p.has('sig') ? xprsVerify(p, keyOf(from)) : XprsSigState.unsigned);

    if (type == 'command') {
      // 11.4, in order. Unsigned or unverifiable is discarded, not answered:
      // there is nobody proven to answer to.
      if (sig != XprsSigState.verified) {
        refused++;
        return true;
      }
      // A relayed copy is the command itself (11.4: relaying is not
      // carrying). Every relay's copy has the same identifier, so the
      // repeat rules below answer it once and act on it once.
      // One refusal per command, however many times it is repeated.
      if (m.refusedIds.contains(id)) {
        repeats++;
        return true;
      }
      final ts = xprsParseTs(p['ts']);
      final until = xprsParseTs(p['until']);
      final now = nowMs();
      final fresh = ts != null &&
          ((now - ts).abs() <= commandWindowMs ||
              (until != null && now <= until));
      if (!fresh) {
        m.noteRefused(id);
        _refuse(b, p, 408, 'too old');
        return true;
      }
      if (!_mayCommand(b, from)) {
        m.noteRefused(id);
        _refuse(b, p, 403, 'not on the allow list');
        return true;
      }
      final said = m.answered[id];
      if (said != null) {
        // Repeating a command does not repeat the action: the answer again.
        repeats++;
        air?.call(said);
        return true;
      }
      if (m.seen.contains(id)) {
        repeats++;
        return true;
      }
    } else if (m.seen.contains(id)) {
      repeats++;
      return true;
    } else if (m.heard.contains(id)) {
      // Answered before this start. Whoever handed this copy over still
      // holds it, so it is told once more that it arrived (9.3), and the
      // bot is not asked again.
      repeats++;
      m.note(id);
      if (type == 'message') _acknowledge(to, from, id, p);
      return true;
    }

    // 30.2: a bounded number of answers per period, refused out loud.
    if (!owners().map(_norm).contains(from) && !m.take(from, b.perHour, nowMs())) {
      overBudget++;
      if (type == 'command') _refuse(b, p, 429, 'over budget, ask later');
      return true;
    }
    m.note(id);
    m.askedAt[id] = xprsParseTs(p['ts']) ?? nowMs();
    if (m.askedAt.length > 128) m.askedAt.remove(m.askedAt.keys.first);
    final road = xprsVia(p);
    if (type == 'command' && road.isNotEmpty) {
      m.back[id] = road.reversed.join(',');
      if (m.back.length > 64) m.back.remove(m.back.keys.first);
    }

    String? text;
    var sealed = false;
    if (type == 'message' && joined != null) {
      text = joined;
      sealed = joinedSealed;
      if (sealed) m.noteSealed(id);
      _acknowledge(to, from, id, p);
    } else if (type == 'message') {
      sealed = p.has('x');
      final k = keyOf(from);
      text = xprsReadBody(p,
              ownKey: _scalar[to], senderKeyHex: k == null ? null : HEX.encode(k))
          .clear;
      // Sealed, and it cannot be opened: the sender's key has not reached
      // this station yet (somebody new). It is NOT read, so it is not
      // acknowledged and not remembered: the key is asked for, and the
      // sender's next copy, or the one a station holds, is taken then.
      // (Seen on the bench: a first private message was ticked as read and
      // never answered.)
      if (sealed && text == null) {
        m.forget(id);
        m.untake(from);
        unopened++;
        if (k == null) askKey?.call(from);
        return true;
      }
      if (sealed) m.noteSealed(id);
      // A message that reached its reader is acknowledged (9.7): to the
      // sender, and to whoever holds a copy for them, or a station keeps
      // delivering it for ever. A program read it, so it says `read`.
      _acknowledge(to, from, id, p);
    }

    final row = <String, dynamic>{
      'bot': to,
      'id': id,
      'type': type,
      'from': p['f'] ?? '',
      'ts': p['ts'] ?? '',
      'sig': sig.name,
      'sealed': sealed,
      'bearer': bearer,
      if (text != null) 'text': text,
      // Every field, in order, as the packet door hands them (WappDelivery),
      // the sealed blob left out: it is in `text` now.
      'fields': [
        for (final f in p.fields)
          if (f.key != 'x' && f.key != 'sig' && !(sealed && f.key == 'm'))
            [f.key, f.value],
      ],
    };
    delivered++;
    // Kept once somebody took it. Not a command: it is too old after 300 s
    // (11.4), and until then answered again from memory.
    if (publish(topic, jsonEncode(row)) > 0 && type != 'command') {
      writeHeard(to, m.keep(id));
    }
    return true;
  }

  _Meter _meterOf(String call) =>
      _meter.putIfAbsent(call, () => _Meter(readHeard(call)));

  void _acknowledge(String bot, String from, String id, XprsPacket source) {
    final d = _scalar[bot];
    if (d == null) return;
    final r = XprsPacket.of({
      't': 'receipt',
      'f': bot,
      'd': from,
      'r': id,
      'ts': xprsNowTs(nowMs()),
      's': 'read',
    });
    final wire = xprsSign(r, d).encode();
    air?.call(wire);
    for (final h in receiptHolders?.call(source, bot) ?? const <String>[]) {
      handTo?.call(h, wire);
    }
  }

  /// Tests only.
  void resetForTest() {
    _bots.clear();
    _nsec.clear();
    _scalar.clear();
    _meter.clear();
    _announcedAt.clear();
    _loaded = false;
    _loading = null;
    delivered = refused = overBudget = repeats = outOfReach = notAnswered = unopened = 0;
  }
}

class _Meter {
  _Meter(Iterable<String> before) : heard = LinkedHashSet.of(before);

  /// What was handed to this bot in this run and before it.
  final LinkedHashSet<String> heard;

  /// A held copy lives a week (MeshStore), so more than a week of what a
  /// busy bot is written.
  static const int heardMax = 1024;

  List<String> keep(String id) {
    heard.add(id);
    if (heard.length > heardMax) heard.remove(heard.first);
    return heard.toList();
  }

  /// Command id to the result last said for it.
  final Map<String, String> answered = {};

  /// Identifiers already handed on, so a copy heard twice wakes nobody.
  final List<String> seen = [];

  /// The parts of messages longer than one packet, until each set is whole.
  final XprsPartTable parts = XprsPartTable();

  /// Sender to (hour started, count).
  final Map<String, (int, int)> _taken = {};

  /// When each packet handed on was written (its `ts:`), by identifier.
  final Map<String, int> askedAt = {};

  /// Commands already refused out loud.
  final List<String> refusedIds = [];

  /// The road back for commands that came relayed (11.4), by identifier:
  /// what the bot says to one of them retraces it.
  final Map<String, String> back = {};

  void noteRefused(String id) {
    if (refusedIds.length >= 128) refusedIds.removeAt(0);
    refusedIds.add(id);
  }

  /// Messages that arrived sealed: their answers leave sealed.
  final List<String> sealed = [];

  void noteSealed(String id) {
    if (sealed.length >= 64) sealed.removeAt(0);
    sealed.add(id);
  }

  /// Take back what [note] and [take] recorded for a packet that could not
  /// be read after all.
  void forget(String id) {
    seen.remove(id);
    askedAt.remove(id);
  }

  void untake(String from) {
    final cur = _taken[from];
    if (cur != null && cur.$2 > 0) _taken[from] = (cur.$1, cur.$2 - 1);
  }

  void note(String id) {
    if (seen.length >= 128) seen.removeAt(0);
    seen.add(id);
  }

  bool take(String from, int perHour, int now) {
    final cur = _taken[from];
    if (cur == null || now - cur.$1 >= 3600 * 1000) {
      if (cur == null && _taken.length >= 256) {
        _taken.remove(_taken.keys.first);
      }
      _taken[from] = (now, 1);
      return true;
    }
    if (cur.$2 >= perHour) return false;
    _taken[from] = (cur.$1, cur.$2 + 1);
    return true;
  }
}
