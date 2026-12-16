/*
 * How the internet reaches this station directly, whatever runs it (a server
 * on a mast, a phone on its owner's Wi-Fi): its own name under the names
 * keeper's zone (XPRS.md 13.0.3), the router asked to let the web and the
 * Reticulum ports in (UPnP), a real certificate for the names that answer on
 * port 443 (ACME HTTP-01), and the address put in the station's signed
 * decoration (`url:`, 6.3.2) and on its announcements (`dial:`, 13.0.2).
 *
 * A station without any of this is still public: it dials the hubs and is
 * reached through them (Reticulum, and browsers through a gateway). This is
 * the direct way in, when the network lets one exist. The ports the station
 * really listens on may differ from 80/443 (a phone cannot bind them); the
 * router maps the outside ports to them.
 */
import 'dart:async';

import '../../connections/internet/public_name/public_name.dart';
import '../log_service.dart';
import '../names/names_client_io.dart';
import '../names/names_keeper.dart';
import '../preferences_service.dart';
import '../web_chat_api.dart';
import '../xprs/xprs_publisher.dart';
import '../xprs/xprs_sig.dart';
import 'station_web_server_io.dart';

class StationReach {
  StationReach({
    required this.api,
    required this.web,
    required this.newServer,
    required this.dir,
    required this.callsign,
    required this.npub,
    this.httpPort = 80,
    this.httpsPort = 443,
    this.address = '::',
    this.rnsPort = 4242,
    this.upnp = true,
    this.staging = false,
    this.email,
    this.namesKeeper = defaultKeeper,
    this.keeper,
    this.alsoNames = const [],
  });

  /// The names keeper a station asks for its name, unless it is one.
  static const String defaultKeeper = 'https://names.xprs.dev';

  final WebChatApi api;
  final StationWebServer web;
  final StationWebServer Function() newServer;
  /// Where keys, the certificate and their state are kept.
  final String dir;
  final String Function() callsign;
  final String Function() npub;
  final int httpPort, httpsPort, rnsPort;
  final String address;
  final bool upnp, staging;
  final String? email;
  /// The keeper asked for this station's name ('' asks none).
  final String namesKeeper;
  /// This station keeps the names itself (the one keeper of the zone).
  final NamesKeeper? keeper;
  /// Further names the operator pointed at this station (a hub's own name,
  /// such as hub1.xprs.dev): tested from outside and put on the certificate
  /// like the station's own name, after it, so the station's published
  /// address stays its own name. A name that does not reach this station is
  /// left out, as any other.
  final List<String> alsoNames;

  PublicName? _pn;
  bool? _rnsOpen;
  DateTime? _portAskedAt;

  /// The public IPv4 this station's router shows the internet, once known.
  String? get publicIPv4 => _pn?.publicIPv4;

  /// A device behind the same router comes back as its public IPv4 when it
  /// opens the public name (hairpin NAT): it is on this station's network.
  bool isOwnPublic(String peer) {
    final v4 = publicIPv4;
    return v4 != null && peer.replaceFirst('::ffff:', '') == v4;
  }

  bool get running => _pn != null;

  /// Where the internet reaches this station's web page now (https:// or
  /// http:// by name), empty until a test from outside succeeded.
  List<String> get urls => _pn?.urls ?? const [];

  Future<void> start() async {
    if (_pn != null) return;
    final pn = _pn = PublicName(
      options: PublicNameOptions(
        dir: dir,
        httpPort: httpPort,
        // The Reticulum node (XPRS.md 13.4) is asked for with the web ports.
        extraPorts: [rnsPort],
        httpsPort: httpsPort,
        address: address,
        upnp: upnp,
        staging: staging,
        email: email,
      ),
      http: web,
      newServer: newServer,
      log: LogService.instance.add,
      // The address goes in the station's signed decoration (XPRS.md 6.3.2
      // url:), so apps find the web chat by callsign. https:// whenever the
      // internet reaches port 443, http:// only when it reaches just 80.
      onUrl: XprsPublisher.instance.setPublicUrl,
    );
    // The page's Station view: where the internet reaches this web chat and
    // which names still wait for the router.
    api.addresses = () {
      final d = PreferencesService.instanceSync?.xprsDial ?? '';
      return WebAddresses(
        urls: pn.urls,
        pending: pn.pending,
        rnsPort: rnsPort,
        rnsOpen: _rnsOpen,
        dial: d.isEmpty ? null : d,
      );
    };
    // While the port is not reachable, ask again every half hour, so a
    // router rule made today is noticed today, not at next week's claim.
    pn.askNamesAgain = () =>
        _rnsOpen != true &&
        _portAskedAt != null &&
        DateTime.now().difference(_portAskedAt!) > const Duration(minutes: 30);
    // Its own name: from the keeper it is, or from the keeper it asks.
    final k = keeper;
    if (k != null) {
      pn.extraNames = ({v4, v6}) async {
        final names = await k.keepOwn(v4: v4, v6: v6);
        _setDial(names, k.ownPortOpen);
        return withAlsoNames(names, alsoNames);
      };
    } else if (namesKeeper.isNotEmpty) {
      final client = NamesClient(
        NamesClientOptions(
          keeper: namesKeeper,
          callsign: callsign,
          npub: npub,
          sign: (p) {
            final d = xprsProfileScalar();
            return d == null ? null : xprsSign(p, d);
          },
        ),
        log: LogService.instance.add,
      );
      pn.extraNames = ({v4, v6}) async {
        final names = await client.claim(v4: v4, v6: v6);
        _setDial(names, client.portOpen);
        return withAlsoNames(names, alsoNames);
      };
    } else if (alsoNames.isNotEmpty) {
      pn.extraNames = ({v4, v6}) async => withAlsoNames(const [], alsoNames);
    }
    await pn.start();
  }

  /// The station's own names, then [also] (lower case, each once). Own
  /// names come first: the first reachable one is the published address.
  static List<String> withAlsoNames(List<String> own, List<String> also) {
    final out = [...own];
    for (final n in also) {
      final l = n.trim().toLowerCase();
      if (l.isNotEmpty && !out.contains(l)) out.add(l);
    }
    return out;
  }

  /// The Reticulum node is dialable when the keeper reached it from
  /// outside: then its name goes out as `dial:` (13.0.2) on the station's
  /// announcements, and comes off again when the port closes.
  void _setDial(List<String> names, bool? open) {
    _rnsOpen = open;
    _portAskedAt = DateTime.now();
    final prefs = PreferencesService.instanceSync;
    if (prefs == null || open == null) return;
    final port = rnsPort == NamesKeeper.rnsPort ? '' : ':$rnsPort';
    final dial = open && names.isNotEmpty ? '${names.first}$port' : '';
    if (prefs.xprsDial != dial) {
      prefs.xprsDial = dial;
      LogService.instance.add(dial.isEmpty
          ? 'station: not reachable on tcp $rnsPort from outside; no dial: announced'
          : 'station: Reticulum node reachable at $dial (announced as dial:)');
    }
  }

  Future<void> stop() async {
    final pn = _pn;
    _pn = null;
    api.addresses = null;
    await pn?.stop();
  }
}
