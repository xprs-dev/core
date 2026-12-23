/*
 * XprsNewIdentity -- makes a key whose callsign nobody else holds, and enters
 * it in the directory (XPRS.md 6.4.2). One component for everything that makes
 * an identity: the welcome page of the app, a newcomer at the SSH door.
 *
 * A callsign is four characters of a key, so two keys in a million share one.
 * [make] asks the directory about each key it draws, the leases this station
 * holds first and then hub1, and draws again while the callsign is taken. A
 * callsign it gave out stays reserved here until it is [claim]ed or
 * [reserveFor] has passed, so two people at once never get the same.
 */
import 'dart:convert';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart';

import '../../profile/device_identity.dart';
import '../receive/packet_gateway.dart';
import '../xprs/xprs_callsign_free.dart';
import '../xprs/xprs_primary.dart';
import '../xprs/xprs_publisher.dart';
import 'xprs_people.dart';

/// A key and the callsign it derives. [verdict] is what the directory said
/// of it: `unknown` when it could not be asked, `taken` when every draw was.
class XprsIdentityKeys {
  const XprsIdentityKeys(
      {required this.callsign,
      required this.npub,
      required this.nsec,
      this.verdict = XprsCallsignVerdict.unknown});
  final String callsign, npub, nsec;
  final XprsCallsignVerdict verdict;

  /// A fresh key, nobody asked.
  factory XprsIdentityKeys.draw(
      {int length = NostrCrypto.kDefaultCallsignLength}) {
    final k = NostrKeyGenerator.generateKeyPair(callsignLength: length);
    return XprsIdentityKeys(callsign: k.callsign, npub: k.npub, nsec: k.nsec);
  }

  XprsIdentityKeys _with(XprsCallsignVerdict v) => XprsIdentityKeys(
      callsign: callsign, npub: npub, nsec: nsec, verdict: v);
}

class XprsNewIdentity {
  XprsNewIdentity({
    Future<XprsCallsignVerdict> Function(String callsign, String npub)? check,
    XprsIdentityKeys Function()? draw,
    int Function()? nowMs,
    Future<void> Function(String wire)? enter,
  })  : _check = check ?? directory,
        _draw = draw ?? XprsIdentityKeys.draw,
        _nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch),
        _enter = enter ?? _intoDirectory;

  static final XprsNewIdentity instance = XprsNewIdentity();

  /// The first key and five more; a taken one is one in a million.
  static const int draws = 6;
  static const Duration reserveFor = Duration(minutes: 30);

  final Future<XprsCallsignVerdict> Function(String callsign, String npub)
      _check;
  final XprsIdentityKeys Function() _draw;
  final int Function() _nowMs;
  final Future<void> Function(String wire) _enter;

  // Given out and not claimed yet: callsign -> (key, until).
  final Map<String, (String, int)> _reserved = {};

  /// What the directory says of [callsign] for [npub]: the leases held here,
  /// and then hub1, unless this is hub1.
  static Future<XprsCallsignVerdict> directory(
      String callsign, String npub) async {
    final l = XprsPeople.instance.leaseOf(callsign);
    if (l != null &&
        l.holder != npub &&
        DateTime.now().millisecondsSinceEpoch - l.lastMs <
            XprsPeople.leaseFor.inMilliseconds) {
      return XprsCallsignVerdict.taken;
    }
    return xprsIsPrimary(DeviceIdentity.instance.callsign)
        ? XprsCallsignVerdict.free
        : XprsCallsignFree.check(callsign, npub);
  }

  /// An identity whose callsign is free, starting with [first] when given (a
  /// preview already on screen). After [draws] taken ones the last is returned
  /// with that verdict, for the caller to say so.
  Future<XprsIdentityKeys> make({XprsIdentityKeys? first}) async {
    var k = first ?? _draw();
    for (var i = 1;; i++) {
      final v = _reservedForOther(k)
          ? XprsCallsignVerdict.taken
          : await _check(k.callsign, k.npub);
      if (v != XprsCallsignVerdict.taken) {
        _reserved[k.callsign] =
            (k.npub, _nowMs() + reserveFor.inMilliseconds);
        return k._with(v);
      }
      if (i >= draws) return k._with(v);
      k = _draw();
    }
  }

  bool _reservedForOther(XprsIdentityKeys k) {
    final now = _nowMs();
    _reserved.removeWhere((_, r) => r.$2 <= now);
    final r = _reserved[k.callsign];
    return r != null && r.$1 != k.npub;
  }

  /// Enter [k] in the directory: its signed `t:identity`, taken by this
  /// station like any other and passed on. The key itself goes nowhere.
  Future<void> claim(XprsIdentityKeys k) async {
    final wire = XprsPublisher.instance.identityWire(k.callsign, k.npub,
        key: BigInt.parse(NostrCrypto.decodeNsec(k.nsec), radix: 16));
    if (wire == null) return;
    await _enter(wire);
    _reserved.remove(k.callsign);
  }

  static Future<void> _intoDirectory(String wire) async {
    PacketGateway.instance.receive(
        Uint8List.fromList(utf8.encode(wire)),
        bearer: 'lan',
        lane: RxLane.datagram);
    await XprsPublisher.instance.publishWire(wire, verbatim: true);
  }
}
