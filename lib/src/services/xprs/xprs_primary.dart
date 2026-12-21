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

/// hub1's 32-byte x-only key, decoded once.
Uint8List xprsPrimaryPub() => _primaryPub ??=
    Uint8List.fromList(HEX.decode(NostrCrypto.decodeNpub(kXprsPrimaryNpub)));

/// Whether [callsign] (any suffix) is hub1.
bool xprsIsPrimary(String callsign) =>
    NostrCrypto.bareCallsign(callsign.trim().toUpperCase()) ==
    kXprsPrimaryCallsign;
