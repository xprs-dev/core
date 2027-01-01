/*
 * XprsTriplicate for this station: the archive as its store, the station
 * interface of the other archives as its line, and the records that arrive.
 */
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart' show NostrCrypto;

import '../../profile/device_identity.dart';
import '../people/xprs_person_archives.dart';
import '../power_state.dart';
import '../preferences_service.dart';
import '../receive/packet_gateway.dart';
import '../reticulum/rns_service.dart';
import '../station/station_api.dart';
import '../station/station_host.dart';
import '../station/station_visits.dart';
import 'xprs_archive.dart';
import 'xprs_id.dart';
import 'xprs_packet.dart';
import 'xprs_publisher.dart';
import 'xprs_self.dart';
import 'xprs_sig.dart';
import 'xprs_triplicate.dart';
import 'xprs_vocab.dart';

/// The archive of this station as [XprsTriplicate] sees it.
class XprsArchiveTriplicate implements XprsTriplicateStore {
  const XprsArchiveTriplicate();
  XprsArchive get _a => XprsArchive.instance;

  static String base(String c) => NostrCrypto.bareCallsign(c).trim().toUpperCase();

  bool _me(String c) =>
      c == base(_a.archiverName) || (DeviceIdentity.instance.ready && DeviceIdentity.instance.isDevice(c));

  @override
  Set<String> sharedWith(String holder) => _a.sharedWith(holder);

  @override
  Future<void> ready() => _a.coHeldReady();
  @override
  List<String> partners() => _a.partners();

  @override
  List<String> holdersOf(String person) => !_a.coHeldPeople.contains(base(person))
      ? const []
      : {
          for (final h in _a.holdersFor(person))
            if (base(h) case final c when c.isNotEmpty && !_me(c)) c
        }.toList();

  @override
  Future<List<(String, int)>> held(String person, {required int sinceMs, required int untilMs}) =>
      _a.copiesOf(person, sinceMs: sinceMs, untilMs: untilMs);

  @override
  List<String> wires(String person, List<String> ids) {
    final who = base(person);
    final out = <String>[];
    for (final id in ids) {
      final w = _a.wireById(id) ?? _a.pendingWire(id);
      final p = w == null ? null : XprsPacket.parse(w);
      if (p == null || !XprsArchive.isCopied(p)) continue;
      if (base(p['f'] ?? '') != who && base(p['d'] ?? '') != who) continue;
      out.add(w!);
    }
    return out;
  }

  @override
  List<String> lacking(List<String> ids) => [
        for (final id in ids)
          if (_a.wireById(id) == null && _a.pendingWire(id) == null) id
      ];

  @override
  Future<int> take(String person, List<String> wires) async {
    final who = base(person);
    // The person sits at this device: their mail goes through the door every
    // message comes in by, so that it is shown and answered for.
    if (XprsSelf.instance.isMine(who)) {
      var n = 0;
      for (final w in wires) {
        final p = XprsPacket.parse(w);
        if (p == null || !XprsArchive.isCopied(p)) continue;
        if (base(p['f'] ?? '') != who && base(p['d'] ?? '') != who) continue;
        if (lacking([xprsIdentifier(p)]).isEmpty) continue;
        n++;
        PacketGateway.instance.receiveInternet('', Uint8List.fromList(utf8.encode(w)));
      }
      return n;
    }
    final n = XprsPersonArchives.keep([
      for (final w in wires) {'wire': w}
    ], of: who, only: XprsArchive.isCopied).$2;
    await _a.flushNow();
    return n;
  }
}

/// Starts it for this station.
void startTriplicate() {
  final t = XprsTriplicate.instance = XprsTriplicate(
    const XprsArchiveTriplicate(),
    _call,
    byPacket: (a, w) => XprsPublisher.instance.handTo(a, w),
  )..works = () => PowerState.instance.worksForOthers;
  t.import(PreferencesService.instanceSync?.xprsCopiesState ?? '');
  StationHost.copies = (who, query, body) => t.answer(who, query, body);
}

/// A record was filed here. [bearer] and `via:` say who has it already.
void triplicateOffer(XprsPacket p) {
  final t = XprsTriplicate.instance;
  if (t == null || !XprsArchive.copyKinds.contains(p.type)) return;
  final f = XprsArchiveTriplicate.base(p['f'] ?? ''), d = XprsArchiveTriplicate.base(p['d'] ?? '');
  final shared = XprsArchive.instance.coHeldPeople;
  final people = [if (shared.contains(f)) f, if (d.isNotEmpty && d != f && shared.contains(d)) d];
  if (people.isEmpty || !XprsArchive.isCopied(p)) return;
  t.fresh(xprsIdentifier(p), people, knownBy: xprsVia(p));
}

int _savedAt = 0;

/// The minute sweep. Nothing over mobile data or on battery: the packets of
/// 12.9.9 go on, and the comparison finds the rest on the charger.
void triplicateSweep() {
  final t = XprsTriplicate.instance;
  final rns = RnsService.instance;
  if (t == null || !XprsArchive.instance.ready || !rns.isUp || rns.onMeteredNetwork) return;
  if (!PowerState.instance.worksForOthers) return;
  final n = t.compared;
  unawaited(t.sweep().then((_) {
    if (t.compared == n || t.compared == _savedAt) return;
    _savedAt = t.compared;
    PreferencesService.instanceSync?.xprsCopiesState = t.export();
  }));
}

/// This archive as a visitor of another: its own name and key.
StationVisitor? _archiveVisitor() {
  final dev = DeviceIdentity.instance;
  if (!dev.ready) return StationVisits.instance.visitor();
  final key = dev.scalar;
  return key == null
      ? null
      : StationVisitor(
          call: dev.callsign,
          identityWire: XprsPublisher.instance.deviceIdentityWire,
          sign: (w) {
            final p = XprsPacket.parse(w);
            return p == null ? null : xprsSign(p, key).encode();
          },
          signAway: (w) async {
            final p = XprsPacket.parse(w);
            return p == null ? null : (await xprsSignAway(p, key)).encode();
          });
}

/// The visit to an archive as this one, kept while its link is.
final Map<String, (StationVisit base, StationVisit mine)> _visits = {};
final Map<String, int> _introducedAt = {};

Future<Map<String, dynamic>?> _call(
        String partner, Map<String, String> query, Map<String, Object?>? body) =>
    askAsArchive(partner, '/api/xprs/copies',
        query: query, body: body, refused: (v) => _introduce(partner, v));

/// One call to [path] at the archive [partner], over a direct link and as this
/// archive: its key is proven to the other side ([StationVisit.session]). A
/// body makes it a POST. Null when it was not reached or did not say yes.
Future<Map<String, dynamic>?> askAsArchive(String partner, String path,
    {Map<String, String> query = const {},
    Map<String, Object?>? body,
    Future<void> Function(StationVisit v)? refused}) async {
  final base = await StationVisits.instance.to(partner);
  if (base == null) {
    _visits.remove(partner);
    return null;
  }
  var v = _visits[partner];
  if (v == null || !identical(v.$1, base)) {
    final me = _archiveVisitor();
    if (me == null) return null;
    if (_visits.length >= 64) _visits.remove(_visits.keys.first);
    v = _visits[partner] = (base, base.as(me));
  }
  final s = await v.$2.session();
  if (s == null) return null;
  final r = body == null
      ? await v.$2.call('GET', path, {...query, 'session': s})
      : await v.$2.call('POST', path, const {},
          Uint8List.fromList(utf8.encode(jsonEncode({...body, 'session': s}))));
  if (r != null && r.status == 403) await refused?.call(v.$2);
  return r == null || !r.ok ? null : r.json;
}

/// [partner] does not know that people named both of us: their declarations
/// have not reached it. They are left with it, at most once an hour.
Future<void> _introduce(String partner, StationVisit v) async {
  final now = DateTime.now().millisecondsSinceEpoch;
  if (now - (_introducedAt[partner] ?? 0) < 3600000) return;
  _introducedAt[partner] = now;
  for (final p in XprsArchive.instance.sharedWith(partner).take(40)) {
    final w = XprsArchive.instance.declarationOf(p);
    if (w == null) continue;
    final r = await v.call('POST', '/api/xprs/send', const {},
        Uint8List.fromList(utf8.encode(jsonEncode({'wire': w}))));
    if (r == null) return;
  }
}
