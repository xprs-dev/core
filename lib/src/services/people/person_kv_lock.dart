/*
 * What locks what a person's wapps keep on a station (a character in a
 * game, a setting): 32 bytes made from their private key, so nobody reads
 * it while they are away. One function for both ends: the station makes it
 * from the key of somebody logged in with it, and a visitor's own device
 * makes the same from the key it never sends (station_text.dart).
 */
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

/// The lock of the person whose private key is [keyHex] (64 hex digits).
Uint8List personKvLock(String keyHex) => Uint8List.fromList(
    crypto.Hmac(crypto.sha256, utf8.encode('xprs-person-kv-v1'))
        .convert(utf8.encode(keyHex.toLowerCase().padLeft(64, '0')))
        .bytes);
