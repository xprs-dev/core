/*
 * XprsKeepFor -- a device that keeps somebody else's torrents whole, because
 * its owner allowed that person (XPRS.md 11.2, `cmd:put` for a collection;
 * app/docs/plan-three-archives.md 8).
 *
 * A torrent may weigh hundreds of gigabytes, and no archive is asked to take
 * that. The people who follow it host what fits. For a whole copy somewhere, a
 * person names a device, and its owner has said yes to them before:
 *
 *   the owner of the device   allows a callsign up to a size. Nothing is
 *                             allowed by default
 *   the person                asks the device to keep one torrent of theirs:
 *                             `cmd:put file:<its key as a reference>.zx size:
 *                             tag:collection`, signed
 *   the device                answers 202 and fetches it itself, from whoever
 *                             has it; 403 to anybody else, 429 with the room
 *                             left when it is too large; 200 once it is whole
 *   either of them            ends it: `size:0B`, or the owner on the screen
 *
 * Decides and counts; what keeps and what answers is injected.
 */
library;

import 'dart:async';
import 'dart:convert';

import '../xprs/xprs_files.dart' show xprsFileSha;
import '../xprs/xprs_folder.dart' show xprsBytesOf;
import '../xprs/xprs_packet.dart';
import '../xprs/xprs_vocab.dart';

typedef XprsKeepAnswer = ({int code, int? size, String? m});

class XprsKeepFor {
  XprsKeepFor();
  static XprsKeepFor instance = XprsKeepFor();

  /// callsign -> bytes its torrents may take here.
  final Map<String, int> _allowed = {};
  void Function(String line)? save;

  /// Bytes the torrents kept for a callsign take now, one left out.
  int Function(String call, String keyHex)? used;

  /// Follow the torrent of [keyHex] for [call] with every file, at most [room]
  /// bytes; and give it up.
  Future<void> Function(String call, String keyHex, int room)? keep;
  Future<void> Function(String call, String keyHex)? drop;

  /// Go and find the key of [call], which signs what they ask.
  void Function(String call)? wantKey;

  /// Whom each torrent is kept for now (key -> callsign).
  Map<String, String> Function()? kept;

  static String _b(String c) => c.split('-').first.trim().toUpperCase();

  Map<String, int> get allowed => Map.unmodifiable(_allowed);
  int roomOf(String call) => _allowed[_b(call)] ?? 0;

  /// The owner of this device allows [call] up to [bytes]; 0 takes it back.
  /// What is kept already stays until the owner says otherwise.
  void allow(String call, int bytes) {
    final c = _b(call);
    if (!RegExp(r'^[A-Z0-9/]{2,16}$').hasMatch(c)) return;
    bytes <= 0 ? _allowed.remove(c) : _allowed[c] = bytes;
    // They ask soon, and an ask nobody can check is refused.
    if (bytes > 0) wantKey?.call(c);
    save?.call(export());
  }

  String export() => jsonEncode(_allowed);
  void import(String line) {
    try {
      (jsonDecode(line) as Map).forEach((k, v) {
        if (v is int && v > 0) _allowed[_b('$k')] = v;
      });
    } catch (_) {}
  }

  /// Is [p] the ask to keep a collection, rather than to take a file?
  static bool isAbout(XprsPacket p) =>
      p['cmd'] == 'put' && (p['tag'] ?? '').split(',').contains('collection');

  /// torrent key -> the command that asked for it, answered 200 when whole.
  final Map<String, (String call, String cmdId)> _owed = {};
  final Map<String, int> _lastTs = {};

  /// The ask [p] of [from]; [verified]: its signature holds under their key.
  Future<XprsKeepAnswer> asked(XprsPacket p,
      {required String from, required bool verified, required String cmdId}) async {
    final call = _b(from);
    final key = xprsFileSha(p['file'] ?? '')?.toLowerCase();
    final said = (p['size'] ?? '').trim();
    final size = xprsBytesOf(said);
    if (key == null || (size == 0 && !RegExp(r'^0[A-Za-z]*$').hasMatch(said))) return (code: 400, size: null, m: 'file: and size:');
    if (!verified) return (code: 403, size: null, m: 'not signed');
    // An old command said again must not bring back what was ended since.
    final ts = xprsParseTs(p['ts']) ?? 0;
    final last = _lastTs['$call|$key'] ?? 0;
    if (ts <= last) return (code: 408, size: null, m: null);
    final mine = kept?.call()[key] == call;
    if (size == 0) {
      if (!mine) return (code: 404, size: null, m: null);
      _lastTs['$call|$key'] = ts;
      _owed.remove(key);
      await drop?.call(call, key);
      return (code: 200, size: null, m: null);
    }
    final room = roomOf(call);
    if (room <= 0) return (code: 403, size: null, m: null);
    if (!mine && kept?.call()[key] != null) return (code: 200, size: null, m: null);
    final left = room - (used?.call(call, key) ?? 0);
    if (size > left) return (code: 429, size: left < 0 ? 0 : left, m: 'too large');
    _lastTs['$call|$key'] = ts;
    if (_lastTs.length > 4096) _lastTs.remove(_lastTs.keys.first);
    _owed[key] = (call, cmdId);
    unawaited(keep?.call(call, key, left).catchError((_) {}));
    return (code: 202, size: null, m: null);
  }

  /// The torrent of [keyHex] is here whole: the command to answer, once.
  (String call, String cmdId)? whole(String keyHex) => _owed.remove(keyHex.toLowerCase());

  /// How the ask is written, unsigned: [keyHex] the torrent, [bytes] all of it
  /// (0 ends it).
  static XprsPacket ask(
          {required String from, required String device, required String keyRef, required int bytes, required String ts}) =>
      XprsPacket.of({
        't': 'command', 'f': from, 'd': device, 'ts': ts, 'cmd': 'put',
        'file': keyRef, 'size': bytes == 0 ? '0B' : '$bytes', 'tag': 'collection',
      });
}
