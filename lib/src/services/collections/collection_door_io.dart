/*
 * The door of a private collection (plan-collections §2e): the one way its
 * catalog and its bytes leave the device that holds it.
 *
 * A member asks over a Reticulum link to the holder (encrypted end to end,
 * so nobody on the way reads the answer) with a signed ask of the words
 * XPRS already has: `t:command cmd:history only:<X6> since:` for what
 * changed, `t:command cmd:file file:<ref>` for a range of the archive or of
 * a file. The holder checks the signature against the key it knows for the
 * asker and the asker against the collection's roster, and answers only a
 * member; anybody else is told what an unknown collection would say (404).
 *
 * There is no shared reading key: nothing a member holds lets another
 * person in, and taking a member out closes the door to them at once.
 *
 * The door is the one place that decides which lanes carry private bytes:
 * Reticulum links only, for now. A LAN or Bluetooth lane joins here once it
 * carries its own end-to-end encryption.
 */
import 'dart:async';
import 'dart:typed_data';

import '../../profile/profile_service.dart';
import '../log_service.dart';
import '../reticulum/rns_service.dart';
import '../station/station_api.dart' show identityKeyOf;
import '../xprs/xprs_publisher.dart';
import '../xprs/xprs_knock.dart';
import '../xprs/xprs_packet.dart';
import '../xprs/xprs_sig.dart';
import '../xprs/xprs_vocab.dart' show xprsNowTs, xprsParseTs;
import 'collection_stats_io.dart';

/// What the holder answers at the door: a status, the lines of a history,
/// or a range with the file's whole size.
typedef CollectionDoorAnswer = ({int status, List<String> lines, Uint8List? bytes, int size});

class CollectionDoor {
  CollectionDoor._();

  /// The request path on the holder's `xprs/wapp` destination.
  static const String path = '/xprs/collection';

  /// How far an ask's `ts:` may be from the holder's clock.
  static const Duration skew = Duration(minutes: 10);

  /// The largest range one ask reads.
  static const int rangeMax = 256 * 1024;

  /// Asks served, and refused (not signed, not a member, not here).
  static int served = 0, refused = 0;

  // ── the holder ──

  /// Whether the door is open on this device (it serves while a private
  /// collection is held here).
  static bool _serving = false;

  /// Starts answering. [answer] decides, given the verified asker and the
  /// ask; it is the shelf's (it keeps the rosters).
  static void serve(
      Future<CollectionDoorAnswer> Function(String from, XprsPacket ask, int offset, int length)
          answer,
      {Uint8List? Function(String call)? keyOf,
      Future<CollectionDoorAnswer?> Function(String from, XprsPacket ask, int offset, int length, List<Object?> given)? team}) {
    _team = team;
    _decide = answer;
    _keyOf = keyOf;
    if (_serving) return;
    _serving = true;
    RnsService.instance.serveRequests(path, (data, link) => handle(data));
  }

  static Future<CollectionDoorAnswer> Function(String, XprsPacket, int, int)? _decide;
  static Uint8List? Function(String call)? _keyOf;

  /// Who knocked and proved their key with it, this run.
  static final Map<String, Uint8List> _proven = {};
  static Uint8List? provenKey(String call) => _proven[call];

  /// What several people do in a private torrent (torrent_private_io.dart), asked
  /// first; null from it: the question is another one.
  static Future<CollectionDoorAnswer?> Function(String, XprsPacket, int, int, List<Object?>)? _team;

  /// One ask at the door, as the link carries it (`[wire, offset, length,
  /// identity]`),
  /// answered as the link sends it back.
  static Future<Map<String, Object?>> handle(Object? data) async {
    final decide = _decide;
    final a = decide == null ? no(404) : await _answer(data, decide, _keyOf);
    a.status == 200 || a.status == 206 ? served++ : refused++;
    if (a.status != 200 && a.status != 206) CollectionStats.instance.refusedAsk();
    final out = a.bytes;
    if (out != null) CollectionStats.instance.sentBytes(out.length);
    return {
      's': a.status,
      if (a.lines.isNotEmpty) 'w': a.lines,
      if (a.bytes != null) 'b': a.bytes,
      if (a.size > 0) 'z': a.size,
    };
  }

  static CollectionDoorAnswer no(int status) =>
      (status: status, lines: const <String>[], bytes: null, size: 0);

  static Future<CollectionDoorAnswer> _answer(
      Object? data,
      Future<CollectionDoorAnswer> Function(String, XprsPacket, int, int) answer,
      Uint8List? Function(String call)? keyOf) async {
    CollectionDoorAnswer refuse(int status, String why) {
      LogService.instance.add('collections: door refused ($status): $why');
      return no(status);
    }
    if (data is! List || data.isEmpty || data[0] is! String) {
      return refuse(400, 'not an ask (${data.runtimeType})');
    }
    final p = XprsPacket.parse(data[0] as String);
    if (p == null || p.type != 'command') return refuse(400, 'not a command');
    final from = (p['f'] ?? '').trim().toUpperCase().split('-').first;
    final at = xprsParseTs(p['ts']);
    final now = DateTime.now().millisecondsSinceEpoch;
    if (from.isEmpty || at == null || (now - at).abs() > skew.inMilliseconds) {
      return refuse(400, '$from: its time is off (${p['ts']})');
    }
    // The asker's key: as this holder knows it, or proven by the asker's own
    // `t:identity` sent along (its callsign derives from its key, as a
    // station's visit proves itself). Neither: nobody, as far as it can tell.
    final known = keyOf?.call(from);
    var signed = known != null && xprsVerify(p, known) == XprsSigState.verified;
    if (!signed && data.length > 3 && data[3] is String) {
      final id = XprsPacket.parse(data[3] as String);
      final proven = id != null && id.type == 'identity' ? identityKeyOf(id, from).key : null;
      signed = proven != null && xprsVerify(p, proven) == XprsSigState.verified;
      if (signed) {
        if (_proven.length > 1000) _proven.remove(_proven.keys.first);
        _proven[from] = proven;
      }
    }
    if (!signed) return refuse(404, '$from: not signed by a key this holder can tell');
    final off = data.length > 1 && data[1] is int ? data[1] as int : 0;
    var len = data.length > 2 && data[2] is int ? data[2] as int : 0;
    if (off < 0 || len < 0) return no(400);
    if (len > rangeMax) len = rangeMax;
    try {
      final t = await _team?.call(from, p, off, len, data.length > 4 ? data.sublist(4) : const []);
      return t ?? await answer(from, p, off, len);
    } catch (e) {
      LogService.instance.add('collections: door: $e');
      return no(500);
    }
  }

  // ── a member ──

  /// Asks [holder] at the door: [fields] of a `t:command` signed by this
  /// profile, as the profile (a person is let in, not a device: the
  /// callsign is the one whose key signs), and a range when it reads
  /// bytes. Null: no link, no key, or no answer.
  /// [give]: what goes with the question (`cmd:put`).
  static Future<Map?> ask(String holder, Map<String, String?> fields,
      {int offset = 0, int length = 0, List<Object?> give = const []}) async {
    final d = xprsProfileScalar();
    final me = ProfileService.instance.activeProfile?.wireCallsign ?? '';
    if (d == null || me.isEmpty) return null;
    final p = XprsPacket.of({
      't': 'command',
      'f': me,
      'd': holder.toUpperCase(),
      'ts': xprsNowTs(),
      ...fields,
    });
    final wire = xprsSign(p, d).encode();
    final rns = RnsService.instance;
    Map? no;
    for (var again = false, fresh = false, others = 0;;) {
      final link = rns.stationRequests(holder);
      if (link == null) {
        LogService.instance.add('collections: door of $holder: its station is not known here');
        return no;
      }
      final old = link.isOpen;
      final up = old || await link.open(timeout: const Duration(seconds: 20));
      if (up) {
        // A link from before may lead to a phone that sleeps since: a list is not
        // waited for as long there.
        final r = await link.request(path, [wire, offset, length, XprsPublisher.instance.ownIdentityWire() ?? '', ...give],
            timeout: Duration(seconds: old && length == 0 ? 25 : 60));
        if (r != null && r is! Map) return null;
        if (r is Map) {
          // They have several devices, and another one may hold it.
          if (r['s'] != 404 || others >= 3 || !rns.askAnotherOf(holder)) return r;
          no = r;
          others++;
          continue;
        }
        LogService.instance.add('collections: door of $holder: no answer to ${fields['cmd']}');
      } else {
        LogService.instance.add('collections: door of $holder: no link');
      }
      // The link is left, and the next ask opens a fresh one (a link the far end
      // lost stays "active" and answers nothing, for good).
      // A link from before that went silent: a fresh one before anything else.
      if (old && !fresh) {
        fresh = true;
        rns.dropStationRequests(holder);
        continue;
      }
      // No link at all: another device of theirs is asked.
      // And the way that brought nothing is forgotten and asked for again: it was kept
      // while the phone stood on the same desk (2027-01-02).
      if (!up) rns.stationPathFailed(holder);
      if (rns.dropStationRequests(holder, failed: !up) && others < 3) {
        others++;
        continue;
      }
      // A phone asleep: asked to come up, and the door is tried once more.
      if (again || no != null || !await _wake(holder, me, fields)) return no;
      again = true;
    }
  }

  /// How often one holder is asked to come up for its doors.
  static Duration wakeEvery = const Duration(minutes: 2);
  static final Map<String, ({int at, Future<bool> up})> _woken = {};

  /// One question for everybody here who waits at a door of [holder].
  static Future<bool> _wake(String holder, String me, Map<String, String?> fields) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final last = _woken[holder];
    if (last != null && now - last.at < wakeEvery.inMilliseconds) return last.up;
    if (_woken.length > 256) _woken.remove(_woken.keys.first);
    final up = XprsKnock.instance
        .ask(holder, self: me, ref: fields['file'] ?? '', x6: fields['only'] ?? '')
        .then<bool>((a) async {
      // "Not here" is what a private torrent says to anybody who asks in the open.
      // It is up, and its door decides.
      if (a != KnockAnswer.gives && a != KnockAnswer.hasNot) return false;
      // It is up. Without a new way in time the link asks for one itself.
      await RnsService.instance.filesPathAnew(holder, const Duration(seconds: 10));
      return true;
    }).catchError((Object _) => false);
    _woken[holder] = (at: now, up: up);
    return up;
  }

  /// What changed in [x6] at [holder] since [since] (a `ts:`), as packets:
  /// the collection's identity, its archive line, then a line per file.
  /// Null: not answered; an empty list: refused (not a member, not there).
  static Future<List<XprsPacket>?> history(String holder, String x6, String? since) async {
    final r = await ask(holder, {'cmd': 'history', 'only': x6, 'since': since});
    if (r == null) return null;
    if (r['s'] != 200) {
      LogService.instance.add('collections: door of $holder answered ${r['s']} for $x6');
      return const [];
    }
    return [
      for (final w in (r['w'] as List? ?? const []))
        if (w is String) ?XprsPacket.parse(w),
    ];
  }

  /// [length] bytes at [offset] of [ref] (the archive's id or a file's
  /// ref) from [holder], with its whole size. Null: no answer (asked
  /// again later); an answer without bytes: the door said no (its status).
  static Future<CollectionDoorAnswer?> read(
      String holder, String ref, int offset, int length) async {
    final r = await ask(holder, {'cmd': 'file', 'file': ref},
        offset: offset, length: length);
    if (r == null) return null;
    final s = r['s'], b = r['b'], z = r['z'];
    if (s != 206 || b is! Uint8List || z is! int) {
      return (status: s is int ? s : 500, lines: const <String>[], bytes: null, size: 0);
    }
    return (status: 206, lines: const <String>[], bytes: b, size: z);
  }

  /// [read], as the bytes and the whole size alone. Null: not given.
  static Future<(Uint8List, int)?> range(
      String holder, String ref, int offset, int length) async {
    final r = await read(holder, ref, offset, length);
    final b = r?.bytes;
    if (b != null) CollectionStats.instance.receivedBytes(b.length);
    return b == null ? null : (b, r!.size);
  }
}
