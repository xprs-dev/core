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

// Naming archives, `archive:` and `hold:`: with the packet, for every file
// that reads or writes one.
export 'xprs_archive_key.dart';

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

  /// The longest text a door reads from a stranger as one packet: what the
  /// TCP line and the HTTP API take. Many times [maxBytes], so a wire with a
  /// long broken tail is still read; anything longer is no packet and is not
  /// parsed, kept or passed on.
  static const int maxReadBytes = 8192;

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
    // A wire never holds a NUL. One that does was written over an earlier,
    // longer copy in a C buffer and sent with the old length: what follows
    // the first NUL is that copy's tail (Global, 2026-12-20:
    // `... via:X3PTZM,X3K9Y4,X333SM\x00K9Y4,X333SM via:X3K9Y4`). The packet
    // ends there; relays that appended after the tail are lost with it.
    final nul = wire.indexOf('\x00');
    if (nul >= 0) wire = wire.substring(0, nul);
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
        final path = <String>{};
        void take(String v) {
          for (final c in v.split(',')) {
            if (c.isNotEmpty) path.add(c);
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

  /// The fields that follow `m:` (section 4): `sig:` then `via:`. A packet
  /// is a list of fields, and the message is only `m:`'s value: what follows
  /// it belongs to those two fields and is never part of the words.
  ///
  /// The boundary is the last `sig:` of its own shape (no space, 40 or more
  /// characters) after which nothing but trailer is left, or, unsigned, the
  /// first `via:` list after which nothing but trailer is left. Trailer is a
  /// `via:` list and what broken copies leave beside it: a `via:` cut short
  /// (` v`, ` via`, ` via:X3S`), and pieces of callsign lists. Seen
  /// 2026-12-20 on Global, from a Bluetooth hop that sent the tail of an
  /// earlier, longer copy after the real end
  /// (`... sig:<sig> via:X3PTZM,X3K9Y4,X333SM K9Y4,X333SM`): the signature
  /// was read as words, the copy got another identifier, and the room
  /// showed it twice. A message that merely mentions either field, with
  /// words after it, is left whole. (message, trailing fields in wire order)
  static (String, List<MapEntry<String, String>>) _trailer(String rest) {
    final text = rest.substring(0, _withoutLineEnd(rest));
    String? sig;
    var cut = -1;
    var tail = '';
    // Where the trailer starts, found once from the end. Testing what
    // follows each `sig:` and `via:` separately read the rest of the text
    // for every one of them: a megabyte of ` via:X` held the isolate for 26
    // seconds (2026-12-26).
    final from = _trailerFrom(text);
    RegExpMatch? last;
    for (final g in _sigAt.allMatches(text)) {
      if (g.end + 1 >= from) last = g;
    }
    if (last != null) {
      sig = last.group(1)!;
      cut = last.start;
      tail = text.substring(last.end);
    }
    if (cut < 0) {
      for (final v in _viaAt.allMatches(text, from > 0 ? from - 1 : 0)) {
        cut = v.start;
        tail = text.substring(v.start);
        break;
      }
      // A `via:` cut short by the size limit just before it (` vi`), then
      // the next relay's own: trailer too.
      if (cut >= 0) {
        for (final short in const [' v', ' vi', ' via', ' via:']) {
          final at = cut - short.length;
          if (at >= 0 && text.startsWith(short, at)) {
            cut = at;
            break;
          }
        }
      }
    }
    if (cut < 0) return (text, const []);
    final calls = <String>{};
    for (final tok in tail.split(' ')) {
      if (!tok.startsWith('via:')) continue; // a piece of a list: dropped
      for (final c in tok.substring(4).split(',')) {
        if (_wholeCall.hasMatch(c)) calls.add(c);
      }
    }
    return (
      text.substring(0, cut),
      [
        if (sig != null) MapEntry('sig', sig),
        if (calls.isNotEmpty) MapEntry('via', calls.join(',')),
      ]
    );
  }

  /// The start of the first word after which [s] holds nothing but trailer
  /// (see [_trailer]); its length + 1 when the last word is none.
  static int _trailerFrom(String s) {
    var from = s.length + 1;
    while (from > 0) {
      final gap = from >= 2 ? s.lastIndexOf(' ', from - 2) : -1;
      final word = s.substring(gap + 1, from - 1);
      if (word.isNotEmpty && !_trailerToken.hasMatch(word)) break;
      from = gap + 1;
    }
    return from;
  }

  /// A `sig:` of its own shape, as a word of its own.
  static final RegExp _sigAt = RegExp(r' sig:(\S{40,})');

  /// The start of a `via:` list, as a word of its own.
  static final RegExp _viaAt = RegExp(r' via:[A-Za-z0-9/-]');

  /// One word of trailer: `via:` with its list or cut short, or a piece of
  /// a callsign list (upper case, digits, commas).
  static final RegExp _trailerToken =
      RegExp(r'^(?:v|vi|via|via:[A-Za-z0-9,/-]*|[A-Z0-9,/-]+)$');

  /// A name in a `via:` list (pieces outside a `via:` are dropped before).
  static final RegExp _wholeCall = RegExp(r'^[A-Za-z0-9/-]+$');

  /// A `via:` list of callsigns inside the words, as a word of its own.
  /// XPRS callsigns only (X, a digit, four more), so words a person wrote
  /// are left alone.
  static final RegExp _viaInside = RegExp(
      r' via:(X[0-9][A-Z0-9]{4}(?:-[A-Za-z0-9]{1,4})?(?:,X[0-9][A-Z0-9]{4}(?:-[A-Za-z0-9]{1,4})?)*)(?= |$)');

  /// The length of [s] without the line ends and padding after its last field.
  static int _withoutLineEnd(String s) {
    var n = s.length;
    while (n > 0) {
      final c = s.codeUnitAt(n - 1);
      if (c != 0x0d && c != 0x0a && c != 0) break;
      n--;
    }
    return n;
  }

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
