/*
 * xprs_fetch — a station's archived messages, fetched without knowing where
 * they are (XPRS.md 12.6, 12.9, 12.12.2).
 *
 * The other half of the APRS-IS-like loop. Somebody opens a conversation
 * with X1BOA3, or looks at that callsign, and the words X1BOA3 said while
 * this station was away are somewhere in the archivers. Which one is not
 * the asker's business, and it is not the wapp's either (docs/architecture.md
 * 1: a wapp hands the core a question and reads what the store holds). So
 * the core asks, in 12.6's words -- `cmd:history only:X1BOA3 kind:message`
 * -- and follows the answers:
 *
 *   1. the archiver that answered for this callsign last time, then the
 *      archivers this station chose (12.3);
 *   2. a `code:404 m:try A,B` names stations that know more (12.6, 12.9):
 *      followed ONE hop, never a hop from a hop;
 *   3. a `code:206` is continued (11.2.1), a few pages at most: this is a
 *      catch-up on one conversation, not a replay of a year.
 *
 * A key (`kind:identity`) is asked more widely, because a sealed message
 * waits for it and the person may be nowhere in reach: hub1 first (the
 * primary directory, 6.4.2), the archives that person declared, then ours,
 * then the archives where identities meet (12.9.6, always-on first). What
 * comes back is bound by the lease rule (XprsPeople.claimCallsign): a key
 * that does not hold the callsign is not believed, whoever served it.
 *
 * What comes back enters through the one receive door like any replay. The
 * admission rule would drop a stranger's public words on a pocket phone
 * (12: silence is not consent), so this file answers one more question for
 * the funnel: [askedFor] -- "is this a row this station ASKED for" -- and
 * such a row goes on the followed shelf. What you asked for, you keep;
 * bounded by what a fetch can bring (a few pages, ten minutes apart, only
 * for stations somebody looked at).
 *
 * One ask in flight per callsign, never two to one archiver (a second ask
 * from the same requester supersedes the replay running for the first,
 * XprsHistoryServer), never to an archiver the poller is talking to, and
 * never for a station in earshot -- the air already carries it, and 12.5
 * says ask the author then.
 *
 * Every send and clock is injected, so the whole dance runs in a unit test
 * and on the three-station bench (test/support/mail_relay_sim.dart).
 */
library;

import 'dart:async';

import '../bridges/xprs_router.dart';
import '../log_service.dart';
import '../preferences_service.dart';
import 'xprs_archive.dart';
import 'xprs_catchup.dart';
import 'xprs_id.dart';
import 'xprs_monitor.dart';
import 'xprs_packet.dart';
import 'xprs_canonical.dart';
import '../people/xprs_people.dart' show XprsIdType;
import 'xprs_primary.dart';
import 'xprs_publisher.dart';
import 'xprs_vocab.dart';

class XprsFetch {
  XprsFetch._();
  static final XprsFetch instance = XprsFetch._();

  /// One fetch per station per this long: a conversation reopened every
  /// minute is not a new question.
  static const Duration everyPerStation = Duration(minutes: 10);

  /// A station never fetched before is asked for this far back; after that,
  /// `since:` is the newest message held from it.
  static const Duration firstWindow = Duration(days: 30);

  /// How far back a key fetch asks. A binding is re-announced every half hour
  /// (29.1), so anything an archiver kept is inside this.
  static const Duration identityWindow = Duration(days: 365);

  /// How long an unanswered ask holds the fetch before the next candidate
  /// is tried. XprsCatchup's figure, for the same reason.
  static const Duration askGrace = Duration(seconds: 40);

  /// Pages followed on `code:206`, and archivers tried, per fetch.
  static const int maxPages = 3;
  static const int maxTries = 4;

  /// A key is one small record any of many archives may hold, and a sealed
  /// message waits for it: more of them are asked than for talk.
  static const int maxKeyTries = 8;

  /// Rounds in which an archiver that stayed silent is asked again, inside
  /// [maxTries].
  static const int silentRounds = 2;

  // ── injected by the core (mesh_service); the defaults are the device ──────

  Future<void> Function(String wire)? send;
  List<String> Function()? archivers;

  /// The archives [call] itself declared (`t:mailbox hold:`, 13.12): they
  /// were handed its identity with every deposit, so a key is asked of them
  /// before anybody else. Default: [XprsArchive.holdersFor].
  List<String> Function(String call)? holdersOf;

  /// The archives where the federation's identities meet (12.9.6: the ones
  /// the names pull asks, always-on first). Asked for a key after this
  /// station's own. Default: [XprsCatchup.namesArchives].
  List<String> Function()? identityArchives;

  /// The primary directory, asked first for a key (6.4.2). Default: hub1,
  /// [xprsPrimaryCallsign].
  List<String> Function()? primaryArchives;
  String Function()? selfCallsign;
  bool Function(String call)? inEarshot;
  int? Function(String call)? newestHeldMs;
  bool Function(String archiver)? archiverBusy;
  int Function() nowMs = () => DateTime.now().millisecondsSinceEpoch;

  /// Off in tests, which drive [tick] themselves.
  bool autoTick = true;
  Timer? _wakeTimer;

  /// An archive that answers `429 m:busy` is serving somebody for a few
  /// seconds: it is asked again after each of these. Taken as a refusal, the
  /// key of the one holder that was up was given up on while the archive
  /// answered for two that were gone (2026-12-28).
  static List<Duration> busyWaits = const [
    Duration(seconds: 2),
    Duration(seconds: 4),
    Duration(seconds: 8),
    Duration(seconds: 16),
    Duration(seconds: 30),
  ];

  /// How long to wait before retrying an archiver the poller is talking to.
  static const Duration deferFor = Duration(seconds: 15);

  final Map<String, _Fetch> _open = {};
  final Map<String, _Fetch> _pending = {}; // ask id -> fetch
  final Map<String, int> _lastMs = {};
  final Map<String, String> _lastGood = {};
  static const int _rememberMax = 256;

  int requested = 0, skipped = 0, asks = 0, rows = 0;
  int redirects = 0, refused = 0, found = 0, empty = 0;

  /// Somebody wants [call]'s recent messages. Returns true when a fetch was
  /// opened; false when one is open already, one ran recently, the station
  /// is in earshot, or there is nobody to ask.
  bool requestStation(String call, {String reason = ''}) {
    // A chat on another network this device reads over its own account (a
    // bridge): its history is that network's to give, not an archiver's.
    final c = call.trim().toUpperCase();
    final asked = XprsRouter.instance.accountOf(c)?.history(c);
    if (asked != null) return asked;
    return _request(call, _kMessage, reason: reason);
  }

  /// Somebody needs [call]'s key: a message waits sealed-to-be in this
  /// station's outbox (XprsKeyWait). XPRS.md 12.12.1: "a station resolving a
  /// callsign across the internet sends `cmd:history kind:identity ... only:X`
  /// with `d:` naming a chosen always-on archiver", and an archiver keeps
  /// `t:identity` as a publication (12.1), so the binding is there to be
  /// replayed. The answer enters through the receive door like any replay,
  /// where `XprsIngest` verifies the self-signature and binds the key.
  ///
  /// Not skipped in earshot: a station in the room is asked `q:identity`
  /// directly as well, but one that has not answered is exactly why the key
  /// is still missing. One page is enough; the newest binding is the one.
  ///
  /// [first]: stations to ask before the archivers, in order (the carriers
  /// of the sealed packet that needs the key).
  bool requestKey(String call,
          {String reason = '', List<String> first = const []}) =>
      _request(call, _kIdentity, reason: reason, first: first);

  /// Somebody wants the files [publisher] described: its signed `t:file`
  /// descriptions (7.7.3), asked of the archivers with
  /// `cmd:history kind:file only:<publisher>` (12.6, 12.9.2). Kept on the
  /// followed shelf like every asked-for row, so [XprsArchive.query] reads
  /// them back; a neighbour that is no public archiver still answers with
  /// the descriptions of files it holds the bytes of.
  ///
  /// Completes when the fetch closes: true when any archiver brought rows.
  /// A fetch already open is joined; one that ran in the last
  /// [everyPerStation] is not repeated (false: read what the archive has).
  /// Not skipped in earshot: a publisher's files are not on the air.
  /// [requestKey], completing when the fetch closes: true when any
  /// archiver brought rows. For a caller that waits on the identity it asked
  /// for (a file's holder an archiver named, XprsFileFetch.holderNamed) and
  /// should act the moment it lands, not on a timer.
  Future<bool> requestKeys(String call,
          {String reason = '', List<String> first = const []}) =>
      _requestDone(call, _kIdentity, reason: reason, first: first);

  Future<bool> requestFiles(String publisher,
          {String reason = '', List<String> first = const []}) =>
      _requestDone(publisher, _kFile, reason: reason, first: first);

  /// Where [call] says its mail is left (`t:mailbox hold:`, 9.12), asked of
  /// the archivers (`kind:mailbox only:<call>`): for a station this one
  /// must leave something with and cannot place (a request to join for a
  /// group's moderator, a grant for its invitee). Completes when the fetch
  /// closes; the declaration lands where every one does
  /// (XprsArchive.holdersFor).
  Future<bool> requestMailbox(String call,
          {String reason = '', List<String> first = const []}) =>
      _requestDone(call, _kMailbox, reason: reason, first: first);

  /// [_request], completing when the fetch closes: true when any archiver
  /// brought rows. A fetch already open is joined.
  Future<bool> _requestDone(String call, String kind,
      {String reason = '', List<String> first = const []}) {
    final key = _keyOf(kind, _base(call));
    final open = _open[key];
    if (open != null) return open.done.future;
    if (!_request(call, kind, reason: reason, first: first)) {
      return Future.value(false);
    }
    return _open[key]?.done.future ?? Future.value(false);
  }

  /// The archiver that last brought rows for [call], if any: the first one
  /// to ask next time, and a likely holder of the files it described.
  String? lastAnswered(String call) => _lastGood[_base(call)];

  /// Whose is [data], an identity of kind [idtype] (6.3.3 "the question the
  /// other way")? Asked of hub1 or whoever stands in for it, then of our own
  /// archives, then where identities meet. What comes back is the signed
  /// statement and the key that proves it, through the receive door like any
  /// replay; read it off XprsPeople. True when any archive brought one.
  Future<bool> requestClaims(String idtype, String data, {String reason = ''}) {
    final type = idtype.trim().toLowerCase();
    final value = XprsIdType.normalise(type, data);
    final self = _base(selfCallsign?.call() ?? XprsArchive.instance.selfCallsign);
    if (type.isEmpty || value.isEmpty || self.isEmpty) return Future.value(false);
    final what = '$type:$value';
    final key = _keyOf(_kClaim, what);
    final open = _open[key];
    if (open != null) return open.done.future;
    requested++;
    final now = nowMs();
    final candidates = <String>{
      for (final a in [
        ...primaryArchives?.call() ?? XprsCanonical.instance.archives,
        ...archivers?.call() ??
            PreferencesService.instanceSync?.xprsArchivers ??
            const <String>[],
        ...identityArchives?.call() ?? XprsCatchup.instance.namesArchives,
      ])
        if (_base(a).isNotEmpty && _base(a) != self) _base(a),
    }.toList();
    if (candidates.isEmpty ||
        now - (_lastMs[key] ?? 0) < everyPerStation.inMilliseconds) {
      skipped++;
      return Future.value(false);
    }
    _lastMs[key] = now;
    if (_lastMs.length > _rememberMax) _lastMs.remove(_lastMs.keys.first);
    final f = _open[key] = _Fetch(what, candidates, self, _kClaim)
      ..idtype = type
      ..data = value;
    LogService.instance.add('XPRS fetch: whose $type account'
        '${reason.isEmpty ? "" : " ($reason)"}, ${candidates.length} archiver(s) to try (6.3.3)');
    unawaited(tick());
    return f.done.future;
  }

  static const String _kMessage = 'message';

  /// A claim is an identity packet asked for by what it states.
  static const String _kClaim = 'claim';
  static bool _small(String kind) =>
      kind == _kIdentity || kind == _kMailbox || kind == _kClaim;
  static const String _kIdentity = 'identity';
  static const String _kFile = 'file';
  static const String _kMailbox = 'mailbox';
  static String _keyOf(String kind, String call) =>
      kind == _kMessage ? call : '$kind:$call';

  bool _request(String call, String kind,
      {String reason = '', List<String> first = const []}) {
    final c = _base(call);
    final self = _base(selfCallsign?.call() ?? XprsArchive.instance.selfCallsign);
    // A group declares where its key holder reads too (9.12), so a mailbox
    // is asked for a group as for a station.
    if (c.isEmpty ||
        self.isEmpty ||
        c == self ||
        // A torrent's key binding is asked for like a station's.
        (!xprsAddressesStation(c) &&
            kind != _kMailbox &&
            !(kind == _kIdentity && c.startsWith('X6')))) {
      return false;
    }
    requested++;
    final now = nowMs();
    final key = _keyOf(kind, c);
    if (_open.containsKey(key) ||
        now - (_lastMs[key] ?? 0) < everyPerStation.inMilliseconds ||
        (kind == _kMessage &&
            (inEarshot?.call(c) ?? XprsMonitor.instance.heardDirectly(c)))) {
      skipped++;
      return false;
    }
    final candidates = <String>[];
    void add(String a) {
      final b = _base(a);
      // A station's words are asked of its archives, not of itself (it is
      // away, or it would be heard). Its files may be asked of it: a holder
      // answers with the descriptions of what it holds (12.9.2), and a
      // caller that names it in [first] means exactly that.
      if (b.isEmpty || b == self || candidates.contains(b)) return;
      if (b == c && kind != _kFile) return;
      candidates.add(b);
    }

    for (final a in first.take(3)) {
      if (xprsAddressesStation(a)) add(a);
    }
    final aboutThem = kind == _kIdentity || kind == _kMailbox;
    // A key is asked of hub1 first: the primary directory (6.4.2), which
    // keeps every account's record and serves only the key that holds
    // each callsign.
    if (kind == _kIdentity) {
      for (final a in primaryArchives?.call() ?? XprsCanonical.instance.archives) {
        add(a);
      }
    }
    final good = _lastGood[c];
    if (good != null) add(good);
    // Then of the archives that person chose: every deposit of theirs
    // carried their identity there.
    if (aboutThem) {
      for (final a in holdersOf?.call(c) ?? XprsArchive.instance.holdersFor(c)) {
        add(a);
      }
    }
    for (final a in archivers?.call() ??
        PreferencesService.instanceSync?.xprsArchivers ??
        const <String>[]) {
      add(a);
    }
    // Then where identities meet (12.9.6). Our own archives may be phones
    // that never heard of the person; the always-on ones pull every
    // identity the federation holds, and an X1 to X5 key read from any of
    // them proves itself by arithmetic (section 3), so asking them is safe.
    if (aboutThem) {
      for (final a in identityArchives?.call() ??
          XprsCatchup.instance.namesArchives) {
        add(a);
      }
    }
    if (candidates.isEmpty) {
      skipped++;
      return false;
    }
    _lastMs[key] = now;
    if (_lastMs.length > _rememberMax) _lastMs.remove(_lastMs.keys.first);
    _open[key] = _Fetch(c, candidates, self, kind);
    LogService.instance.add('XPRS fetch: $c${kind == _kMessage ? "" : " ($kind)"} asked for'
        '${reason.isEmpty ? "" : " ($reason)"}, ${candidates.length} '
        'archiver(s) to try (12.6)');
    unawaited(tick());
    return true;
  }

  /// One wake, not a poll: a fetch is a person's question with an answer
  /// due within a grace, so the next look is scheduled ONCE per ask (its
  /// grace) or once per deferral, and nothing runs while no fetch is open
  /// (docs/performance.md 6.5). Results move the fetch along on arrival.
  void _wake(Duration after) {
    if (!autoTick || _open.isEmpty) return;
    _wakeTimer?.cancel();
    _wakeTimer = Timer(after, () {
      _wakeTimer = null;
      if (_open.isNotEmpty) unawaited(tick());
    });
  }

  /// Move every open fetch along: ask the next archiver when nothing is out
  /// (or the last ask outlived its grace), close what has nobody left.
  Future<void> tick() async {
    final now = nowMs();
    for (final f in List.of(_open.values)) {
      if (f.askId != null && now - f.askedAtMs < askGrace.inMilliseconds) {
        continue; // waiting on an answer
      }
      if (f.askId != null) {
        _pending.remove(f.askId); // outlived its grace
        // Silence is not an answer: on Bluetooth a single ask is lost some
        // of the time. Asked again in a later round, unlike one that said
        // it had nothing.
        final a = f.archiver;
        if (a != null && f.rowsThisAsk == 0 && !f.silent.contains(a)) {
          f.silent.add(a);
        }
      }
      f.askId = null;
      await _askNext(f, now);
    }
  }

  Future<void> _askNext(_Fetch f, int now, {String? continueAt}) async {
    if (now < f.notBeforeMs) return; // its own timer goes on with it
    // What is held already, before an archive is picked: read on the thread
    // of the archive, and whoever moves this fetch along meanwhile finds it
    // busy.
    if (f.sinceMs == null &&
        !_small(f.kind) &&
        newestHeldMs == null &&
        XprsArchive.instance.readsOffThread) {
      if (f.reading) return;
      f.reading = true;
      try {
        f.sinceMs = await XprsArchive.instance
            .newestPtsLater(f.call, types: [f.kind == _kFile ? 'file' : 'message']);
      } catch (_) {
        // Not readable: asked from the usual date.
      } finally {
        f.reading = false;
      }
      f.sinceMs ??= now -
          (f.kind == _kFile ? identityWindow : firstWindow).inMilliseconds;
      if (f.done.isCompleted) return;
    }
    String? archiver;
    int? untilMs;
    if (continueAt != null) {
      archiver = continueAt;
      untilMs = f.untilMs;
    } else {
      final tries = f.more +
          (_small(f.kind) ? maxKeyTries : maxTries);
      while (f.tried < f.candidates.length && f.tried < tries) {
        final a = f.candidates[f.tried];
        if (archiverBusy?.call(a) ??
            XprsCatchup.instance.busyWith(a, nowMs: now)) {
          _wake(deferFor);
          return; // the poller is talking to it; look again shortly
        }
        f.tried++;
        archiver = a;
        break;
      }
      if (archiver == null &&
          f.silent.isNotEmpty &&
          f.rounds < silentRounds &&
          f.tried < tries) {
        f.rounds++;
        f.candidates.addAll(f.silent);
        f.silent.clear();
        LogService.instance.add('XPRS fetch: ${f.call} — asking the silent '
            'archiver(s) again (round ${f.rounds + 1})');
        await _askNext(f, now);
        return;
      }
      if (archiver == null && f.busy.isNotEmpty && f.busyRounds < busyWaits.length) {
        // Everybody else was asked: the busy ones again, a little later. It
        // is the same ask, so it takes no place from another archive.
        final wait = busyWaits[f.busyRounds++];
        f
          ..candidates.addAll(f.busy)
          ..tried = f.tried.clamp(0, f.candidates.length - f.busy.length)
          ..more += f.busy.length
          ..busy.clear()
          ..notBeforeMs = now + wait.inMilliseconds;
        if (autoTick) {
          Timer(wait, () {
            f.notBeforeMs = 0;
            if (!f.done.isCompleted && f.askId == null) {
              unawaited(_askNext(f, nowMs()));
            }
          });
        }
        return;
      }
      if (archiver == null) {
        // Nobody said no, only "busy": worth another question soon.
        if (f.busy.isNotEmpty) _lastMs.remove(_keyOf(f.kind, f.call));
        _close(f, 'nobody left to ask');
        return;
      }
      f.pages = 0;
      f.untilMs = null;
      f.oldestMs = null;
    }
    final since = f.sinceMs ??= () {
      // A key binding is re-announced, never revised by an older one: ask far
      // back, and the newest-first page brings the one that counts.
      if (_small(f.kind)) {
        return now - identityWindow.inMilliseconds;
      }
      // A publisher's files: what is newer than the newest description held,
      // else a year (a release can be months old and still the newest).
      if (f.kind == _kFile) {
        return XprsArchive.instance.newestPts(f.call, types: const ['file']) ??
            now - identityWindow.inMilliseconds;
      }
      final held = newestHeldMs?.call(f.call) ??
          XprsArchive.instance.newestPts(f.call, types: const ['message']);
      return held ?? now - firstWindow.inMilliseconds;
    }();
    final p = XprsPacket.of({
      't': 'command',
      'f': f.self,
      'd': archiver,
      'ts': xprsNowTs(now),
      'cmd': 'history',
      'kind': f.kind == _kClaim ? _kIdentity : f.kind,
      'only': f.kind == _kClaim ? null : f.call,
      'idtype': f.idtype.isEmpty ? null : f.idtype,
      'data': f.data.isEmpty ? null : f.data,
      'since': xprsNowTs(since),
      'until': untilMs == null ? null : xprsNowTs(untilMs),
    });
    if (!p.fits) {
      _close(f, 'ask does not fit');
      return;
    }
    final id = xprsIdentifier(p);
    f
      ..archiver = archiver
      ..askId = id
      ..askedAtMs = now
      ..rowsThisAsk = 0;
    _pending[id] = f;
    asks++;
    _wake(askGrace + const Duration(seconds: 1)); // give up on it, if unanswered
    final out = send ?? ((w) => XprsPublisher.instance.publishAsk(w));
    await out(p.encode());
  }

  /// A `t:result` arrived; ours if `r:` names an ask of ours.
  void onResult(XprsPacket p) {
    final r = p['r'] ?? '';
    final f = _pending[r];
    if (f == null) return;
    final code = int.tryParse(p['code'] ?? '') ?? 0;
    final from = f.archiver ?? '';
    switch (code) {
      case 202:
        return; // the page follows
      case 429:
        refused++;
        _pending.remove(r);
        f.askId = null;
        if ((p['m'] ?? '').trim() == 'busy' && from.isNotEmpty) f.busy.add(from);
        unawaited(_askNext(f, nowMs()));
        return;
      case 404:
        _pending.remove(r);
        f.askId = null;
        // A miss is not a dead end (12.6): follow who it names, one hop.
        final tries = _tries(p['m']);
        if (tries.isNotEmpty && !f.viaRedirect.contains(from)) {
          for (final t in tries) {
            final b = _base(t);
            if (b.isEmpty || b == f.self || b == f.call) continue;
            if (f.candidates.contains(b)) continue;
            f.candidates.add(b);
            f.viaRedirect.add(b);
            redirects++;
          }
        }
        unawaited(_askNext(f, nowMs()));
        return;
      case 206:
      case 200:
        _pending.remove(r);
        f.askId = null;
        if (f.rowsThisAsk > 0) {
          _lastGood[f.call] = from;
          if (_lastGood.length > _rememberMax) {
            _lastGood.remove(_lastGood.keys.first);
          }
        }
        if (code == 206 &&
            f.rowsThisAsk > 0 &&
            f.pages + 1 <
                (_small(f.kind) ? 1 : maxPages)) {
          // More held than served: continue before the oldest row this page
          // brought (11.2.1), and only if that is progress.
          final oldest = f.oldestMs;
          final next = oldest == null ? null : (oldest ~/ 1000) * 1000 + 1000;
          final prev = f.untilMs;
          if (next != null && (prev == null || next < prev)) {
            f.pages++;
            f.untilMs = next;
            unawaited(_askNext(f, nowMs(), continueAt: from));
            return;
          }
        }
        if (f.rowsThisAsk > 0 || f.pagesTotal > 0) {
          found++;
          _close(f, 'done, ${f.rowsTotal} row(s) from $from');
        } else {
          empty++;
          unawaited(_askNext(f, nowMs())); // it had nothing; somebody else may
        }
        return;
      default:
        return;
    }
  }

  static List<String> _tries(String? m) => xprsTryCallsigns(m);

  /// Every packet off every lane, before the echo check: count the rows a
  /// fetch's page brought, and move its cursor.
  void noteHeard(XprsPacket p) {
    if (_open.isEmpty) return;
    final f = _owner(p);
    if (f == null) return;
    f.rowsThisAsk++;
    f.rowsTotal++;
    rows++;
    final ts = xprsParseTs(p['ts']);
    if (ts != null && (f.oldestMs == null || ts < f.oldestMs!)) {
      f.oldestMs = ts;
    }
  }

  /// Is an ask of ours out right now (inside its grace)? XprsCatchup's
  /// gate reads it, so the poller does not send to an archiver mid-page.
  bool get askOut {
    final now = nowMs();
    return _open.values.any(
        (f) => f.askId != null && now - f.askedAtMs < askGrace.inMilliseconds);
  }

  /// Is [p] a row this station asked for? The funnel's admission consults
  /// it: such a row is kept on the followed shelf whatever the policy says
  /// about strangers.
  bool askedFor(XprsPacket p) => _open.isNotEmpty && _owner(p) != null;

  _Fetch? _owner(XprsPacket p) {
    final talk = XprsArchive.kXprsTalk.contains(p.type);
    if (!talk && p.type != _kIdentity && p.type != _kFile && p.type != _kMailbox) {
      return null;
    }
    final now = nowMs();
    final from = _base(p['f'] ?? '');
    final to = _base(p['d'] ?? '');
    for (final f in _open.values) {
      if (f.askId == null || now - f.askedAtMs > askGrace.inMilliseconds) {
        continue;
      }
      // A key fetch owns the station's own t:identity and nothing else; a
      // file fetch the publisher's own t:file (undirected: a description).
      // A mailbox fetch, the station's own declarations.
      if (f.kind == _kClaim) {
        if (p.type == _kIdentity && xprsStates(p, f.idtype, f.data)) return f;
        continue;
      }
      if (f.kind == _kIdentity || f.kind == _kMailbox) {
        if (p.type == f.kind && from == f.call) return f;
        continue;
      }
      if (f.kind == _kFile) {
        if (p.type == _kFile && from == f.call && to.isEmpty) return f;
        continue;
      }
      if (talk && (from == f.call || to == f.call)) return f;
    }
    return null;
  }

  void _close(_Fetch f, String why) {
    _open.remove(_keyOf(f.kind, f.call));
    if (f.askId != null) _pending.remove(f.askId);
    if (!f.done.isCompleted) f.done.complete(f.rowsTotal > 0);
    LogService.instance.add('XPRS fetch: ${f.call}'
        '${f.kind == _kMessage ? "" : " (${f.kind})"} — $why');
  }

  Map<String, dynamic> get json => {
        'open': _open.keys.toList(),
        'requested': requested,
        'skipped': skipped,
        'asks': asks,
        'rows': rows,
        'redirects': redirects,
        'refused': refused,
        'found': found,
        'empty': empty,
      };

  static String _base(String c) => c.trim().toUpperCase().split('-').first;

  /// Tests: forget everything, seams included.
  void debugReset() {
    _wakeTimer?.cancel();
    _wakeTimer = null;
    _open.clear();
    _pending.clear();
    _lastMs.clear();
    _lastGood.clear();
    requested = skipped = asks = rows = 0;
    redirects = refused = found = empty = 0;
    send = null;
    archivers = null;
    holdersOf = null;
    identityArchives = null;
    primaryArchives = null;
    selfCallsign = null;
    inEarshot = null;
    newestHeldMs = null;
    archiverBusy = null;
    nowMs = () => DateTime.now().millisecondsSinceEpoch;
    autoTick = true;
  }
}

/// Does [p] state [value] as an identity of kind [idtype] (6.3.3)?
bool xprsStates(XprsPacket p, String idtype, String value) =>
    p.type == 'identity' &&
    (p['idtype'] ?? '').trim().toLowerCase() == idtype &&
    (p['data'] ?? '').split(',').any((v) => XprsIdType.normalise(idtype, v) == value);

class _Fetch {
  _Fetch(this.call, this.candidates, this.self, this.kind);
  final String call;
  /// The packet type asked for: `message`, `identity` for a key, or `file`
  /// for a publisher's file descriptions.
  final String kind;
  final String self;

  /// A claim: the identity it is about.
  String idtype = '', data = '';
  final List<String> candidates;
  final Set<String> viaRedirect = {};
  /// Asked, and never answered within the grace: asked again next round.
  final List<String> silent = [];
  int rounds = 0;
  /// Said `429 m:busy` since they were last asked, and how often that made
  /// this wait; nothing is asked before [notBeforeMs].
  final Set<String> busy = {};
  int busyRounds = 0, notBeforeMs = 0;
  /// Asks beyond the tries of a fetch, for those.
  int more = 0;
  /// Completed with "rows arrived" when the fetch closes (requestFiles).
  final Completer<bool> done = Completer<bool>();
  int tried = 0;
  String? archiver;
  String? askId;
  int askedAtMs = 0;
  int? sinceMs;

  /// [sinceMs] is being read.
  bool reading = false;
  int? untilMs;
  int? oldestMs;
  int pages = 0;
  int rowsThisAsk = 0;
  int rowsTotal = 0;
  int get pagesTotal => pages;
}
