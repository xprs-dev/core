/// Which kind of interface an announce arrived on, from the transport's own
/// `via` label.
///
/// ONE rule, two consumers: the Reticulum graph colours a node by it, and the
/// Chat wapp decides "is this device in the room with me" by it. They used to
/// answer that question through different code in different layers, which is
/// how a device ended up drawn on the graph and missing from the nearby list.
/// Anything that needs to know what a `via` means asks here.
///
/// Kinds: `ble`, `lan`, `lora`, `radio`, `internet`, or `''` when the label is
/// empty and the caller has no relayer to fall back on.
library;

/// The interface labels the transport writes: `lan`, `ble`/`ble5`,
/// `wfd:<ip>:<port>`, `tcp:<host>:<port>`, `tcps#<n>:<ip>:<port>`,
/// `lanhub#<n>:<ip>:<port>`, `udp`, and
/// (forward-looking) `lora*`, `radio`/`aprs`/`kiss`.
String rnsIfaceKind(String via) {
  // Asked for every announce and every datagram, more than once each, and
  // a node has a handful of interface labels: the answer is kept.
  final had = _kindMemo[via];
  if (had != null) return had;
  final kind = _ifaceKind(via);
  if (_kindMemo.length >= 64) _kindMemo.remove(_kindMemo.keys.first);
  return _kindMemo[via] = kind;
}

final Map<String, String> _kindMemo = {};

String _ifaceKind(String via) {
  final v = via.trim().toLowerCase();
  if (v.isEmpty) return '';
  if (v.startsWith('ble')) return 'ble';
  // A client of this station's own hub. On a home network that is a neighbour;
  // a hub open to the world has its clients there, and their address says so.
  // From this very machine it is the web gateway, whose visitors are anywhere.
  if (v.startsWith('lanhub#')) {
    return _isPrivateHost(v) && !v.contains(':127.') && !v.contains(':[::1]')
        ? 'lan'
        : 'internet';
  }
  if (v.startsWith('lan') || v.startsWith('wfd') || v.startsWith('wifi')) {
    return 'lan';
  }
  if (v.startsWith('lora')) return 'lora';
  if (v.startsWith('radio') || v.startsWith('aprs') || v.startsWith('kiss') ||
      v.startsWith('vhf') || v.startsWith('uhf') || v.startsWith('hf') ||
      v.startsWith('cb') || v.startsWith('pmr')) {
    return 'radio';
  }
  // A TCP link is usually a bootstrap hub out on the internet — but two devices
  // on one LAN, where one runs the TCP server, see each other as
  // `tcps#3:192.168.1.42:51234` / `tcp:192.168.1.7:4965`. That is as local as
  // it gets, and calling it "internet" would hide a neighbour standing next to
  // you (and paint it the wrong colour on the graph).
  if (v.startsWith('tcp') || v.startsWith('udp')) {
    return _isPrivateHost(v) ? 'lan' : 'internet';
  }
  return 'internet';
}

/// True when [kind] is a way of reaching someone WITHOUT the internet.
/// The definition of "nearby": not who is on the mesh, but who is in the room.
bool rnsIfaceIsLocal(String kind) =>
    kind == 'lan' || kind == 'ble' || kind == 'lora' || kind == 'radio';

/// Did something that arrived on [via] after [wireHops] forwards (0: sent by
/// the neighbour itself) come from nearby?
///
/// The interface alone does not say. A Reticulum node on the home network
/// that also has an uplink forwards the whole internet onto the LAN, and a
/// station twenty-three hops away then arrives "on the LAN" (seen on the
/// phone, 2026-11-22: far stations listed as Local, messages from outside
/// people marked LAN). On an IP network only the neighbour's own packets
/// are local. A radio carries only what radios relayed, so a relayed packet
/// there is still local.
bool rnsArrivedLocally(String via, int wireHops) {
  final kind = rnsIfaceKind(via);
  if (!rnsIfaceIsLocal(kind)) return false;
  if (wireHops <= 0) return true;
  return kind != 'lan' || via.trim().toLowerCase().startsWith('espnow');
}

/// True when a `tcp…`/`udp…` label carries an RFC1918 / link-local / loopback
/// address. Parsed out of the label rather than the socket, because the label
/// is all the observed registry keeps.
bool _isPrivateHost(String via) {
  // `tcp:host:port`, `tcps#7:host:port`, `udp:host:port` → take the host.
  final colon = via.indexOf(':');
  if (colon < 0) return false;
  var rest = via.substring(colon + 1);
  // IPv6 in brackets: `tcp:[fe80::1]:4242`.
  if (rest.startsWith('[')) {
    final end = rest.indexOf(']');
    if (end > 1) rest = rest.substring(1, end);
  } else {
    final last = rest.lastIndexOf(':');
    if (last > 0) rest = rest.substring(0, last);
  }
  final h = rest.trim();
  if (h.isEmpty) return false;
  if (h == 'localhost') return true;
  if (h.startsWith('10.') ||
      h.startsWith('192.168.') ||
      h.startsWith('127.') ||
      h.startsWith('169.254.')) {
    return true;
  }
  if (h.startsWith('172.')) {
    final second = int.tryParse(h.split('.').elementAtOrNull(1) ?? '');
    if (second != null && second >= 16 && second <= 31) return true;
  }
  // IPv6 link-local (fe80::/10) and unique-local (fc00::/7).
  if (h.startsWith('fe80:') || h.startsWith('fc') || h.startsWith('fd')) {
    return true;
  }
  return false;
}

/// The bearer name for a `via` label — the vocabulary the XPRS archive and the
/// wapps speak (`ble`, `lan`, `espnow`, `lora`, `wifi`, `vhf`, `uhf`, `hf`),
/// with `rns` for anything that genuinely crossed the internet.
///
/// [rnsIfaceKind] answers "is this local", which is one bit too coarse to put
/// in front of a person: a message that walked in over Bluetooth and one that
/// came off a hub in another country both used to be labelled "Reticulum",
/// because the Reticulum lane is where they were handed over — not where they
/// travelled. This says where they travelled.
String rnsIfaceBearer(String via, {int wireHops = 0}) {
  final v = via.trim().toLowerCase();
  if (v.isEmpty) return 'rns';
  // Forwarded onto our network from elsewhere: it crossed Reticulum.
  if (wireHops > 0 && !rnsArrivedLocally(v, wireHops)) return 'rns';
  // Bearers whose own name is the answer, before the coarse kinds below fold
  // them together (espnow/wifi are `lan`-kind, vhf/uhf/hf are `radio`-kind).
  for (final b in const ['espnow', 'wifi', 'vhf', 'uhf', 'hf']) {
    if (v.startsWith(b)) return b;
  }
  switch (rnsIfaceKind(v)) {
    case 'ble':
      return 'ble';
    case 'lan':
      return 'lan';
    case 'lora':
      return 'lora';
    case 'radio':
      return 'radio';
    default:
      return 'rns';
  }
}
