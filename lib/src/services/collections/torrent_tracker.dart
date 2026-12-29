/*
 * Who has a file, known by its hash alone (XPRS.md 8.1, 12.9.2): the
 * archives are asked `q:have file:<hash>`, and each answers with the holders
 * its index names (`404 m:try`) or that it has the file itself. The archives
 * are the tracker of a torrent; they never carry its bytes.
 *
 * A name in an answer becomes a source once its Reticulum identity is known:
 * the station states it, signed (6.3.3 `idtype:reticulum`), and the archive
 * that named it has that statement, so it is asked for the station's keys
 * when they are not here. No address is looked up or remembered.
 */
import 'dart:async';

import 'package:reticulum/reticulum.dart';

import '../../profile/device_identity.dart';
import '../media/media_fetch.dart';
import '../reticulum/rns_service.dart';
import '../xprs/xprs_primary.dart' show xprsPrimaryCallsign;
import '../xprs/xprs_archive.dart';
import '../xprs/xprs_archivers_known.dart';
import '../xprs/xprs_fetch.dart';
import '../xprs/xprs_id.dart';
import '../xprs/xprs_ingest.dart';
import '../xprs/xprs_packet.dart';
import '../xprs/xprs_publisher.dart';
import '../xprs/xprs_vocab.dart';

class TorrentTracker {
  TorrentTracker._();
  static final TorrentTracker instance = TorrentTracker._();
  static TorrentTracker debugFresh() => TorrentTracker._();

  /// How many archives are asked at once, and how long one has to answer.
  static int asks = 3;
  static Duration within = const Duration(seconds: 12);

  final Map<String, void Function(XprsPacket p)> _waiting = {};
  bool _listening = false;

  // Seams for a test.
  String Function() self = () => DeviceIdentity.instance.ready
      ? DeviceIdentity.instance.callsign
      : XprsArchive.instance.archiverName;
  List<String> Function() archives = () => {
        ...?MediaFetch.instance.archivers?.call().take(asks - 1),
        xprsPrimaryCallsign, // also for a device that leans on none yet
      }.toList();
  Future<void> Function(String wire) send =
      (w) => XprsPublisher.instance.publishWire(w);
  Future<void> Function(String archive) whenAskable = _whenAskable;

  /// Completes when a question can leave this device at all. At once unless
  /// the host says otherwise: a phone also has lanes that need no network.
  Future<void> Function() whenUp = () async {};
  Future<RnsIdentity?> Function(String call, String namedBy) reach = _reach;
  int Function(String call) tierOf = tierOfStation;

  /// The holders of the file [ref] (`<hash>.<ext>`), each told to [found]
  /// as soon as an archive names it (with the archive that did). Completes
  /// when every archive asked has answered, or [within] is over.
  ///
  /// An archive that knows a holder says the size with it; one that knows
  /// none names other archives instead (XPRS.md 12.9.2). Those are asked
  /// once, never taken for holders: three stations that have nothing were
  /// looked for over a minute, the one that had it last (2026-12-28).
  Future<void> holders(
      String ref, void Function(String call, String namedBy) found) async {
    if (!_listening) {
      _listening = true;
      XprsIngest.resultListeners.add(_onResult);
    }
    final me = self().split('-').first.toUpperCase();
    final to = <String>{
      for (final a in archives()) a.split('-').first.trim().toUpperCase()
    }.where((a) => a.isNotEmpty && a != me).take(asks).toList();
    if (me.isEmpty || to.isEmpty) return;
    final seen = <String>{};
    final asked = {me, ...to};
    final others = <String>[];
    Future<void> round(List<String> to) => Future.wait([
      for (final a in to)
        () async {
          final ask = XprsPacket.of({
            't': 'request',
            'f': me,
            'd': a,
            'ts': xprsNowTs(),
            'q': 'have',
            'file': ref,
          });
          final id = xprsIdentifier(ask);
          final done = Completer<void>();
          await whenAskable(a);
          _waiting[id] = (p) {
            void name(String c) {
              final b = c.split('-').first.trim().toUpperCase();
              if (b.isNotEmpty && b != me && seen.add(b)) found(b, a);
            }

            if (p['s'] == 'have') name(p['f'] ?? '');
            if (_sized(p)) {
              xprsTryCallsigns(p['m']).forEach(name);
            } else {
              for (final t in xprsTryCallsigns(p['m'])) {
                final b = t.split('-').first.trim().toUpperCase();
                if (b.isNotEmpty && asked.add(b)) others.add(b);
              }
            }
            if (!done.isCompleted) done.complete();
          };
          await send(ask.encode());
          await done.future.timeout(within, onTimeout: () {});
          _waiting.remove(id);
        }()
    ]);
    await round(to);
    if (seen.isEmpty && others.isNotEmpty) await round(others.take(asks).toList());
  }

  /// How long an archive may take to come into reach before it is asked
  /// anyway.
  static Duration askableWithin = const Duration(seconds: 40);

  /// Now, or as soon as the address of [archive] and a way to it are known. A
  /// program that was just started knows neither for some seconds: a question
  /// put then went nowhere, and the first torrent somebody looked for took two
  /// minutes to be found (2026-12-29).
  static Future<void> _whenAskable(String archive) async {
    final rns = RnsService.instance;
    if (!rns.isUp || rns.reachableByCallsign(archive)) return;
    final there = Completer<void>();
    void look() => unawaited(rns.awaitReachable(archive, askableWithin).then((ok) {
          if (ok && !there.isCompleted) there.complete();
        }, onError: (_) {}));
    final sub = rns.peerLearned.where((c) => c.toUpperCase() == archive).listen((_) => look());
    look();
    await there.future.timeout(askableWithin, onTimeout: () {});
    await sub.cancel();
  }

  /// The names in this answer are holders of the file, not archives to ask.
  static bool _sized(XprsPacket p) => (int.tryParse(p['size'] ?? '') ?? 0) > 0;

  /// Whether [archive] knows of [ref] (the ref of a file or of a torrent's
  /// list): it has it, or says how large it is, as it does with a holder.
  /// Names alone are other archives, and it knows nothing. Null when it did
  /// not answer.
  Future<bool?> known(String archive, String ref) async {
    if (!_listening) {
      _listening = true;
      XprsIngest.resultListeners.add(_onResult);
    }
    final me = self().split('-').first.toUpperCase();
    if (me.isEmpty) return null;
    final ask = XprsPacket.of({
      't': 'request',
      'f': me,
      'd': archive.split('-').first.trim().toUpperCase(),
      'ts': xprsNowTs(),
      'q': 'have',
      'file': ref,
    });
    final id = xprsIdentifier(ask);
    final done = Completer<bool?>();
    _waiting[id] = (p) {
      if (done.isCompleted) return;
      done.complete(p['s'] == 'have' || _sized(p));
    };
    await send(ask.encode());
    try {
      return await done.future.timeout(within, onTimeout: () => null);
    } finally {
      _waiting.remove(id);
    }
  }

  void _onResult(XprsPacket p) => _waiting[p['r'] ?? '']?.call(p);

  /// [call]'s Reticulum identity: held, or stated by it and handed over by
  /// the archive that named it.
  static Future<RnsIdentity?> _reach(String call, String namedBy) async {
    final rns = RnsService.instance;
    const files = ['files'];
    final now = await rns.reachIdentity(call, aspects: files);
    if (now != null) return now;
    await XprsFetch.instance.requestKeys(call,
        reason: 'holder of a torrent file',
        first: [if (namedBy.isNotEmpty) namedBy]);
    return rns.reachIdentity(call, aspects: files);
  }

  /// What it costs to ask [call], from what it last said of itself
  /// (13.0.4): 2 on mobile data or a capped plan, 1 on a battery with no
  /// grid behind it, 0 otherwise (or when it never said).
  static int tierOfStation(String call) {
    if (xprsArchiverMetered(call)) return 2;
    final a = XprsArchive.instance;
    if (!a.ready) return 0;
    final o = a.query(from: call, types: const ['observation'], limit: 1);
    final p =
        o.isEmpty ? null : XprsPacket.parse(o.first['wire'] as String? ?? '');
    return (p?['source'] ?? '').trim().toLowerCase() == 'battery' ? 1 : 0;
  }
}
