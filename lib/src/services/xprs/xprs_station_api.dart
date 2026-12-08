/// The owner's station API (firmware `docs/station-api.md`): what an owner
/// asks a phone, a desktop or a Linux server about itself beyond XPRS.md,
/// answered the way a board answers it.
///
/// Private words only (XPRS.md 11 leaves `cmd:` to the two stations, and
/// reserves every `z` key and word): the commands are `cmd:zcaps`,
/// `cmd:znet`, `cmd:zstore` and `cmd:zrestart`, and their data rides in one
/// key, `zd:`, both ways. Settings are XPRS.md 11.10's `cmd:set`, not here.
///
/// The gate is `cmd:zdiag`'s: an owner, signed, never carried, inside 300
/// seconds of this station's clock (a restart or a clear that sat in a
/// mailbox overnight is refused, not obeyed). What a station knows of
/// itself (its addresses, its disk) comes through hooks the host sets; the
/// class is pure apart from them, and signing and airing are the caller's.
library;

import 'dart:convert';

import '../../profile/device_identity.dart';
import 'xprs_device_admin.dart';
import 'xprs_id.dart';
import 'xprs_packet.dart';
import 'xprs_vocab.dart';

/// One `zd:` item's value, escaped: `%`, `,`, `/`, `=`, a space and any
/// byte outside printable ASCII become `%XX` (UTF-8), so a WiFi name with
/// spaces or accents survives a value that may hold none.
String xprsZdEsc(String s) {
  final b = StringBuffer();
  for (final c in utf8.encode(s)) {
    final keep = c > 0x20 &&
        c < 0x7f &&
        c != 0x25 && // %
        c != 0x2c && // ,
        c != 0x2f && // /
        c != 0x3d; // =
    if (keep) {
      b.writeCharCode(c);
    } else {
      b.write('%${c.toRadixString(16).toUpperCase().padLeft(2, '0')}');
    }
  }
  return b.toString();
}

/// One item: `name=part/part/...`, each part escaped.
String xprsZdItem(String name, List<Object> parts) =>
    '$name=${parts.map((p) => xprsZdEsc('$p')).join('/')}';

/// The items of a `zd:` value, in order, parts unescaped. A malformed item
/// is skipped, as is one a reader does not know (the caller's choice).
List<MapEntry<String, List<String>>> xprsZdParse(String? v) {
  if (v == null || v.isEmpty) return const [];
  final out = <MapEntry<String, List<String>>>[];
  for (final item in v.split(',')) {
    final eq = item.indexOf('=');
    if (eq <= 0) continue;
    out.add(MapEntry(item.substring(0, eq),
        [for (final p in item.substring(eq + 1).split('/')) _unesc(p)]));
  }
  return out;
}

String _unesc(String s) {
  if (!s.contains('%')) return s;
  final bytes = <int>[];
  for (var i = 0; i < s.length; i++) {
    final c = s.codeUnitAt(i);
    if (c == 0x25 && i + 2 < s.length) {
      final h = int.tryParse(s.substring(i + 1, i + 3), radix: 16);
      if (h != null) {
        bytes.add(h);
        i += 2;
        continue;
      }
    }
    bytes.add(c);
  }
  return utf8.decode(bytes, allowMalformed: true);
}

/// What the kind of an interface is, by its name on Android, Linux, macOS
/// or Windows, for `ip=<kind>/...` and for anything else that must tell a
/// WiFi from a tunnel (the app's `shareInterfaceRank`): `hotspot`, `wifi`,
/// `cable`, `usb`, `vpn`, `cell` or `other`. Null: one nobody connects to
/// (loopback, docker, bridges for virtual machines, Bluetooth).
String? xprsNetKind(String iface) {
  final n = iface.toLowerCase();
  bool any(List<String> p) => p.any(n.startsWith);
  if (n == 'lo' || n.startsWith('lo0') || n.contains('virtual') ||
      any(const ['docker', 'veth', 'br-', 'virbr', 'vmnet', 'vboxnet', 'lxc',
          'lxd', 'podman', 'cni', 'flannel', 'dummy', 'bridge', 'vethernet',
          'loopback', 'bluetooth', 'npcap', 'awdl', 'llw', 'anpi'])) {
    return null;
  }
  if (n.contains('vpn') ||
      any(const ['tailscale', 'wg', 'tun', 'tap', 'utun', 'zt', 'ppp', 'ipsec'])) {
    return 'vpn';
  }
  if (any(const ['rmnet', 'ccmni', 'v4-', 'clat', 'wwan', 'pdp', 'seth'])) {
    return 'cell';
  }
  if (any(const ['ap', 'swlan', 'softap', 'uap'])) return 'hotspot';
  if (any(const ['wl', 'wi-fi', 'wifi']) || n.contains('wireless')) return 'wifi';
  if (any(const ['eth', 'en', 'ethernet'])) return 'cable';
  if (any(const ['rndis', 'usb', 'ncm'])) return 'usb';
  return 'other';
}

/// Is [ipv4] in the carrier-grade NAT range (100.64/10)? Tailscale uses it
/// too, which is why the caller asks only of a cell interface.
bool xprsIsCgnat(String ipv4) {
  final p = ipv4.split('.');
  if (p.length != 4) return false;
  final a = int.tryParse(p[0]), b = int.tryParse(p[1]);
  return a == 100 && b != null && b >= 64 && b < 128;
}

class XprsStationApi {
  XprsStationApi._();
  static final XprsStationApi instance = XprsStationApi._();

  static const commands = {'zcaps', 'znet', 'zstore', 'zrestart'};

  /// Is [cmd] one of this API's commands?
  static bool handles(XprsPacket cmd) =>
      cmd.type == 'command' && commands.contains(cmd['cmd']);

  /// The API version this follows (docs/station-api.md).
  static const int version = 1;

  /// A command older or newer than this, by this station's clock, is
  /// refused (`cmd:zdiag`'s window).
  static const int windowMs = 300 * 1000;

  // ── what the host tells it ────────────────────────────────────────────

  /// `ip=` items: every address the machine has (xprsNetAddressItems).
  Future<List<String>> Function()? addresses;

  /// The rest of `cmd:znet` the host knows: `wifi=`, `ap=`, `port=`,
  /// `pub=`, `name=`, `nat=`.
  Future<List<String>> Function()? netExtras;

  /// `vol=` items: where it stores, total and free (xprsVolumeItems).
  Future<List<String>> Function()? volumes;

  /// The archive's split, `mine`/`followed`/`others`/`mail` -> [rows,
  /// bytes] (XprsArchive.shares).
  Map<String, List<int>> Function()? shares;

  /// The strangers' quota in bytes, and the files quota (0: hosts none).
  int Function()? limitBytes;
  int Function()? filesBytes;

  /// Set the strangers' quota, in MB.
  void Function(int mb)? setLimit;

  /// Delete other people's undirected messages (XprsArchive.clearStrangers).
  Future<void> Function()? clearOthers;

  /// Restart the station (a server exits for systemd to start it again).
  /// Null: it cannot (a phone or desktop answers `501`).
  void Function()? restart;

  int answered = 0, refused = 0;

  /// About how much one message costs on disk: the message and its place
  /// in the index (the Devices wapp's figure).
  static const int messageBytes = 400;

  // ── the command ───────────────────────────────────────────────────────

  /// Decide [cmd] and answer it: the unsigned `t:result` wires to air, in
  /// order (pages `206`, the last `200`; `202` first for an action that
  /// takes time). Empty: dropped without an answer (carried).
  Future<List<String>> onCommand(XprsPacket cmd,
      {required bool verified, required String bearer, int? nowMs}) async {
    final dev = DeviceIdentity.instance;
    final from = (cmd['f'] ?? '').trim().toUpperCase();
    if (!dev.ready || from.isEmpty || !handles(cmd)) return const [];
    // Relayed or not, alike (XPRS.md 11.4); the answer retraces the road.
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final ts = xprsNowTs(now);
    final head = <String, String?>{
      't': 'result',
      'f': dev.callsign,
      'd': from,
      'ts': ts,
      'r': xprsIdentifier(cmd),
      'relay': xprsVia(cmd).reversed.join(','),
    };
    String one(int code, [String m = '']) =>
        XprsPacket.of({...head, 'code': '$code', 'm': m}).encode();

    if (!verified || !XprsDeviceAdmin.instance.policy().isOwner(from)) {
      refused++;
      return [one(403, 'only an owner may ask this')];
    }
    final sent = xprsParseTs(cmd['ts']);
    if (sent == null || (now - sent).abs() > windowMs) {
      refused++;
      return [one(400, 'too old: send it again')];
    }
    answered++;
    final args = {for (final e in xprsZdParse(cmd['zd'])) e.key: e.value};
    switch (cmd['cmd']) {
      case 'zcaps':
        return pages(head, [
          for (final c in commands)
            if (c != 'zrestart' || restart != null) xprsZdItem('cmd', [c]),
          xprsZdItem('cmd', ['zdiag']),
          if (setLimit != null) xprsZdItem('store', ['limit']),
          if (clearOthers != null) xprsZdItem('store', ['clear']),
          xprsZdItem('api', [version]),
        ]);
      case 'znet':
        final items = [
          ...await (addresses?.call() ?? Future.value(const <String>[])),
          ...await (netExtras?.call() ?? Future.value(const <String>[])),
        ];
        if (!items.any((i) => i.startsWith('ip='))) {
          items.insert(0, xprsZdItem('none', [1]));
        }
        return pages(head, items);
      case 'zstore':
        final limit = args['limit']?.first;
        final clear = args['clear']?.first;
        if (limit != null) {
          // MB, decimals allowed (a board's whole store is under 1 MB); a
          // station that counts in whole MB takes the nearest, at least 1.
          final asked = double.tryParse(limit);
          if (asked == null || !asked.isFinite || asked <= 0 || setLimit == null) {
            return [one(400, 'the limit is in MB, more than 0')];
          }
          final mb = asked < 1 ? 1 : asked.round();
          final most = await _mostMb();
          if (most != null && mb > most) {
            return [one(400, 'at most $most MB')];
          }
          setLimit!(mb);
        }
        if (clear != null) {
          if (clear != 'others') return [one(400, 'only clear=others')];
          final c = clearOthers;
          if (c == null) return [one(501, 'this station cannot clear')];
          final taken = one(202);
          await c();
          return [taken, ...pages(head, await _storeItems())];
        }
        return pages(head, await _storeItems());
      case 'zrestart':
        final r = restart;
        if (r == null) {
          return [one(501, 'a phone or a desktop cannot restart itself')];
        }
        // Answered first: the caller airs this, then the restart comes.
        Future<void>.delayed(const Duration(seconds: 3), r);
        return [one(202)];
    }
    return const [];
  }

  /// The largest limit the disk can give: what other people's messages use
  /// now plus what is free where it stores.
  Future<int?> _mostMb() async {
    final vols = await (volumes?.call() ?? Future.value(const <String>[]));
    if (vols.isEmpty) return null;
    final v = xprsZdParse(vols.join(','));
    final free = int.tryParse(v.first.value.length > 2 ? v.first.value[2] : '');
    if (free == null) return null;
    final others = shares?.call()['others']?[1] ?? 0;
    return (free + others) ~/ (1024 * 1024);
  }

  Future<List<String>> _storeItems() async {
    final vols = await (volumes?.call() ?? Future.value(const <String>[]));
    final s = shares?.call() ?? const <String, List<int>>{};
    final limit = limitBytes?.call() ?? 0;
    final files = filesBytes?.call() ?? 0;
    int? free;
    if (vols.isNotEmpty) {
      final v = xprsZdParse(vols.first).first.value;
      if (v.length > 2) free = int.tryParse(v[2]);
    }
    final others = s['others']?[1] ?? 0;
    var room = limit > 0 ? limit - others : (free ?? 0);
    if (free != null && free < room) room = free;
    return [
      ...vols,
      if (limit > 0) xprsZdItem('limit', [limit]),
      if (files > 0) xprsZdItem('files', [files]),
      for (final k in const ['mine', 'followed', 'others', 'mail'])
        if (s[k] != null) xprsZdItem(k, [s[k]![0], s[k]![1]]),
      xprsZdItem('fit', [room < 0 ? 0 : room ~/ messageBytes]),
    ];
  }

  /// [items] as `t:result` pages that each fit a packet with its
  /// signature: whole items, `206` on all but the last, `200` on the last.
  static List<String> pages(Map<String, String?> head, List<String> items) {
    const room = XprsPacket.maxBytes - 65;
    final out = <String>[];
    var cur = <String>[];
    String wire(List<String> its, int code) => XprsPacket.of(
        {...head, 'code': '$code', 'zd': its.join(',')}).encode();
    for (final it in items) {
      final next = [...cur, it];
      if (cur.isNotEmpty && wire(next, 206).length > room) {
        out.add(wire(cur, 206));
        cur = [it];
      } else {
        cur = next;
      }
    }
    out.add(wire(cur, 200));
    return out;
  }

  /// Tests: forget the counts and every hook.
  void debugReset() {
    answered = refused = 0;
    addresses = netExtras = volumes = null;
    shares = null;
    limitBytes = filesBytes = null;
    setLimit = null;
    clearOthers = null;
    restart = null;
  }
}
