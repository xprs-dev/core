/*
 * What each network is like, as far as the others have to know (XPRS.md
 * 9.11.5). The one list: whatever differs between networks is a line of it and
 * is asked of every network, so nothing else compares one by name.
 *
 * Pure.
 */

const String kXprsNetwork = 'xprs';

class XprsNetworkRules {
  const XprsNetworkRules(this.id,
      {String name = '',
      this.licensed = false,
      this.provesWriter = false,
      this.private = false,
      this.namesAuthor = true,
      this.readsRoom = false,
      this.offAir = false,
      this.oneWay = false,
      this.longest = 0,
      this.hourly = 0,
      this.hourlyEach = 0,
      this.maxAge = const Duration(minutes: 30)})
      : _name = name;

  /// The word of `znet:`, and of `idtype:` where people state accounts of it.
  final String id;
  final String _name;

  /// What people call it. One nobody here knows is shown as it is written, in
  /// capitals: a new gateway needs no change here to be readable.
  String get name => _name.isEmpty ? id.toUpperCase() : _name;

  /// Heard on spectrum where only an issued callsign may speak, and in clear.
  final bool licensed;

  /// It knows who writes on it, by a signature or by an account. On the others
  /// anybody can say any name.
  final bool provesWriter;

  /// Everything there is between two people (a letter). Its words go where the
  /// person sends them, and never into a room of another network.
  final bool private;

  /// A message there can be of somebody who is elsewhere. Where it cannot, this
  /// station says it and writes the author into the words.
  final bool namesAuthor;

  /// The boards say the Regional room there themselves, so what is said in it
  /// on XPRS is there already.
  final bool readsRoom;

  /// Reached through an account only: nothing for it goes on the air.
  final bool offAir;

  /// It only speaks: who is heard there has no way to receive an answer.
  final bool oneWay;

  /// The longest message in characters; 0 for no limit worth naming.
  final int longest;

  /// Messages this station says there in an hour, in all and for one writer; 0
  /// for no limit.
  final int hourly, hourlyEach;

  /// Older words are not news there.
  final Duration maxAge;

  /// Somebody heard there is somebody this station can reach: the network is
  /// on the air around it, and a gateway that heard them says words back.
  /// Not a network reached through an account alone, nor one where every word
  /// is a letter between two people: those are shown, and never added to how
  /// many are in reach (xprs_activity.dart).
  bool get inReach => !offAir && !private;
}

const Map<String, XprsNetworkRules> kXprsNetworks = {
  kXprsNetwork: XprsNetworkRules(kXprsNetwork, name: 'XPRS', provesWriter: true),
  // Five messages of 67 characters; a shared channel, so little of it.
  'aprs': XprsNetworkRules('aprs', name: 'APRS', licensed: true, longest: 335, hourly: 60, hourlyEach: 20),
  // One slow channel for a whole valley: less still.
  'meshtastic': XprsNetworkRules('meshtastic',
      name: 'Meshtastic', provesWriter: true, namesAuthor: false, readsRoom: true, longest: 200, hourly: 20, hourlyEach: 6),
  'meshcore': XprsNetworkRules('meshcore',
      name: 'MeshCore', provesWriter: true, namesAuthor: false, readsRoom: true, longest: 200, hourly: 20, hourlyEach: 6),
  'telegram': XprsNetworkRules('telegram', name: 'Telegram', provesWriter: true, offAir: true),
  'lxmf': XprsNetworkRules('lxmf', name: 'LXMF', provesWriter: true, private: true, offAir: true),
  'email': XprsNetworkRules('email', name: 'E-mail', provesWriter: true, private: true),
  'pager': XprsNetworkRules('pager', name: 'Pager', offAir: true, oneWay: true),
};

/// The rules of [id]; of a network this build does not know, those of one where
/// nobody is known for certain.
XprsNetworkRules xprsNetworkRules(String id) => kXprsNetworks[id] ?? XprsNetworkRules(id);
