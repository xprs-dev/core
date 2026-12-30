/*
 * ax25 -- the envelope of a packet on the air: who sent it, to what, through
 * whom, and the bytes inside. APRS and XPRS on VHF both use it.
 */
import 'dart:convert';
import 'dart:typed_data';

class Ax25Frame {
  const Ax25Frame(this.from, this.to, this.path, this.info);

  /// The sender with its extension, `CT1ABC-9`.
  final String from;

  /// The address field. In APRS it names the software, or (Mic-E) holds half
  /// of the position.
  final String to;

  /// The digipeaters, those that already repeated it with a star.
  final List<String> path;
  final Uint8List info;

  /// Who was on the air when this was heard: the last digipeater that
  /// repeated it, else the sender.
  String get heardFrom {
    for (final p in path.reversed) {
      if (p.endsWith('*')) return p.substring(0, p.length - 1);
    }
    return from;
  }

  bool get direct => !path.any((p) => p.endsWith('*'));

  String get text => utf8.decode(info, allowMalformed: true);

  /// The frame in [b], or null when it is not one that carries text
  /// (control 03, protocol F0).
  static Ax25Frame? parse(Uint8List b) {
    final calls = <String>[];
    final used = <bool>[];
    var at = 0;
    while (true) {
      if (at + 7 > b.length || calls.length == 10) return null;
      final sb = StringBuffer();
      for (var k = 0; k < 6; k++) {
        final c = b[at + k];
        // The lowest bit is set on the last byte of the last address only.
        if (c & 1 != 0) return null;
        final ch = c >> 1;
        if (ch == 0x20) continue;
        if (!(ch >= 0x30 && ch <= 0x39 || ch >= 0x41 && ch <= 0x5a)) return null;
        sb.writeCharCode(ch);
      }
      final s = b[at + 6];
      final ssid = s >> 1 & 15;
      if (sb.isEmpty) return null;
      calls.add(ssid == 0 ? '$sb' : '$sb-$ssid');
      used.add(s & 0x80 != 0);
      at += 7;
      if (s & 1 != 0) break;
    }
    if (calls.length < 2 || at + 2 > b.length) return null;
    if (b[at] != 0x03 || b[at + 1] != 0xf0) return null;
    return Ax25Frame(
      calls[1],
      calls[0],
      [for (var k = 2; k < calls.length; k++) used[k] ? '${calls[k]}*' : calls[k]],
      Uint8List.sublistView(b, at + 2),
    );
  }

  /// The frame as bytes, for tests.
  Uint8List encode() {
    final out = BytesBuilder();
    final all = [to, from, ...path];
    for (var n = 0; n < all.length; n++) {
      var c = all[n];
      final rep = c.endsWith('*');
      if (rep) c = c.substring(0, c.length - 1);
      final dash = c.indexOf('-');
      final call = (dash < 0 ? c : c.substring(0, dash)).padRight(6);
      final ssid = dash < 0 ? 0 : int.parse(c.substring(dash + 1));
      for (var k = 0; k < 6; k++) {
        out.addByte(call.codeUnitAt(k) << 1);
      }
      out.addByte(0x60 | ssid << 1 | (rep ? 0x80 : 0) | (n == all.length - 1 ? 1 : 0));
    }
    out.add(const [0x03, 0xf0]);
    out.add(info);
    return out.toBytes();
  }

  /// As people on APRS write it: `CT1ABC-9>APRS,WIDE1-1*:text`.
  @override
  String toString() => '$from>${[to, ...path].join(',')}:$text';
}
