/*
 * StationRoomKeep -- the public rooms of this station, kept by the archives of
 * the people they belong to (XPRS.md 10.10.1, 12.3).
 *
 * A person is an identity: they are never what a room depends on. Their
 * archives, however many they declared, each keep a copy; any one of them
 * serves the room and takes what is said there, and they bring each other up
 * to date (XprsGroupMirror). What this does is tell them which rooms there are:
 * the whole list, when it changed or an archive has not had it for a week. An
 * archive that is away is tried again, less and less often.
 *
 * Driven by the station's minute pass, and nothing is asked of anybody while
 * nothing is due: a phone without rooms does no work at all.
 */
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

import '../../platform/key_value_store.dart';
import '../log_service.dart';
import '../web_chat_api.dart';
import 'station_api.dart';

class StationRoomKeep {
  StationRoomKeep({
    required this.api,
    required this.holdersOf,
    required this.self,
    required this.visit,
    this.store,
    int Function()? nowMs,
  }) : nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  final WebChatApi api;

  /// The archives a person declared, best first.
  final List<String> Function(String person) holdersOf;

  /// This station's own callsign (`X3`).
  final String Function() self;

  /// A visit to [archive], proven as this station.
  final Future<StationVisit?> Function(String archive) visit;
  final KeyValueStore? store;
  final int Function() nowMs;

  static const Duration again = Duration(days: 7);
  static const Duration firstRetry = Duration(minutes: 5);
  static const Duration lastRetry = Duration(hours: 6);

  /// Lists handed over since start.
  int handed = 0;

  final Map<String, ({int at, int wait})> _away = {};
  bool _busy = false;

  static String _base(String c) => c.trim().toUpperCase().split('-').first;
  static String _key(String person, String archive) => 'rooms.kept.$person.$archive';

  Future<void> pass() async {
    final kv = store;
    if (_busy || kv == null) return;
    _busy = true;
    try {
      final me = _base(self()), now = nowMs();
      if (me.isEmpty) return;
      final people = {...api.roomPeople, ..._told()};
      for (final person in people) {
        final rooms = api.roomsToKeep(person);
        final body = jsonEncode(rooms);
        final digest = crypto.sha256.convert(utf8.encode(body)).toString().substring(0, 16);
        for (final a in {for (final h in holdersOf(person)) _base(h)}..remove(me)) {
          if (a.isEmpty) continue;
          final had = (kv.getString(_key(person, a)) ?? '').split(' ');
          final same = had.first == digest;
          // Nothing to say, and nothing was ever said.
          if (rooms.isEmpty && had.first.isEmpty) continue;
          final at = had.length > 1 ? int.tryParse(had[1]) ?? 0 : 0;
          if (same && (rooms.isEmpty || now - at < again.inMilliseconds)) continue;
          final away = _away['$person|$a'];
          if (away != null && now - away.at < away.wait) continue;
          final ok = await _tell(person, a, rooms);
          if (ok) {
            _away.remove('$person|$a');
            handed++;
            await kv.setString(_key(person, a), '$digest $now');
            await _note(person);
          } else {
            final wait = (away?.wait ?? firstRetry.inMilliseconds ~/ 2) * 2;
            _away['$person|$a'] = (
              at: now,
              wait: wait > lastRetry.inMilliseconds ? lastRetry.inMilliseconds : wait
            );
          }
        }
      }
    } finally {
      _busy = false;
    }
  }

  /// The people whose rooms were handed over, for the day their last room is
  /// closed.
  static const String _toldKey = 'rooms.kept.people';
  Set<String> _told() =>
      {for (final p in (store?.getString(_toldKey) ?? '').split(',')) if (p.isNotEmpty) p};
  Future<void> _note(String person) async {
    final t = _told();
    if (t.add(person)) await store?.setString(_toldKey, t.join(','));
  }

  Future<bool> _tell(String person, String archive, List<Map<String, dynamic>> rooms) async {
    try {
      final v = await visit(archive);
      final s = await v?.session();
      if (v == null || s == null) return false;
      final r = await v.call(
          'POST',
          '/api/rooms',
          const {},
          Uint8List.fromList(utf8.encode(jsonEncode({
            'action': 'keep', 'person': person, 'owner': _base(self()), 'rooms': rooms, 'session': s,
          }))));
      if (r == null) return false;
      LogService.instance.add('rooms: $archive keeps ${rooms.length} of $person (${r.status})');
      return r.ok;
    } catch (e) {
      LogService.instance.add('rooms: $archive: ${e.runtimeType}');
      return false;
    }
  }
}
