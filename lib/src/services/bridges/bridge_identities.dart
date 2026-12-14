/*
 * bridge_identities — this device's own identity on each network XPRS
 * bridges to (app/docs/plan-bridges.md 1).
 *
 * The model is Meshtastic's: an install makes its own private key and keeps
 * it. Here an identity is made on this device, kept in the profile's store
 * on this device, and never handed to anything else: not a bridge, not a
 * station, not any LoRa equipment. Nothing here exports a private key; the
 * public half and the names are all a screen or the admin API ever sees.
 *
 * The names follow the firmware bridges exactly (firmware docs/lora.md 8
 * and 9: `nick CALLSIGN`, the callsign always in it, cut to each network's
 * length), so what the page shows is what the other network will show.
 */

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart' as c;

String _hex(List<int> b) =>
    [for (final x in b) x.toRadixString(16).padLeft(2, '0')].join();

Uint8List? _unhex(String s) {
  final t = s.trim();
  if (t.length.isOdd || !RegExp(r'^[0-9a-fA-F]*$').hasMatch(t)) return null;
  return Uint8List.fromList([
    for (var i = 0; i < t.length; i += 2) int.parse(t.substring(i, i + 2), radix: 16),
  ]);
}

/// The networks with a page under Bridges, in the order the page lists them.
abstract final class BridgeNetwork {
  static const String meshtastic = 'meshtastic';
  static const String meshcore = 'meshcore';
  static const String lxmf = 'lxmf';
  static const List<String> all = [meshtastic, meshcore, lxmf];
}

/// A Meshtastic node of this device: a node number and an X25519 key pair,
/// as a Meshtastic install makes for itself.
class MeshtasticIdentity {
  MeshtasticIdentity({
    required this.nodeNum,
    required this.privateKey,
    required this.publicKey,
    required this.madeMs,
    this.imported = false,
  });

  final int nodeNum;
  final Uint8List privateKey;
  final Uint8List publicKey;
  final int madeMs;

  /// Brought in from an identity the person already used, rather than made
  /// here.
  final bool imported;

  /// As XPRS writes a Meshtastic node (XPRS.md 3.2): `MT` + eight digits.
  String get id => 'MT${nodeNum.toRadixString(16).padLeft(8, '0').toUpperCase()}';

  /// As a Meshtastic app shows it.
  String get bang => '!${nodeNum.toRadixString(16).padLeft(8, '0')}';

  /// The public key as a Meshtastic app shows it (base64).
  String get publicKeyBase64 => base64.encode(publicKey);

  Map<String, dynamic> toStored() => {
        'node': nodeNum,
        'priv': _hex(privateKey),
        'pub': _hex(publicKey),
        'made': madeMs,
        if (imported) 'imported': true,
      };

  static MeshtasticIdentity? fromStored(Object? j) {
    if (j is! Map) return null;
    final node = j['node'];
    final priv = _unhex('${j['priv'] ?? ''}');
    final pub = _unhex('${j['pub'] ?? ''}');
    if (node is! int || priv == null || pub == null) return null;
    if (priv.length != 32 || pub.length != 32) return null;
    return MeshtasticIdentity(
      nodeNum: node,
      privateKey: priv,
      publicKey: pub,
      madeMs: j['made'] is int ? j['made'] as int : 0,
      imported: j['imported'] == true,
    );
  }
}

/// A MeshCore node of this device: an Ed25519 key pair; its address is the
/// key itself.
class MeshcoreIdentity {
  MeshcoreIdentity({
    required this.seed,
    required this.publicKey,
    required this.madeMs,
  });

  /// The Ed25519 private seed (32 bytes).
  final Uint8List seed;
  final Uint8List publicKey;
  final int madeMs;

  /// As XPRS writes a MeshCore node (XPRS.md 3.2): `MC` + the first four
  /// bytes of the key.
  String get id => 'MC${_hex(publicKey.sublist(0, 4)).toUpperCase()}';

  /// The public key as MeshCore shows it (hex).
  String get publicKeyHex => _hex(publicKey);

  Map<String, dynamic> toStored() => {
        'seed': _hex(seed),
        'pub': _hex(publicKey),
        'made': madeMs,
      };

  static MeshcoreIdentity? fromStored(Object? j) {
    if (j is! Map) return null;
    final seed = _unhex('${j['seed'] ?? ''}');
    final pub = _unhex('${j['pub'] ?? ''}');
    if (seed == null || pub == null || seed.length != 32 || pub.length != 32) {
      return null;
    }
    return MeshcoreIdentity(
      seed: seed,
      publicKey: pub,
      madeMs: j['made'] is int ? j['made'] as int : 0,
    );
  }
}

/// Making and reading identities. Pure: no store, no profile.
abstract final class BridgeIdentities {
  static final Random _secure = Random.secure();

  static Uint8List _random(int n, Random r) =>
      Uint8List.fromList([for (var i = 0; i < n; i++) r.nextInt(256)]);

  /// Whether [n] can be a node number: Meshtastic keeps 0 to 3 and the
  /// broadcast address for itself.
  static bool validNodeNum(int n) => n > 3 && n < 0xFFFFFFFF;

  /// A new Meshtastic node: a random node number and a fresh X25519 key.
  static Future<MeshtasticIdentity> newMeshtastic(
      {Random? random, required int nowMs}) async {
    final r = random ?? _secure;
    var node = 0;
    while (!validNodeNum(node)) {
      node = (r.nextInt(0x10000) << 16) | r.nextInt(0x10000);
    }
    final kp = await c.X25519().newKeyPairFromSeed(_random(32, r));
    return MeshtasticIdentity(
      nodeNum: node,
      privateKey: Uint8List.fromList(await kp.extractPrivateKeyBytes()),
      publicKey: Uint8List.fromList((await kp.extractPublicKey()).bytes),
      madeMs: nowMs,
    );
  }

  /// A new MeshCore node: a fresh Ed25519 key.
  static Future<MeshcoreIdentity> newMeshcore(
      {Random? random, required int nowMs}) async {
    final seed = _random(32, random ?? _secure);
    final kp = await c.Ed25519().newKeyPairFromSeed(seed);
    return MeshcoreIdentity(
      seed: seed,
      publicKey: Uint8List.fromList((await kp.extractPublicKey()).bytes),
      madeMs: nowMs,
    );
  }

  /// A Meshtastic node number as a person types it: `!a1b2c3d4`,
  /// `MTA1B2C3D4`, eight hex digits, or the decimal number a Meshtastic app
  /// shows. Null when it is none of these or not a usable number.
  static int? parseNodeNum(String typed) {
    var t = typed.trim();
    int? n;
    if (t.startsWith('!')) {
      n = int.tryParse(t.substring(1), radix: 16);
    } else if (t.toUpperCase().startsWith('MT') && t.length == 10) {
      n = int.tryParse(t.substring(2), radix: 16);
    } else if (RegExp(r'^[0-9a-fA-F]{8}$').hasMatch(t) &&
        RegExp(r'[a-fA-F]').hasMatch(t)) {
      n = int.tryParse(t, radix: 16);
    } else {
      n = int.tryParse(t);
    }
    return n != null && validNodeNum(n) ? n : null;
  }

  /// An identity the person already uses on Meshtastic, brought INTO this
  /// device: its node number and its private key as a Meshtastic app shows
  /// it (base64, 32 bytes). Returns the identity, or the reason it cannot
  /// be one.
  static Future<(MeshtasticIdentity?, String?)> importMeshtastic(
      String node, String privateKey,
      {required int nowMs}) async {
    final n = parseNodeNum(node);
    if (n == null) return (null, 'not a Meshtastic node number');
    Uint8List priv;
    try {
      priv = base64.decode(privateKey.trim().replaceAll(' ', ''));
    } catch (_) {
      return (null, 'the private key is not base64');
    }
    if (priv.length != 32) return (null, 'the private key is not 32 bytes');
    final kp = await c.X25519().newKeyPairFromSeed(priv);
    return (
      MeshtasticIdentity(
        nodeNum: n,
        privateKey: Uint8List.fromList(await kp.extractPrivateKeyBytes()),
        publicKey: Uint8List.fromList((await kp.extractPublicKey()).bytes),
        madeMs: nowMs,
        imported: true,
      ),
      null,
    );
  }
}

/// The name each network shows for this device, from the XPRS profile or a
/// name the person chose, with the callsign always in it: it is the address
/// and the mark a bridge recognises (firmware docs/lora.md 8, "Identities").
abstract final class BridgeNames {
  /// Meshtastic's long name holds 39 bytes (`MT_LONG_NAME_MAX` 40 with the
  /// NUL), its short name 4 characters.
  static const int meshtasticLongMax = 39;
  static const int meshtasticShortMax = 4;

  /// The firmware bridge writes a MeshCore name as at most 19 characters of
  /// nick, a space and the callsign, in 31 bytes.
  static const int meshcoreNickMax = 19;
  static const int meshcoreMax = 31;

  static const int lxmfMax = 64;

  /// The callsign without an SSID suffix (`CT1ABC-9` is `CT1ABC`).
  static String bare(String call) {
    final c = call.trim().toUpperCase();
    final dash = c.indexOf('-');
    return dash > 0 ? c.substring(0, dash) : c;
  }

  /// [text] cut to [maxBytes] of UTF-8 without splitting a character.
  static String cutBytes(String text, int maxBytes) {
    if (utf8.encode(text).length <= maxBytes) return text;
    final out = StringBuffer();
    var used = 0;
    for (final r in text.runes) {
      final ch = String.fromCharCode(r);
      final n = utf8.encode(ch).length;
      if (used + n > maxBytes) break;
      out.write(ch);
      used += n;
    }
    return out.toString();
  }

  /// `nick CALLSIGN` in [maxBytes], the nick cut first; the callsign alone
  /// when there is no nick or no room for one.
  static String _nickCall(String nick, String call, int maxBytes,
      {int? nickMax}) {
    var n = nick.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (nickMax != null && n.length > nickMax) n = n.substring(0, nickMax).trim();
    if (n.isEmpty) return cutBytes(call, maxBytes);
    final room = maxBytes - utf8.encode(call).length - 1;
    if (room <= 0) return cutBytes(call, maxBytes);
    n = cutBytes(n, room).trim();
    return n.isEmpty ? call : '$n $call';
  }

  /// The words the name is made of: the chosen [custom] one when set, the
  /// profile's [nick] otherwise. A chosen name that already ends with the
  /// callsign keeps it once.
  static String _words(String nick, String call, String? custom) {
    final cu = (custom ?? '').trim();
    if (cu.isEmpty) return nick;
    final parts = cu.split(RegExp(r'\s+'));
    if (parts.length > 1 && parts.last.toUpperCase() == call) {
      return parts.sublist(0, parts.length - 1).join(' ');
    }
    if (parts.length == 1 && parts.first.toUpperCase() == call) return '';
    return cu;
  }

  static String meshtasticLong(String nick, String callsign, {String? custom}) {
    final call = bare(callsign);
    return _nickCall(_words(nick, call, custom), call, meshtasticLongMax);
  }

  static String meshtasticShort(String callsign) {
    final call = bare(callsign);
    return call.length <= meshtasticShortMax
        ? call
        : call.substring(call.length - meshtasticShortMax);
  }

  static String meshcore(String nick, String callsign, {String? custom}) {
    final call = bare(callsign);
    return _nickCall(_words(nick, call, custom), call, meshcoreMax,
        nickMax: meshcoreNickMax);
  }

  static String lxmf(String nick, String callsign, {String? custom}) {
    final call = bare(callsign);
    return _nickCall(_words(nick, call, custom), call, lxmfMax);
  }
}
