/*
 * xprs_origin -- where a gateway got the words it brought in (XPRS.md 9.11.5).
 *
 * A gateway is the author of a packet it did not write, so it says how the
 * words reached it, in fields of the packet and once for all networks:
 *
 *   znet:  the other network, a word: `aprs`. Private (`z`), as `zmid:` is. Left
 *          out where the callsign already says it (3.2: MT, MC, TG, an e-mail
 *          address);
 *   link:  the bearer it was heard on, from the list of 15.6.1: `vhf`, `lora`;
 *   freq:  the frequency, on a radio: `144.800MHz`;
 *   zsim:  it was heard on a simulated radio, and stays on this station
 *          ([xprsStaysHere]).
 *
 * They travel with the packet: the archive keeps them, every station that
 * passes it on hands them over, and whoever turns it into a third format, or
 * answers in the first, knows what it is dealing with. `via:` beside them
 * names the station that heard it.
 *
 * This is the one place they are read. A wapp is handed the verdict
 * (WappDelivery.carriedFields) and draws it; it never looks at the fields.
 *
 * Pure.
 */
import 'xprs_packet.dart';
import 'xprs_presence.dart' show xprsNetworkOf;
import 'xprs_vocab.dart' show kXprsBearers, xprsNowTs;

class XprsOrigin {
  const XprsOrigin({this.network = '', this.link = '', this.freq = '', this.simulated = false});

  /// Said by a person or a station of ours: nothing brought it in.
  static const none = XprsOrigin();

  /// `aprs`, `meshtastic`, `telegram`...; empty for none.
  final String network;
  final String link, freq;

  /// Heard on a simulated radio.
  final bool simulated;

  bool get isForeign => network.isNotEmpty;

  /// What people call the network.
  String get name => xprsNetworkName(network);

  /// Does the network know who speaks on it? Telegram, an e-mail server and a
  /// mesh with keys do, and their word is worth a mark beside the message. On
  /// APRS anybody can say any callsign, and so on a channel nobody guards: a
  /// network this build does not know is taken for one of those.
  bool get vouches =>
      const {'telegram', 'email', 'lxmf', 'meshtastic', 'meshcore'}.contains(network);

  static final RegExp _word = RegExp(r'^[a-z0-9-]{1,16}$');
  static final RegExp _freq = RegExp(r'^\d{1,5}(\.\d{1,6})?(kHz|MHz|GHz)$');

  /// Read off [p]. A signed packet is its author's own: whatever such fields
  /// it carries say nothing about a gateway, because a gateway never signs
  /// the words of another network. A word or a frequency that is not one is
  /// left out, not guessed at.
  static XprsOrigin of(XprsPacket p) {
    if (p.has('sig') || (p['via'] ?? '').isEmpty) return none;
    final said = (p['znet'] ?? '').trim();
    final network = _word.hasMatch(said) ? said : xprsNetworkOf(p['f'] ?? '') ?? '';
    if (network.isEmpty) return none;
    final link = (p['link'] ?? '').trim(), freq = (p['freq'] ?? '').trim();
    return XprsOrigin(
      network: network,
      link: kXprsBearers.contains(link) ? link : '',
      freq: _freq.hasMatch(freq) ? freq : '',
      simulated: xprsStaysHere(p),
    );
  }

  /// The fields a gateway writes, for a packet from [network] heard on [link]
  /// at [hz].
  static Map<String, String> fields({required String network, required String link, int hz = 0, bool simulated = false}) => {
        'link': link,
        if (hz > 0) 'freq': xprsFreq(hz),
        'znet': network,
        if (simulated) 'zsim': '1',
      };
}

/// Words a simulated radio brought in are for whoever is trying it out here:
/// they are not served, shown or handed on to anybody else. Never true for a
/// signed packet, which its author said in earnest.
bool xprsStaysHere(XprsPacket p) => p.has('zsim') && !p.has('sig');

/// The words of [from], of another network, as the packet a gateway writes for
/// them (9.11.5): unsigned, dated to the minute, named by what that network
/// calls the message, so that two gateways write one packet.
XprsPacket xprsCarriedMessage(
        {required String from,
        required String words,
        required String id,
        required int atMs,
        required String station,
        required Map<String, String> origin,
        String to = '',
        String scope = 'regional'}) =>
    XprsPacket.of({
      't': 'message',
      'f': from,
      if (to.isNotEmpty) 'd': to,
      'ts': xprsNowTs(atMs - atMs % 60000),
      'scope': scope,
      ...origin,
      'zmid': id,
      'm': words,
      'via': station,
    });

/// A frequency as XPRS.md 14 writes one: megahertz with three decimals, and
/// more only where the channel has them. One way, so that two stations on one
/// channel write one packet.
String xprsFreq(int hz) {
  var s = (hz / 1e6).toStringAsFixed(6);
  while (s.endsWith('0') && s.length - s.indexOf('.') > 4) {
    s = s.substring(0, s.length - 1);
  }
  return '${s}MHz';
}

/// What people call the network [id]. One nobody here knows is shown as it is
/// written, in capitals: a new gateway needs no change here to be readable.
String xprsNetworkName(String id) =>
    const {
      '': '',
      'aprs': 'APRS',
      'meshtastic': 'Meshtastic',
      'meshcore': 'MeshCore',
      'telegram': 'Telegram',
      'lxmf': 'LXMF',
      'email': 'E-mail',
    }[id] ??
    id.toUpperCase();
