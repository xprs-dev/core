/*
 * LoginFile -- the locked key of a person as a file, so that they log in at a
 * station they never were at (app/docs/plan-ssh.md, "The password set in the
 * app").
 *
 * The file is an ordinary one: described by a signed `t:file tag:login`, kept
 * and handed on by archives, fetched by its hash. Anybody can have a copy, for
 * ever, so the password alone must not be what stands between a copy and the
 * key. There are two locks:
 *
 *   inside    the password (TerminalPasswords.lock: repeated, NIP-49)
 *   outside   one box for each station the person allows, that only the key
 *             of that station opens (ECDH of the two keys, AES-256-GCM)
 *
 * Whoever is not one of these stations cannot even begin to guess. The person
 * can open every box as well, which is how a station is added later without
 * asking for the password again. A file without boxes says: no password.
 *
 * Pure: bytes in, bytes out.
 */
import 'dart:convert';
import 'dart:typed_data';

import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart';

import '../../profile/key_derivation.dart';
import '../../profile/profile_crypto.dart';

class LoginFile {
  /// The `tag:` and `name:` of its description.
  static const String tag = 'login', name = 'login.json';

  /// A file larger than this is none of ours, and is not fetched.
  static const int maxBytes = 8192;
  static const int maxStations = 8;

  /// The work a sealed key may ask of the station that opens it: 2^16 is
  /// 64 MB. One that asks for more would be a way to exhaust a server.
  /// Less than 2^14 is no protection.
  static const int minLogN = 14, maxLogN = 16;

  static const String _kind = 'xprs-login';
  static const String _info = 'xprs-login-v1:';

  /// Whose key it is (npub).
  final String npub;

  /// By station callsign: its public key and the box made for it.
  final Map<String, ({String key, GcmBox box})> boxes;
  const LoginFile(this.npub, this.boxes);

  static Uint8List? _lock(BigInt mine, String otherHex, String personHex,
      String stationHex) {
    final Uint8List? shared;
    try {
      shared = XprsCrypto.ecdhShared(
          mine, Uint8List.fromList(HEX.decode(otherHex)));
    } catch (_) {
      return null;
    }
    if (shared == null) return null;
    return KeyDerivation.hkdfSha256(shared, Uint8List(0),
        Uint8List.fromList(utf8.encode('$_info$personHex:$stationHex')), 32);
  }

  static String _pubOf(BigInt scalar) =>
      NostrCrypto.derivePublicKey(scalar.toRadixString(16).padLeft(64, '0'));

  /// The file that lets [stations] (callsign to public key, hex) open
  /// [sealed], the key of the person ([scalar]) under their password.
  /// Multiplies curve points: off the main thread on a phone.
  static Uint8List compose(
      BigInt scalar, String sealed, Map<String, String> stations) {
    final me = _pubOf(scalar);
    return Uint8List.fromList(utf8.encode(jsonEncode({
      'kind': _kind,
      'v': 1,
      'key': NostrCrypto.encodeNpub(me),
      'for': [
        for (final s in stations.entries.take(maxStations))
          if (_lock(scalar, s.value, me, s.value) case final k?)
            {'to': s.key, 'key': s.value, 'box': _seal(sealed, k)},
      ],
    })));
  }

  static Map<String, dynamic> _seal(String text, Uint8List k) {
    final iv = ProfileCrypto.randomBytes(12);
    final e = KeyDerivation.encryptSync(
        Uint8List.fromList(utf8.encode(text)), k, iv);
    return GcmBox(iv: iv, ct: e.ciphertext, mac: e.authTag).toJson();
  }

  /// Null when [bytes] is no such file.
  static LoginFile? parse(Uint8List bytes) {
    if (bytes.length > maxBytes) return null;
    try {
      final j = jsonDecode(utf8.decode(bytes)) as Map;
      if (j['kind'] != _kind || j['v'] != 1) return null;
      final npub = j['key'] as String;
      if (NostrCrypto.decodeNpub(npub).length != 64) return null;
      return LoginFile(npub, {
        for (final b in (j['for'] as List).cast<Map>().take(maxStations))
          (b['to'] as String).toUpperCase(): (
            key: (b['key'] as String).toLowerCase(),
            box: GcmBox.fromJson((b['box'] as Map).cast<String, dynamic>())
          ),
      });
    } catch (_) {
      return null;
    }
  }

  /// What the box for the station with [stationScalar] holds: the key under
  /// the password. Null when there is none for it, or it does not open.
  /// [least] is lowered by tests only.
  String? openAsStation(BigInt stationScalar, {int least = minLogN}) {
    final me = _pubOf(stationScalar);
    final person = NostrCrypto.decodeNpub(npub);
    for (final b in boxes.values) {
      if (b.key == me) {
        return _open(b.box, _lock(stationScalar, person, person, me), least);
      }
    }
    return null;
  }

  /// The same for the person, from whichever box opens first.
  String? openAsPerson(BigInt scalar, {int least = minLogN}) {
    final me = _pubOf(scalar);
    for (final b in boxes.values) {
      final s = _open(b.box, _lock(scalar, b.key, me, b.key), least);
      if (s != null) return s;
    }
    return null;
  }

  static String? _open(GcmBox b, Uint8List? k, int least) {
    if (k == null) return null;
    try {
      final t = utf8.decode(KeyDerivation.decryptSync(b.ct, b.mac, k, b.iv));
      final n = costOf(t);
      return n != null && n >= least && n <= maxLogN ? t : null;
    } catch (_) {
      return null;
    }
  }

  static const String _bech = 'qpzry9x8gf2tvdw0s3jn54khce6mua7l';

  /// The scrypt cost (log2) written in a NIP-49 key, or null.
  static int? costOf(String sealed) {
    const pre = '${Nip49.hrp}1';
    if (!sealed.startsWith(pre) || sealed.length < pre.length + 4) return null;
    var bits = 0;
    for (var i = 0; i < 4; i++) {
      final v = _bech.indexOf(sealed[pre.length + i]);
      if (v < 0) return null;
      bits = bits << 5 | v;
    }
    // 20 bits: the version, the cost, and four of the salt.
    return bits >> 12 == Nip49.version ? bits >> 4 & 0xff : null;
  }
}
