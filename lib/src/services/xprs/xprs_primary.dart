// The primary directory (XPRS.md 6.4.2): hub1.xprs.dev, the platform's own
// server. Who holds a callsign is what hub1 says, before any other archive
// and before what a station heard itself. It is named by its KEY, never by
// its DNS name: what it says counts only when it is signed by this key (its
// directory announcement), and its listing is taken by the digest that
// announcement names.

import 'dart:typed_data';

import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart';

/// hub1's station key (`X3N5K5`, n5).
const String kXprsPrimaryNpub =
    'npub1n5k53fd3csvu9gsj75yk9p6ccxhk2kdhasqj5am4na30gfhwp8ysn5669j';

/// The callsign that key derives.
const String kXprsPrimaryCallsign = 'X3N5K5';

/// Where hub1 answers over HTTPS, for a device that has no Reticulum yet
/// (a profile being made).
const String kXprsPrimaryHost = 'hub1.xprs.dev';

Uint8List? _primaryPub;
String _npub = kXprsPrimaryNpub, _call = kXprsPrimaryCallsign;

/// The canonical index this network goes by: hub1, unless the station was told
/// another ([xprsSetPrimary]).
String get xprsPrimaryNpub => _npub;
String get xprsPrimaryCallsign => _call;

/// A network of its own (a club with no way out, a test) has a canonical index
/// of its own, named by its key like hub1 is. Called once, before the core
/// starts. False, and nothing changed, when [npub] is no key.
bool xprsSetPrimary(String npub) {
  try {
    final hex = NostrCrypto.decodeNpub(npub.trim());
    final call = 'X3${NostrCrypto.deriveCallsign(hex, length: 4)}';
    _primaryPub = Uint8List.fromList(HEX.decode(hex));
    _npub = npub.trim();
    _call = call;
    return true;
  } catch (_) {
    return false;
  }
}

/// The canonical index's 32-byte x-only key, decoded once.
Uint8List xprsPrimaryPub() => _primaryPub ??=
    Uint8List.fromList(HEX.decode(NostrCrypto.decodeNpub(_npub)));

/// Whether [callsign] (any suffix) is the canonical index.
bool xprsIsPrimary(String callsign) =>
    NostrCrypto.bareCallsign(callsign.trim().toUpperCase()) == _call;
