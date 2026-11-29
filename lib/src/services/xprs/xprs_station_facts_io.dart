/// Addresses and disk, read from the machine (xprs_station_facts.dart).
library;

import 'dart:io';

import 'xprs_station_api.dart';

/// Every address this machine has, one `ip=<kind>/<iface>/<address>/<prefix>`
/// each, interfaces nobody connects to left out (xprsNetKind). A cell
/// interface on 100.64/10 adds `nat=cgnat`: nothing outside reaches it.
Future<List<String>> xprsNetAddressItems() async {
  final out = <String>[];
  var cgnat = false;
  try {
    final nics = await NetworkInterface.list(
        includeLoopback: false, includeLinkLocal: true);
    for (final nic in nics) {
      final kind = xprsNetKind(nic.name);
      if (kind == null) continue;
      for (final a in nic.addresses) {
        var addr = a.address;
        final pct = addr.indexOf('%'); // fe80::1%wlan0: the scope is the iface
        if (pct > 0) addr = addr.substring(0, pct);
        final v4 = a.type == InternetAddressType.IPv4;
        out.add(xprsZdItem('ip', [kind, nic.name, addr, await _prefix(nic.name, addr, v4)]));
        if (kind == 'cell' && v4 && xprsIsCgnat(addr)) cgnat = true;
      }
    }
  } catch (_) {}
  if (cgnat) out.add(xprsZdItem('nat', ['cgnat']));
  return out;
}

/// The prefix length of [addr] on [iface]: dart:io does not say, Linux's
/// `ip` does. A guess (24, 64) where it cannot be read.
Future<int> _prefix(String iface, String addr, bool v4) async {
  final guess = v4 ? 24 : 64;
  if (!Platform.isLinux && !Platform.isAndroid) return guess;
  try {
    final r = await Process.run('ip', ['-o', v4 ? '-4' : '-6', 'addr', 'show', 'dev', iface])
        .timeout(const Duration(seconds: 2));
    for (final m in RegExp(r'inet6? ([0-9a-fA-F:.]+)/(\d+)').allMatches('${r.stdout}')) {
      if (m.group(1) == addr) return int.parse(m.group(2)!);
    }
  } catch (_) {}
  return guess;
}

/// `vol=<name>/<total>/<free>` for the filesystem holding [path], from
/// `df` (a server, a desktop and Android's toybox all have it). Empty when
/// it cannot be read.
Future<List<String>> xprsVolumeItems(String name, String path) async {
  try {
    final r = await Process.run('df', ['-k', '-P', path])
        .timeout(const Duration(seconds: 3));
    final lines = '${r.stdout}'.trim().split('\n');
    if (lines.length < 2) return const [];
    final f = lines.last.trim().split(RegExp(r'\s+'));
    if (f.length < 4) return const [];
    final total = int.tryParse(f[1]), free = int.tryParse(f[3]);
    if (total == null || free == null) return const [];
    return [xprsZdItem('vol', [name, total * 1024, free * 1024])];
  } catch (_) {
    return const [];
  }
}

/// `wifi=<ssid>` for the network a Linux machine joined (`iwgetid`, else
/// NetworkManager). Empty elsewhere or when it is on none.
Future<List<String>> xprsWifiItems() async {
  if (!Platform.isLinux) return const [];
  Future<String> run(String cmd, List<String> args) async {
    try {
      final r = await Process.run(cmd, args).timeout(const Duration(seconds: 2));
      return r.exitCode == 0 ? '${r.stdout}'.trim() : '';
    } catch (_) {
      return '';
    }
  }

  var ssid = await run('iwgetid', ['-r']);
  if (ssid.isEmpty) {
    for (final l in (await run('nmcli', ['-t', '-f', 'active,ssid', 'dev', 'wifi'])).split('\n')) {
      if (l.startsWith('yes:')) {
        ssid = l.substring(4);
        break;
      }
    }
  }
  return ssid.isEmpty ? const [] : [xprsZdItem('wifi', [ssid])];
}
