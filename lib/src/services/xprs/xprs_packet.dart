/// The XPRS wire format: `key:value` fields separated by single spaces.
///
/// Specified in `docs/XPRS.md` sections 2 and 4. The whole format is one line
/// of text under 250 bytes, and design rule 2 asks that it stay readable
/// without a decoder:
///
/// ```
/// t:message f:X1QZ3N d:LISBOA ts:2026-08-08_14:26:40 m:net starts in ten minutes
/// ```
///
/// This is the only parser in `lib/`. Before it there were three partial ones —
/// `MeshCourier._take`, `MeshCustodyDelegate._urgOf` and a pair of inline
/// `substring` reads — each of which understood a different subset of the same
/// syntax.
library;

import 'dart:convert';

/// One parsed XPRS packet.
///
/// Fields keep their transmitted order, because the identifier (`xprs_id.dart`)
/// is a hash of the packet as written. Reordering a packet would change its
/// identity, so nothing here sorts, normalises or rewrites.
class XprsPacket {
  /// Fields in transmitted order. Duplicates are preserved: the format does not
  /// forbid them and dropping one silently would change the identifier.
  final List<MapEntry<String, String>> fields;

  /// Read from a packet in the order the stable releases up to 1.16 write
  /// (`sig:` and `via:` ahead of `m:`, `m:` last). It is written back in
  /// that order, so a packet relayed, archived or served again reaches a
  /// stable reader as it was said: the old parser reads `m:` to the end, and
  /// in the new order it would take the signature for words. What is signed
  /// and the identifier are the same in both orders (`sig:` and `via:` left
  /// out, `m:` last). New packets are always written in the new order.
  final bool oldOrder;

  const XprsPacket(this.fields, {this.oldOrder = false});

  /// The largest a packet may be on any bearer (`docs/XPRS.md` section 2).
  static const int maxBytes = 250;

  /// A key is 1 to 16 characters, lowercase letters and digits, starting with a
  /// letter (`docs/XPRS.md` section 4).
  static final RegExp _key = RegExp(r'^[a-z][a-z0-9]{0,15}$');

  /// A packet from its JSON form (`docs/XPRS.md` 4.10): `t` first, then the
  /// other keys in the map's order (a Dart map literal keeps the order it was
  /// written in, so the identifier is stable); a null or empty value leaves
  /// its key out. Where `m`, `sig` and `via` go is [encode]'s business.
  ///
  /// THE way to make a packet: nothing composes a wire by gluing strings
  /// (`'t:command f:$me …'`), because every such copy has to be found and
  /// changed the day the format moves (2026-12-08: the m:, sig:, via: order).
  ///
  /// Throws [ArgumentError] for a missing `t`, a bad key, or a value other
  /// than `m`'s that holds a space: either would write a packet that reads
  /// back as something else.
  factory XprsPacket.of(Map<String, String?> json) {
    final t = json['t'];
    if (t == null || t.isEmpty) {
      throw ArgumentError.value(json, 'json', 'a packet needs t');
    }
    final out = <MapEntry<String, String>>[MapEntry('t', t)];
    json.forEach((k, v) {
      if (k == 't' || v == null || v.isEmpty) return;
      if (!_key.hasMatch(k)) throw ArgumentError.value(k, 'key', 'not an XPRS key');
      if (k != 'm' && v.contains(' ')) {
        throw ArgumentError.value(v, k, 'only m: may hold a space');
      }
      out.add(MapEntry(k, v));
    });
    if (t.contains(' ')) throw ArgumentError.value(t, 't', 'no space in a type');
    return XprsPacket(out);
  }

  /// The JSON form (`docs/XPRS.md` 4.10): every value a string, keys in wire
  /// order; where a key repeats, the first wins (as [operator []] reads it).
  Map<String, String> toJson() {
    final out = <String, String>{};
    for (final f in fields) {
      out.putIfAbsent(f.key, () => f.value);
    }
    return out;
  }

  /// Parse one line of wire text, or null if it is not an XPRS packet.
  ///
  /// Tolerant by design rule 8: an unknown or malformed field is skipped
  /// without error, because a receiver that rejects a whole packet over one
  /// field it does not recognise cannot be forward-compatible. The only way to
  /// get null is for the packet not to be XPRS at all — no leading `t:`.
  static XprsPacket? parse(String wire) {
    if (!wire.startsWith('t:')) return null;

    final out = <MapEntry<String, String>>[];
    var old = false;
    var i = 0;
    while (i < wire.length) {
      // `m:` is the message, spaces and colons included (section 4). It is
      // followed by nothing but the signature and then `via:`, the one
      // field nobody signs, which every relay appends to: `... m:<text>
      // sig:<sig> via:<calls>`. Those two are read off the end; the rest is
      // the message. A packet from before this order (`sig:` and `via:`
      // ahead of `m:`) reads as it always did.
      if (wire.startsWith('m:', i)) {
        // The old order is `sig:` ahead of `m:`; a `via:` there alone is a
        // relay from before 2026-12-08 that put its name in front.
        old = out.any((f) => f.key == 'sig');
        final (text, tail) = _trailer(wire.substring(i + 2));
        // Every `via:` is one path, at the end: one written ahead of `m:` by
        // an old relay, the runs an old receiver left inside the words when
        // it rejoined parts whose `via:` was at the end, and the trailer.
        // None of them is signed or in the identifier, so the copy that is
        // put back together is the one its author signed (XPRS.md 5, 9.1).
        final path = <String>[];
        void take(String v) {
          for (final c in v.split(',')) {
            if (c.isNotEmpty && !path.contains(c)) path.add(c);
          }
        }

        for (final f in out) {
          if (f.key == 'via') take(f.value);
        }
        out.removeWhere((f) => f.key == 'via');
        final words = text.replaceAllMapped(_viaInside, (v) {
          take(v.group(1)!);
          return '';
        });
        out.add(MapEntry('m', words));
        for (final f in tail) {
          if (f.key == 'via') {
            take(f.value);
          } else {
            out.add(f);
          }
        }
        if (path.isNotEmpty) {
          final via = MapEntry('via', path.join(','));
          if (old) {
            out.insert(out.indexWhere((f) => f.key == 'm'), via);
          } else {
            out.add(via);
          }
        }
        break;
      }

      var end = wire.indexOf(' ', i);
      if (end < 0) end = wire.length;
      final token = wire.substring(i, end);
      i = end + 1;

      final colon = token.indexOf(':');
      if (colon <= 0) continue; // not a field; skip it and keep reading
      final key = token.substring(0, colon);
      if (!_key.hasMatch(key)) continue;
      out.add(MapEntry(key, token.substring(colon + 1)));
    }

    if (out.isEmpty || out.first.key != 't') return null;
    return XprsPacket(out, oldOrder: old);
  }

  /// The fields that follow `m:` (section 4): `sig:` then `via:`, read from
  /// the end of [rest], each only in its own shape (no space; `via:` a
  /// comma list of callsigns), so a message that merely mentions them is
  /// left whole. (message, trailing fields in wire order)
  static (String, List<MapEntry<String, String>>) _trailer(String rest) {
    // A line ending or padding after the last field hid both trailing
    // fields, and the next relay then added a second `via:`.
    var text = rest.replaceFirst(_lineEnd, '');
    MapEntry<String, String>? via, sig;
    final calls = <String>[];
    for (var v = _viaTail.firstMatch(text); v != null; v = _viaTail.firstMatch(text)) {
      calls.insert(0, v.group(1)!);
      text = text.substring(0, v.start);
    }
    if (calls.isNotEmpty) via = MapEntry('via', calls.join(','));
    // What an old relay cut at 200 bytes left after the signature: the start
    // of its own `via:` (` vi`, ` via`, ` via:X3S`). Unsigned, so dropped.
    text = text.replaceFirstMapped(_cutVia, (g) => g.group(1)!);
    final g = _sigTail.firstMatch(text);
    if (g != null) {
      sig = MapEntry('sig', g.group(1)!);
      text = text.substring(0, g.start);
    }
    return (text, [?sig, ?via]);
  }

  static final RegExp _viaTail = RegExp(r' via:([A-Za-z0-9/-]+(?:,[A-Za-z0-9/-]+)*)$');

  /// A `via:` list of callsigns inside the words, as a word of its own.
  /// XPRS callsigns only (X, a digit, four more), so words a person wrote
  /// are left alone.
  static final RegExp _viaInside = RegExp(
      r' via:(X[0-9][A-Z0-9]{4}(?:-[A-Za-z0-9]{1,4})?(?:,X[0-9][A-Z0-9]{4}(?:-[A-Za-z0-9]{1,4})?)*)(?= |$)');

  /// A cut `via:` straight after a signature, at the very end.
  static final RegExp _cutVia =
      RegExp(r'( sig:\S{40,}) v(?:i(?:a(?::[A-Za-z0-9,/-]*)?)?)?$');

  /// Line ends and padding after the last field.
  static final RegExp _lineEnd = RegExp(r'[\r\n\x00]+$');
  static final RegExp _sigTail = RegExp(r' sig:(\S{40,})$');

  /// Fields that come after `m:`, in this order (section 4).
  static const List<String> trailing = ['sig', 'via'];

  /// The value of [key], or null. The first wins where a key repeats.
  String? operator [](String key) {
    for (final f in fields) {
      if (f.key == key) return f.value;
    }
    return null;
  }

  bool has(String key) => this[key] != null;

  /// The packet type, always the first field (design rule 2).
  String get type => fields.first.value;

  /// Rebuild the wire text, in the order section 4 sets: every field but
  /// `m:`, `sig:` and `via:` as it stands, then the message, then the
  /// signature, then `via:` (the only part a relay may change, at the very
  /// end). Round-trips `parse(x).encode() == x` for any packet in that
  /// order that this parser accepted without skipping a field; a packet in
  /// the old order (`sig:`/`via:` ahead of `m:`) comes out in the new one,
  /// with the same identifier and the same signature, which cover neither.
  String encode() {
    if (oldOrder) {
      // As it came: every field in order, `m:` last (see [oldOrder]).
      final rest = <String>[];
      String? m;
      for (final f in fields) {
        if (f.key == 'm') {
          m ??= 'm:${f.value}';
        } else {
          rest.add('${f.key}:${f.value}');
        }
      }
      return [...rest, ?m].join(' ');
    }
    final head = <String>[];
    final tail = <String>[];
    String? m;
    for (final f in fields) {
      if (f.key == 'm') {
        m ??= 'm:${f.value}';
      } else if (trailing.contains(f.key)) {
        tail.add('${f.key}:${f.value}');
      } else {
        head.add('${f.key}:${f.value}');
      }
    }
    // sig: before via:, whatever order they were added in.
    tail.sort((a, b) => trailing
        .indexOf(a.substring(0, a.indexOf(':')))
        .compareTo(trailing.indexOf(b.substring(0, b.indexOf(':')))));
    return [...head, ?m, ...tail].join(' ');
  }

  /// This packet with [keys] removed, order otherwise untouched.
  ///
  /// Used to derive an identifier (`sig:` and `via:` come out first) and to
  /// build the bytes a signature covers.
  XprsPacket without(Set<String> keys) => XprsPacket(
      fields.where((f) => !keys.contains(f.key)).toList(),
      oldOrder: oldOrder);

  /// This packet with [key] set to [value], replacing the first occurrence or
  /// adding it when the key is new. Where it lands on the wire is
  /// [encode]'s business: `sig:` and `via:` after the message, every other
  /// field before it.
  XprsPacket with_(String key, String value) {
    final out = <MapEntry<String, String>>[];
    var replaced = false;
    for (final f in fields) {
      if (f.key == key && !replaced) {
        out.add(MapEntry(key, value));
        replaced = true;
      } else {
        out.add(f);
      }
    }
    if (!replaced) {
      final at = out.indexWhere((f) => f.key == 'm');
      out.insert(at < 0 ? out.length : at, MapEntry(key, value));
    }
    return XprsPacket(out, oldOrder: oldOrder);
  }

  /// How many bytes this packet occupies on the wire.
  ///
  /// UTF-8, not characters: the `text` value type is "any bytes, spaces
  /// included" (section 4.3), so a message with accents costs more than it
  /// looks and the 250-byte limit is about bytes.
  int get byteLength => utf8.encode(encode()).length;

  /// Whether it fits the limit every bearer has to honour.
  bool get fits => byteLength <= maxBytes;

  @override
  String toString() => encode();
}
