/*
 * XPRS as a network of the router (xprs_router.dart): what comes into it is the
 * unsigned packet of a gateway (XPRS.md 9.11.5), through the one receive door,
 * like any other packet.
 */
import 'dart:convert';
import 'dart:typed_data';

import '../../profile/device_identity.dart';
import '../people/xprs_index.dart' show XprsWho;
import '../receive/packet_gateway.dart';
import '../xprs/xprs_origin.dart';
import '../xprs/xprs_presence.dart' show xprsNetworkOf;
import 'xprs_router.dart';

class XprsAsNetwork extends XprsNetwork {
  XprsAsNetwork({String Function()? station, this.deliver}) : station = station ?? (() => DeviceIdentity.instance.callsign);
  final String Function() station;

  /// The door; a test puts its own.
  final void Function(String wire, String network)? deliver;

  @override
  XprsNetworkRules get rules => xprsNetworkRules(kXprsNetwork);

  @override
  String refuses(XprsWho who, String as, String to) => station().isEmpty ? 'This station has no name yet' : '';

  @override
  bool say(XprsCrossing c) {
    final w = c.words;
    final p = xprsCarriedMessage(
        from: c.as,
        to: c.to,
        words: w.text,
        id: w.id,
        atMs: w.atMs,
        station: station(),
        origin: {
          if (w.link.isNotEmpty) 'link': w.link,
          if (w.hz > 0) 'freq': xprsFreq(w.hz),
          // Said only where the name does not say it (3.2).
          if (xprsNetworkOf(c.as) != w.network) 'znet': w.network,
          if (w.simulated) 'zsim': '1',
        });
    if (!p.fits) return false;
    final out = deliver;
    if (out != null) {
      out(p.encode(), w.network);
    } else {
      PacketGateway.instance.receive(Uint8List.fromList(utf8.encode(p.encode())),
          bearer: w.link.isEmpty ? w.network : w.link, lane: RxLane.datagram);
    }
    return true;
  }
}
