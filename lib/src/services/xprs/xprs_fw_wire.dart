/// The words of a firmware transfer as the nRF52 receiver speaks them
/// (`firmware/common/xprs_nrf52/update.cpp`, `firmware/docs/update-carriers.md`
/// section 2.1): the owner-signed `cmd:update` that opens a session, the
/// unsigned `cmd:zfw` chunks that fill it, `cmd:zfwsig` with the publisher's
/// approval, `cmd:zfwq` asking what is still missing, and the carrier's
/// `cmd:zcarry` (section 2.2). Pure: no I/O, so the sender, the carrier
/// client and their tests share one spelling.
///
/// All of these are owner z-commands outside XPRS.md (11.8 names the
/// session; the chunk words are the firmware's), the same rule every admin
/// command follows.
library;

import 'dart:typed_data';

import 'package:reticulum/reticulum.dart' show XprsCrypto;

import 'xprs_packet.dart';

/// Bytes a `cmd:zfw` chunk carries: 160 base85 characters.
const int xfwChunk = 128;

/// The image as the receiver counts it: padded with 0xFF to a word (it
/// writes words and hashes the first `size` bytes).
Uint8List xfwPadded(Uint8List image) {
  final pad = (4 - image.length % 4) % 4;
  if (pad == 0) return image;
  final out = Uint8List(image.length + pad)..setAll(0, image);
  out.fillRange(image.length, out.length, 0xFF);
  return out;
}

/// How many chunks the receiver expects for an image of [size] bytes
/// (`nchunks = (size + 127) / 128`).
int xfwChunkCount(int size) => (size + xfwChunk - 1) ~/ xfwChunk;

/// Chunk [n] of [padded] (from [xfwPadded]), as its base85 text.
String xfwChunkText(Uint8List padded, int n) {
  final off = n * xfwChunk;
  final end = off + xfwChunk > padded.length ? padded.length : off + xfwChunk;
  return XprsCrypto.b85encode(Uint8List.sublistView(padded, off, end));
}

// `relay:A,B` (XPRS.md 9.2.2) is a route: the stations a packet passes
// through, in order, each relaying it when it is the next one named. Empty
// for a station in reach, which leaves the key out.

/// One chunk wire. Unsigned on purpose: the session the owner's signed
/// `cmd:update` opened is what admits it, and 60 characters of signature
/// on each of a thousand packets would be the transfer twice over.
String xfwChunkWire(String owner, String target, Uint8List padded, int n,
        {String relay = ''}) =>
    XprsPacket.of({
      't': 'command',
      'f': owner,
      'd': target,
      'relay': relay,
      'cmd': 'zfw',
      'n': '$n',
      'm': xfwChunkText(padded, n),
    }).encode();

String xfwSigWire(String owner, String target, String approval85, {String relay = ''}) =>
    XprsPacket.of({
      't': 'command',
      'f': owner,
      'd': target,
      'relay': relay,
      'cmd': 'zfwsig',
      'm': approval85,
    }).encode();

/// [ts] makes each round its own identifier: relays pass one identifier
/// once (a minute on the bearer, half an hour on LoRa), so a second
/// identical question down a route would never arrive.
String xfwQueryWire(String owner, String target, {String relay = '', String ts = ''}) =>
    XprsPacket.of({
      't': 'command',
      'f': owner,
      'd': target,
      'ts': ts,
      'relay': relay,
      'cmd': 'zfwq',
    }).encode();

/// The command that opens the session, before signing. [shaHex] is the
/// digest as 64 hex digits, or as 40 base85 characters where the packet
/// must leave room for a route's via: (firmware from the route update on
/// reads both, by length).
String xfwUpdateWire(String owner, String target, String ts,
        {required String version, required int size, required String shaHex, String relay = ''}) =>
    XprsPacket.of({
      't': 'command',
      'f': owner,
      'd': target,
      'ts': ts,
      'relay': relay,
      'cmd': 'update',
      'ver': version,
      'size': '$size',
      'sha': shaHex,
    }).encode();

/// What the owner asks a carrier (section 2.2), before signing. [updateId]
/// is the section 5 identifier of the target's signed `cmd:update` that
/// follows on the same lane.
///
/// [approval85] is the publisher's `xprsfw1` approval of the image
/// (`docs/firmware.json` `members[].approval`), copied by the phone as
/// `apv:`: the carrier verifies it with its pinned key before it airs a
/// byte, and the target checks it again before it installs.
String xfwCarryWire(String owner, String carrier, String ts,
        {required String target,
        required String updateId,
        required String approval85,
        String bearer = 'lora',
        String src = 'folder'}) =>
    XprsPacket.of({
      't': 'command',
      'f': owner,
      'd': carrier,
      'ts': ts,
      'cmd': 'zcarry',
      'to': target,
      'r': updateId,
      'bearer': bearer,
      'src': src,
      'apv': approval85,
    }).encode();

/// Ask a carrier to stop and forget its transfer to [target].
String xfwCarryStopWire(String owner, String carrier, String ts, String target) =>
    XprsPacket.of({
      't': 'command',
      'f': owner,
      'd': carrier,
      'ts': ts,
      'cmd': 'zcarry',
      'to': target,
      'stop': '1',
    }).encode();

/// The channel lease for a target that knows it (section 2.3), before signing.
String xfwChanWire(String owner, String target, String ts, String untilTs,
        {String relay = ''}) =>
    XprsPacket.of({
      't': 'command',
      'f': owner,
      'd': target,
      'ts': ts,
      'relay': relay,
      'cmd': 'zchan',
      'lora': 'xprs',
      'until': untilTs,
    }).encode();

/// The line the publisher's approval signs (11.8).
String xfwApprovalLine(String board, String version, int size, String shaHex) =>
    'xprsfw1 $board $version $size $shaHex';

/// The missing chunk indexes a 206 names: `3,7,20-41`. Unparseable parts
/// are skipped; indexes outside [0, count) are dropped.
List<int> xfwParseMissing(String m, {int? count}) {
  final out = <int>[];
  for (final raw in m.split(',')) {
    final part = raw.trim();
    if (part.isEmpty) continue;
    final dash = part.indexOf('-');
    if (dash > 0) {
      final lo = int.tryParse(part.substring(0, dash));
      final hi = int.tryParse(part.substring(dash + 1));
      if (lo == null || hi == null || hi < lo) continue;
      for (var i = lo; i <= hi; i++) {
        out.add(i);
      }
    } else {
      final i = int.tryParse(part);
      if (i != null) out.add(i);
    }
  }
  if (count == null) return out;
  return [
    for (final i in out)
      if (i >= 0 && i < count) i
  ];
}

/// A `t:result`'s code and words, or null when [p] is not one.
({int code, String m, String r})? xfwResult(XprsPacket p) {
  if (p.type != 'result') return null;
  final code = int.tryParse(p['code'] ?? '');
  if (code == null) return null;
  return (code: code, m: (p['m'] ?? '').trim(), r: (p['r'] ?? '').trim());
}

/// A carrier's 206 progress line (section 2.2):
/// `<done>/<total> blocks, missing <n>, air <s>/<budget>s this hour, end ~<hh:mm>`.
({int done, int total, int missing, int air, int budget, String end})?
    xfwCarryProgress(String m) {
  final re = RegExp(r'(\d+)/(\d+) blocks(?:, missing (\d+))?'
      r'(?:, air (\d+)/(\d+)s this hour)?(?:, end ~(\S+))?');
  final x = re.firstMatch(m);
  if (x == null) return null;
  return (
    done: int.parse(x[1]!),
    total: int.parse(x[2]!),
    missing: int.tryParse(x[3] ?? '') ?? 0,
    air: int.tryParse(x[4] ?? '') ?? 0,
    budget: int.tryParse(x[5] ?? '') ?? 0,
    end: x[6] ?? '',
  );
}

/// `2026-12-05_09:38:40`, the XPRS timestamp of [t] in UTC.
String xfwTs(DateTime t) {
  final u = t.toUtc();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${u.year.toString().padLeft(4, '0')}-${two(u.month)}-${two(u.day)}_'
      '${two(u.hour)}:${two(u.minute)}:${two(u.second)}';
}

String xfwHex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
