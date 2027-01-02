/*
 * xprs_profiles: the face and the line a station gives itself (XPRS.md 6.3.2).
 *
 * `t:identity` carries, besides the key binding, a decoration: `nick:`, a
 * picture as `file:<sha>.<ext>` and a description in `m:`. The picture is a
 * reference and not bytes, fetched with `cmd:file` if the receiver wants it.
 * An announcement carries any subset of the fields, and a receiver keeps, per
 * field, the value from the newest verifiable announcement that carried it.
 *
 * This file is both halves, and both are the core's (docs/architecture.md 3):
 *
 *  - OUR picture: a square thumbnail made off the UI isolate, stored in the
 *    media archive like any shared file, named on the profile by its token,
 *    and announced when the profile changes. No wapp and no screen airs it.
 *  - THEIR pictures: decorations offered by the receive door, verified against
 *    the key already held for the callsign, kept newest-per-field, and the
 *    bytes asked for through the one door there is (MediaFetch.want), on a
 *    budget, for the people this station has a reason to see.
 *
 * Screens ask [pictureFor] and listen to [revision]; nothing here draws.
 */
import 'package:hex/hex.dart';

import '../people/xprs_people.dart';
import '../receive/core_state.dart';
import 'dart:async';
import 'dart:collection';
import 'dart:convert';


import '../../profile/profile_service.dart';
import 'package:reticulum/reticulum.dart';
import '../background_service.dart';
import '../log_service.dart';
import '../media/media_fetch.dart';
import '../media/media_preview.dart';
import 'xprs_archive.dart';
import 'xprs_catchup.dart';
import 'xprs_groups.dart';
import 'xprs_id.dart';
import 'xprs_packet.dart';
import 'xprs_publisher.dart';
import 'xprs_sig.dart';
import 'xprs_vocab.dart';
import 'package:xprs_core/src/util/observable.dart';
import 'dart:typed_data';

/// What one station has said about itself, field by field, each with the
/// `ts:` (ms) of the announcement it came from. A `-` on the wire is kept as
/// null with its time, so an older value cannot come back.
class StationDecoration {
  String? nick;
  int nickTs = 0;
  MediaRef? picture;
  int pictureTs = 0;
  String? about;
  int aboutTs = 0;

  /// Where the station serves the web chat to visitors (6.3.2 `url:`).
  String? url;
  int urlTs = 0;
}

class XprsProfiles {
  XprsProfiles._();
  static final XprsProfiles instance = XprsProfiles._();

  /// Ticks when a station's decoration changes, or a picture arrives.
  final Observable<int> revision = Observable<int>(0);

  // ── Injected seams (production defaults below; tests replace them) ─────

  /// The key this station holds for a callsign, x-only. Defaults to the
  /// archive's resolver, which RnsService wires to its callsign-to-key map.
  Uint8List? Function(String call)? keyResolver;

  /// The identity rows the archive holds for a callsign, newest first:
  /// `{wire, sig}` maps.
  List<Map<String, dynamic>> Function(String call)? identityRows;

  /// Fetch the bytes of [ref], expected from [from]. Defaults to MediaFetch.
  Future<bool> Function(MediaRef ref, String from)? fetch;

  /// Whether the bytes of [sha] are already here.
  bool Function(String sha)? holds;

  /// Whether [call] is somebody this station has a reason to see without a
  /// screen asking: followed, or a correspondent.
  bool Function(String call)? isKnown;

  /// The stations to ask for [call]'s picture, best first. A person holds
  /// their own; a group (10.1) is a key, not a station, so its picture is
  /// asked of its members, whose roster lists the admin who made it first.
  List<String> Function(String call)? holdersFor;

  /// Publish the NOSTR kind-0 note (name, about, picture). Set by the node,
  /// so this file stays free of it.
  Future<void> Function({String? name, String? about, String? picture})?
      kind0Publisher;

  int Function() nowMs = () => DateTime.now().millisecondsSinceEpoch;

  // ── State ───────────────────────────────────────────────────────────────

  static const int _maxStations = 1024;
  final LinkedHashMap<String, StationDecoration> _deco = LinkedHashMap();

  /// Callsigns whose rows were read from the archive, the misses included,
  /// so a station that never decorated itself costs one query, ever.
  final LinkedHashSet<String> _loaded = LinkedHashSet();

  /// Packet identifier to verdict, so a copy heard on a second bearer or a
  /// re-read row costs a lookup and not a curve operation (performance.md
  /// 8.15).
  final LinkedHashMap<String, bool> _verdict = LinkedHashMap();

  int accepted = 0, rejected = 0;

  /// Statements of another identity (6.3.3) that changed what is held.
  int identitiesStated = 0;

  static String _base(String call) {
    final c = call.trim().toUpperCase();
    final dash = c.indexOf('-');
    return dash < 0 ? c : c.substring(0, dash);
  }

  static bool _decorates(XprsPacket p) =>
      p.type == 'identity' &&
      (p.has('nick') ||
          p.has('file') ||
          p.has('m') ||
          p.has('url') ||
          // Another identity of the person (6.3.3).
          (p.has('idtype') && p.has('data')));

  /// A web address a screen may offer as a link: http(s) only, no spaces,
  /// bounded. Anything else is not a web chat and is not kept.
  static bool _isWebUrl(String v) =>
      v.length <= 200 &&
      RegExp(r'^https?://[^\s/?#]+(?:[/?#]\S*)?$', caseSensitive: false)
          .hasMatch(v);

  /// A `t:identity` that came through the receive door. Only decorations are
  /// of interest; the key binding is the ingest's own business, and it runs
  /// first, so a packet that brings its key is checked against it.
  void offer(String from, XprsPacket p) {
    if (!_decorates(p)) return;
    final call = _base(p['f'] ?? from);
    if (call.isEmpty) return;
    if (p.has('idtype') && _keyless(call)) _awaitKey(call, p);
    if (_apply(call, p, verify: true)) revision.value++;
  }

  /// Statements of another identity (6.3.3) whose signer's key is not held
  /// yet, newest of each kind. An archive replays newest first, so the
  /// statement comes before the `t:identity` that proves it: dropped, a
  /// holder's Reticulum identity was never learned and its files never
  /// reached (three fresh desktops, 2026-12-27).
  final LinkedHashMap<String, Map<String, XprsPacket>> _waitingKey =
      LinkedHashMap();
  static const int _maxWaitingKey = 256;
  static const int _maxWaitingKinds = 8;

  bool _keyless(String call) =>
      !call.startsWith('X5') &&
      (keyResolver ?? XprsArchive.instance.keyResolver)?.call(call) == null;

  void _awaitKey(String call, XprsPacket p) {
    final kinds = _waitingKey.remove(call) ?? <String, XprsPacket>{};
    final kind = p['idtype'] ?? '';
    final had = kinds[kind];
    if ((had == null && kinds.length < _maxWaitingKinds) ||
        (had != null &&
            (xprsParseTs(p['ts']) ?? 0) > (xprsParseTs(had['ts']) ?? 0))) {
      kinds[kind] = p;
    }
    _waitingKey[call] = kinds;
    if (_waitingKey.length > _maxWaitingKey) {
      _waitingKey.remove(_waitingKey.keys.first);
    }
  }

  /// Names and pictures this device was told by a network it holds an
  /// account on (bridges/telegram): a chat's own name there, never signed,
  /// never aired, never stored here. They win over the archive for those
  /// addresses, which nobody can sign for anyway.
  final Map<String, StationDecoration> _local = {};

  /// Set the names of [nicks]' addresses, in one change.
  void localNames(Map<String, String> nicks) {
    var changed = false;
    nicks.forEach((call, nick) {
      final d = _local.putIfAbsent(_base(call), StationDecoration.new);
      if (d.nick != nick) {
        d.nick = nick;
        changed = true;
      }
    });
    if (changed) revision.value++;
  }

  /// Set the pictures of [pictures]' addresses, in one change.
  void localPictures(Map<String, MediaRef> pictures) {
    var changed = false;
    pictures.forEach((call, ref) {
      final d = _local.putIfAbsent(_base(call), StationDecoration.new);
      if (d.picture?.sha256 != ref.sha256) {
        d.picture = ref;
        changed = true;
      }
    });
    if (changed) revision.value++;
  }

  /// Forget what [test] picks (an account was logged out).
  void dropLocal(bool Function(String call) test) {
    final n = _local.length;
    _local.removeWhere((k, _) => test(k));
    if (_local.length != n) revision.value++;
  }

  /// A decoration we signed ourselves, for a callsign whose key we hold (a
  /// group we administer, 10.1). Applied without a check, because we just
  /// signed it, and because a station never hears its own packet back.
  void own(String call, XprsPacket p) {
    if (!_decorates(p)) return;
    final c = _base(call);
    if (c.isEmpty) return;
    if (!_loaded.contains(c)) _load(c);
    if (_apply(c, p, verify: false)) revision.value++;
  }

  /// A key for [call] was learned just now: read its decoration again, since
  /// one that arrived before the key could not be checked then.
  void keyLearned(String call) {
    final c = _base(call);
    final waiting = _waitingKey.remove(c);
    if (waiting != null) {
      for (final p in waiting.values) {
        if (_apply(c, p, verify: true)) revision.value++;
      }
    }
    if (_loaded.remove(c)) {
      _deco.remove(c);
      _verdict.removeWhere((k, v) => !v);
      if (_load(c)) revision.value++;
    }
  }

  StationDecoration? decorationFor(String call) {
    final c = _base(call);
    if (c.isEmpty) return null;
    final l = _local[c];
    if (l != null) return l;
    if (!_loaded.contains(c)) _load(c);
    return _deco[c];
  }

  /// The name another network gave [call] (a foreign callsign, 3.2, which
  /// nobody can sign for), from the newest identity the archive keeps of it.
  /// Read once per callsign, a miss too: a name that arrives later is the
  /// monitor's, which is asked first (`XprsMonitor.foreignNickOf`).
  String? keptForeignNick(String call) {
    final c = _base(call);
    final had = _foreignKept[c];
    if (had != null) return had.isEmpty ? null : had;
    if (identityRows == null && !XprsArchive.instance.ready) return null;
    var nick = '';
    var at = -1;
    for (final r in (identityRows ?? _archiveRows)(c)) {
      final p = XprsPacket.parse('${r['wire'] ?? ''}');
      final n = (p?['nick'] ?? '').trim();
      final ts = xprsParseTs(p?['ts']) ?? 0;
      if (n.isEmpty || n == '-' || ts <= at) continue;
      nick = n;
      at = ts;
    }
    if (_foreignKept.length >= _maxStations) {
      _foreignKept.remove(_foreignKept.keys.first);
    }
    _foreignKept[c] = nick;
    return nick.isEmpty ? null : nick;
  }

  /// [call]'s name as another network gives it, heard now.
  void foreignNickHeard(String call, String nick) {
    final c = _base(call);
    if (_foreignKept.containsKey(c)) _foreignKept[c] = nick;
  }

  final Map<String, String> _foreignKept = {};

  MediaRef? pictureFor(String call) => decorationFor(call)?.picture;
  String? nickFor(String call) => decorationFor(call)?.nick;
  String? aboutFor(String call) => decorationFor(call)?.about;

  /// The address [call] serves the web chat at, or null.
  String? urlFor(String call) => decorationFor(call)?.url;

  /// [pictureFor] for a list being drawn: what is known, and null while the
  /// reading thread of the archive looks for it, after which [revision] ticks
  /// once for everybody asked about meanwhile. Read where they were drawn, the
  /// people of one screen were a quarter of its first picture (TANK2, app
  /// performance.md 8.69).
  MediaRef? pictureSeen(String call) => _seen(call)?.picture;

  /// [nickFor] for a list being drawn, as [pictureSeen].
  String? nickSeen(String call) => _seen(call)?.nick;

  StationDecoration? _seen(String call) {
    final c = _base(call);
    if (c.isEmpty) return null;
    if (_loaded.contains(c) ||
        _local.containsKey(c) ||
        identityRows != null ||
        !XprsArchive.instance.readsOffThread) {
      return decorationFor(c);
    }
    _wanted.add(c);
    _reading ??= _readWanted();
    return null;
  }

  final Set<String> _wanted = {};
  Future<void>? _reading;

  Future<void> _readWanted() async {
    var changed = false;
    try {
      // A turn first: a screen asks about all its people in one.
      await Future<void>.delayed(Duration.zero);
      final slice = Stopwatch()..start();
      while (_wanted.isNotEmpty) {
        final c = _wanted.first;
        final rows = await XprsArchive.instance
            .queryLater(types: const ['identity'], from: c, limit: 8);
        _wanted.remove(c);
        // Somebody who could not wait read it meanwhile.
        if (_loaded.contains(c)) continue;
        changed |= _take(c, _by(c, rows));
        if (slice.elapsedMilliseconds >= 8) {
          await Future<void>.delayed(Duration.zero);
          slice.reset();
        }
      }
    } catch (e) {
      _wanted.clear();
      LogService.instance.add('XPRS: profiles not read: $e');
    } finally {
      _reading = null;
      if (changed) revision.value++;
    }
  }

  bool _load(String c) {
    final sw = Stopwatch()..start();
    final rows = (identityRows ?? _archiveRows)(c);
    final queryMs = sw.elapsedMilliseconds;
    if (queryMs >= 100) {
      // Says which step when a screen of avatars is slow: this runs once per
      // station on the UI isolate, inside a widget build.
      LogService.instance.add('perf: profile $c archive read took ${queryMs}ms');
    }
    return _take(c, rows);
  }

  bool _take(String c, List<Map<String, dynamic>> rows) {
    _loaded.add(c);
    if (_loaded.length > _maxStations) _loaded.remove(_loaded.first);
    var changed = false;
    for (final r in rows) {
      final p = XprsPacket.parse('${r['wire'] ?? ''}');
      if (p == null || !_decorates(p)) continue;
      // The archive checked the signature when it stored the row, with the
      // keys it had then. A row it could verify is taken as verified; one it
      // could not is checked now, against whatever key is held today.
      final stored = '${r['sig'] ?? ''}' == XprsSigState.verified.name;
      changed |= _apply(c, p, verify: !stored);
    }
    return changed;
  }

  /// The station's own identity rows, by author. `only:` is the wider 12.6
  /// question (author, addressee or a `hears:` list) and an OR over a scan:
  /// on the C61's archive it cost 1.5 s per station, and a chat list asks for
  /// every row's picture inside its first build, so opening Chat froze the UI
  /// for 12 s. Every row it returned was then dropped unless its author was
  /// `c`, which is exactly what `from:` selects on the author index.
  static List<Map<String, dynamic>> _archiveRows(String c) => _by(
      c,
      XprsArchive.instance
          .query(types: const ['identity'], from: c, limit: 8));

  static List<Map<String, dynamic>> _by(
          String c, List<Map<String, dynamic>> rows) =>
      [
        for (final r in rows)
          if ('${r['from'] ?? ''}'.toUpperCase() == c) r,
      ];

  bool _verified(XprsPacket p, String call) {
    final id = xprsIdentifier(p);
    final known = _verdict[id];
    if (known != null) return known;
    if (call.startsWith('X5')) return _groupVerified(p, call, id);
    final key = (keyResolver ?? XprsArchive.instance.keyResolver)?.call(call);
    if (key == null) return false; // not remembered: a key may come later
    final ok = xprsVerify(p, key) == XprsSigState.verified;
    _verdict[id] = ok;
    if (_verdict.length > 512) _verdict.remove(_verdict.keys.first);
    return ok;
  }

  /// A group has no key (XPRS.md 10.1): its decoration is signed by its
  /// admin, whose key it names in `k:`, and stands only when that key was
  /// the admin's at its `ts:` by the chain the witnesses recorded (10.6).
  /// A refusal is not remembered: the chain may arrive later.
  bool _groupVerified(XprsPacket p, String call, String id) {
    final k = p['k'] ?? '';
    if (!k.startsWith('npub1')) return false;
    final String hex;
    try {
      hex = NostrCrypto.decodeNpub(k);
    } catch (_) {
      return false;
    }
    final chain = XprsGroups.instance.chainOf(call);
    final at = xprsParseTs(p['ts']) ?? 0;
    if (chain == null || chain.adminAt(at).keyHex != hex) {
      _awaitChain(call);
      return false;
    }
    final ok = xprsVerify(p, Uint8List.fromList(HEX.decode(hex))) ==
        XprsSigState.verified;
    if (ok) {
      _verdict[id] = true;
      if (_verdict.length > 512) _verdict.remove(_verdict.keys.first);
    }
    return ok;
  }

  /// Groups with a decoration refused for want of their chain. The rows
  /// were read once (_loaded), so without this a name signed after the
  /// founding stayed refused until the next start, and after a start too
  /// when the archive was read before the group's acts were: n5 showed
  /// folders by their founding names, 2026-12-22. Told by
  /// [XprsGroups.changes], never on a clock.
  final Set<String> _waitingChain = {};
  StreamSubscription<String>? _chainSub;

  void _awaitChain(String group) {
    if (_waitingChain.length >= _maxStations) {
      _waitingChain.remove(_waitingChain.first);
    }
    _waitingChain.add(group);
    _chainSub ??= XprsGroups.instance.changes.listen((g) {
      if (_waitingChain.remove(g)) keyLearned(g);
    });
  }

  /// The person (npub) who goes by [call]: from the people record, or, for
  /// a key this station held before that record existed, from the key
  /// itself, which then claims the callsign there.
  String? _personOf(String call) {
    final people = XprsPeople.instance;
    final held = people.holderOfCall(call);
    if (!XprsPeople.isUnclaimed(held)) return held;
    final key = (keyResolver ?? XprsArchive.instance.keyResolver)?.call(call);
    if (key == null || key.length != 32) return null;
    try {
      final hex = HEX.encode(key);
      final npub = NostrCrypto.encodeNpub(hex);
      people.claim(npub, XprsPeople.callType(call), call,
          evidence: NostrCrypto.callsignMatchesKey(call, hex)
              ? XprsIdEvidence.derived
              : XprsIdEvidence.signed);
      return npub;
    } catch (_) {
      return null;
    }
  }

  bool _apply(String call, XprsPacket p, {required bool verify}) {
    if (verify && !_verified(p, call)) {
      rejected++;
      return false;
    }
    final ts = xprsParseTs(p['ts']) ?? 0;
    // Another identity of the same person (6.3.3): filed under their key,
    // the newest statement of a kind replacing that kind. Verified above
    // like every other field of an identity packet.
    final idtype = p['idtype'];
    final data = p['data'];
    if (idtype != null && data != null && idtype.isNotEmpty) {
      // A group has no key (10.1): what its admin states of it is filed
      // under the group's callsign, checked above against the chain.
      final holder = call.startsWith('X5') ? call : _personOf(call);
      if (holder != null &&
          XprsPeople.instance.stated(holder, idtype, data,
              tsMs: ts, scope: p['scope'] ?? '')) {
        identitiesStated++;
        // What a group is elsewhere is part of its record (statingGroup).
        if (holder.startsWith('X5')) XprsGroups.instance.noteStated(holder);
        // Whose account a chat of another network is changed: the wapp that
        // lists such chats asks again (one conversation per person).
        CoreState.instance.changed(CoreState.names);
      }
    }
    final d = _deco.putIfAbsent(call, StationDecoration.new);
    if (_deco.length > _maxStations) _deco.remove(_deco.keys.first);
    var changed = false;
    final nick = p['nick'];
    if (nick != null && ts > d.nickTs) {
      d.nickTs = ts;
      final v = nick == '-' ? null : nick;
      changed |= v != d.nick;
      d.nick = v;
    }
    final file = p['file'];
    if (file != null && ts > d.pictureTs) {
      d.pictureTs = ts;
      final v = file == '-' ? null : MediaRef.parse('file:$file');
      changed |= v?.sha256 != d.picture?.sha256;
      d.picture = v;
      if (v != null && changed) _prefetch(call, v);
    }
    final m = p['m'];
    if (m != null && ts > d.aboutTs) {
      d.aboutTs = ts;
      final v = m == '-' ? null : m;
      changed |= v != d.about;
      d.about = v;
    }
    final url = p['url'];
    if (url != null && ts > d.urlTs && (url == '-' || _isWebUrl(url))) {
      d.urlTs = ts;
      final v = url == '-' ? null : url;
      changed |= v != d.url;
      d.url = v;
    }
    if (changed) accepted++;
    return changed;
  }

  // ── Fetching the bytes ──────────────────────────────────────────────────
  //
  // Each fetch is a few dozen packets on a channel other people share. A
  // known station's picture is fetched when it is learned; a stranger's only
  // while a screen is showing them, ten new ones per ten minutes at most. Two
  // at a time, one ask per picture, and a picture that did not come is not
  // asked for again for six hours (performance.md 3.2: cache the miss).

  static const int _inFlightMax = 2;
  static const int _strangerBudget = 10;
  static const Duration _strangerWindow = Duration(minutes: 10);
  static const Duration _missFor = Duration(hours: 6);
  static const Duration _askFor = Duration(minutes: 2);

  final Set<String> _inFlight = {};
  final LinkedHashMap<String, String> _queued = LinkedHashMap(); // sha to call
  final Map<String, int> _missAt = {};
  final List<int> _strangerAsks = [];
  int fetched = 0, missed = 0, strangerAsks = 0;

  /// A screen is showing [call]: get its picture if the budget allows.
  void wantPicture(String call) {
    final c = _base(call);
    final ref = pictureFor(c);
    if (ref == null || _holds(ref.sha256)) return;
    _whenKnown(c, (known) {
      if (known) {
        _ask(c, ref);
        return;
      }
      final now = nowMs();
      _strangerAsks.removeWhere(
          (t) => now - t > _strangerWindow.inMilliseconds);
      if (_queued.containsKey(ref.sha256) || _inFlight.contains(ref.sha256)) {
        return;
      }
      if (_strangerAsks.length >= _strangerBudget) return;
      if (!_ask(c, ref)) return;
      _strangerAsks.add(now);
      strangerAsks++;
    });
  }

  void _prefetch(String call, MediaRef ref) => _whenKnown(call, (known) {
        if (known) _ask(call, ref);
      });

  /// Whom we exchanged messages with, as the archive last said. A yes stays; a
  /// no is asked again after [_strangerWindow]. Null while it is being read.
  final Map<String, ({bool known, int atMs})?> _exchanged = {};

  /// [then] with whether [call] is known here. Whether we ever wrote to each
  /// other is read by the reading thread of the archive, so [then] may come
  /// later: this is asked while a screen is being built (384 ms for one card
  /// of the launcher, app performance.md 8.69). While it is being read nobody
  /// else asks; the next picture drawn does.
  void _whenKnown(String call, void Function(bool known) then) {
    final asked = isKnown;
    if (asked != null) return then(asked(call));
    // A group whose record we keep is ours: we belong to it or were asked to.
    if (XprsGroups.instance.known.contains(call)) return then(true);
    final a = XprsArchive.instance;
    if (a.followed.contains(call) || a.followedStations.contains(call)) {
      return then(true);
    }
    final self = a.selfCallsign;
    if (self.isEmpty) return then(false);
    if (!a.readsOffThread) return then(a.hasExchanged(self, call));
    final e = _exchanged[call];
    if (e == null && _exchanged.containsKey(call)) return;
    if (e != null &&
        (e.known || nowMs() - e.atMs < _strangerWindow.inMilliseconds)) {
      return then(e.known);
    }
    if (_exchanged.length >= _maxStations) {
      _exchanged.removeWhere((_, v) => v != null);
    }
    _exchanged[call] = null;
    unawaited(a.hasExchangedLater(self, call).then((known) {
      _exchanged[call] = (known: known, atMs: nowMs());
      then(known);
    }, onError: (Object _) {
      _exchanged.remove(call);
    }));
  }

  static const int _groupHolders = 3;

  static List<String> _defaultHolders(String call) {
    if (!call.startsWith('X5')) return [call];
    final me = _base(XprsArchive.instance.selfCallsign);
    // The archives its record is kept at hold its picture's bytes as well
    // (12.9.2), and answer while its members sleep; a folder's are its
    // group's. The one that answered before is asked first.
    final kept = XprsCatchup.instance
        .likeliest(XprsGroups.instance.keptWith(call))
        .where((c) => _base(c) != me)
        .take(_groupHolders);
    return <String>{
      ...kept,
      for (final e in XprsGroups.instance.rosterOf(call).roles.entries)
        if (e.key != call &&
            e.key != me &&
            (e.value == XprsRole.member ||
                e.value == XprsRole.mod ||
                e.value == XprsRole.admin))
          e.key,
    }.take(_groupHolders * 2).toList();
  }

  bool _holds(String sha) {
    final h = holds;
    if (h != null) return h(sha);
    return MediaFetch.instance.archive?.call()?.has(sha) ?? false;
  }

  /// Queue a fetch. False when it will not be asked (held, missed lately,
  /// already asked).
  bool _ask(String call, MediaRef ref) {
    final sha = ref.sha256;
    if (_holds(sha) || _inFlight.contains(sha) || _queued.containsKey(sha)) {
      return false;
    }
    final miss = _missAt[sha];
    if (miss != null && nowMs() - miss < _missFor.inMilliseconds) return false;
    _queued[sha] = call;
    if (_queued.length > 32) _queued.remove(_queued.keys.first);
    _pump();
    return true;
  }

  void _pump() {
    while (_inFlight.length < _inFlightMax && _queued.isNotEmpty) {
      final sha = _queued.keys.first;
      final call = _queued.remove(sha)!;
      final ref = pictureFor(call);
      if (ref == null || ref.sha256 != sha) continue;
      _inFlight.add(sha);
      final go = fetch ??
          (MediaRef r, String from) => MediaFetch.instance.want(r, from: from);
      // One holder after another, each on the same clock, until one answers.
      Future<bool> ask(List<String> from) async {
        for (final h in from) {
          final ok = await go(ref, h)
              .timeout(_askFor, onTimeout: () => false)
              .catchError((_) => false);
          if (ok || _holds(sha)) return true;
        }
        return false;
      }
      unawaited(ask((holdersFor ?? _defaultHolders)(call)).then((ok) {
        _inFlight.remove(sha);
        if (ok || _holds(sha)) {
          fetched++;
          revision.value++;
        } else {
          missed++;
          _missAt[sha] = nowMs();
          if (_missAt.length > 256) _missAt.remove(_missAt.keys.first);
        }
        _pump();
      }));
    }
  }

  /// For /api/status. Counters, never a log line per picture.
  Map<String, Object> status() => {
        'stations': _deco.length,
        'accepted': accepted,
        'rejected': rejected,
        'fetched': fetched,
        'missed': missed,
        'strangerAsks': strangerAsks,
        'inFlight': _inFlight.length,
        'queued': _queued.length,
      };

  // ── Our own picture ─────────────────────────────────────────────────────

  MediaArchive? _archive() => MediaFetch.instance.archive?.call();

  /// Turn a picked image into this station's picture: a small square JPEG,
  /// made on a worker and kept in the media archive like any shared file, so
  /// whoever asks for it with `cmd:file` is answered by the same machinery.
  /// Returns its token for the profile's `avatar`, or null when the image
  /// could not be read or nothing small enough came out.
  Future<String?> pictureTokenFor(Uint8List source) async {
    final a = _archive();
    if (a == null) return null;
    Uint8List? thumb;
    try {
      thumb = await BackgroundService.runOffThread(
          () async => MediaPreviews.avatarThumb(source));
    } catch (_) {
      thumb = null;
    }
    if (thumb == null) return null;
    return await a.putBytesAsync(thumb, 'jpg', name: 'avatar.jpg');
  }

  /// The bytes of our own picture, if there is one.
  Uint8List? ownPictureBytes() {
    final token = ProfileService.instance.activeProfile?.avatar ?? '';
    final ref = MediaRef.parse(token);
    if (ref == null) return null;
    return _archive()?.get(ref.sha256);
  }

  String _fingerprint = '';
  Timer? _publishSoon;
  bool _started = false;

  /// Watch the active profile: a changed name, picture or description goes
  /// on the air five seconds after the last edit, whichever editor made it.
  /// The first profile seen is not "a change"; the catch-up airs it.
  void start() {
    if (_started) return;
    _started = true;
    _fingerprint = _currentFingerprint();
    _idsFingerprint = _identitiesFingerprint();
    ProfileService.instance.revision.addListener(_onProfile);
    unawaited(migrateLegacyAvatar());
  }

  String _currentFingerprint() {
    final p = ProfileService.instance.activeProfile;
    if (p == null) return '';
    return [p.id, p.wireCallsign, p.nickname, p.avatar, p.description]
        .join('\u0001');
  }

  /// What the person states of themselves beside the decoration (6.3.3):
  /// the issued callsigns and the other identities, with their scopes.
  String _identitiesFingerprint() {
    final p = ProfileService.instance.activeProfile;
    if (p == null) return '';
    return [
      p.id,
      p.wireCallsign,
      p.heldLicences.join(','),
      for (final i in p.identities) '${i.type}|${i.scope}|${i.values.join(',')}',
    ].join('\u0001');
  }

  String _idsFingerprint = '';
  Timer? _statesSoon;

  void _onProfile() {
    // The other identities changed and the decoration did not: state them
    // now. They otherwise wait for the decoration's own, daily, schedule,
    // and an address added today was told to nobody until tomorrow.
    final ids = _identitiesFingerprint();
    final idsChanged = ids != _idsFingerprint &&
        ids.split('\u0001').first == _idsFingerprint.split('\u0001').first;
    _idsFingerprint = ids;
    final f = _currentFingerprint();
    if (f == _fingerprint) {
      if (idsChanged) {
        _statesSoon?.cancel();
        _statesSoon = Timer(const Duration(seconds: 5),
            () => unawaited(XprsPublisher.instance.publishIdentities()));
      }
      return;
    }
    final sameStation = f.split('\u0001').first ==
        _fingerprint.split('\u0001').first;
    _fingerprint = f;
    if (!sameStation) {
      unawaited(migrateLegacyAvatar());
      return;
    }
    _publishSoon?.cancel();
    _publishSoon = Timer(const Duration(seconds: 5), () {
      unawaited(XprsPublisher.instance.publishDecoration());
      unawaited(publishKind0());
    });
  }

  /// A profile from before pictures were files kept its avatar as an image in
  /// its own folder, at whatever size it was picked. Make the thumbnail once,
  /// through the profile's storage (an encrypted profile keeps it inside its
  /// container), and name it on the profile. The original stays where it is.
  Future<void> migrateLegacyAvatar() async {
    final p = ProfileService.instance.activeProfile;
    if (p == null || p.avatar.isEmpty || p.avatar.startsWith('file:')) return;
    try {
      final bytes =
          await ProfileService.instance.storageForProfile(p.id).readBytes(p.avatar);
      if (bytes == null || bytes.isEmpty) return;
      final token = await pictureTokenFor(bytes);
      if (token == null) return;
      final now = ProfileService.instance.activeProfile;
      if (now == null || now.id != p.id || now.avatar != p.avatar) return;
      await ProfileService.instance.update(now.copyWith(avatar: token));
      LogService.instance.add('XPRS: profile picture moved to the media store');
    } catch (e) {
      LogService.instance.add('XPRS: profile picture not migrated ($e)');
    }
  }

  /// The NOSTR kind-0 note, for NOSTR clients that will never read a
  /// `t:identity`: the same name, description and thumbnail, inline.
  Future<void> publishKind0() async {
    final pub = kind0Publisher;
    final p = ProfileService.instance.activeProfile;
    if (pub == null || p == null) return;
    final bytes = ownPictureBytes();
    await pub(
      name: p.nickname,
      about: p.description,
      picture: bytes == null ? null : 'data:image/jpeg;base64,${base64Encode(bytes)}',
    );
  }
}
