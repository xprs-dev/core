/*
 * pocsag -- the sound of a pager network in, messages out (CCIR Radiopaging Code
 * No. 1: 512, 1200 or 2400 baud, the carrier itself moved up and down).
 *
 * A sender begins with a long run of 1010, then batches: a sync word and sixteen
 * code words of 32 bits. A code word is an address (whom the message is for) or
 * twenty bits of the message, each with a checksum that mends two wrong bits.
 *
 * The clock is not followed bit by bit: the sync word says where the bits are, and
 * each batch brings a new one. It also says where the middle of the two
 * frequencies is, so a sender a little off its channel is read as well.
 *
 * Pure: no clock and no device. [Pocsag.modulate] is the other direction, for tests.
 */
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'fm_receiver.dart' show kAudioRate;
import 'radio_languages.dart' show RadioCarrier;

const int _sync = 0x7CD215D8, _idle = 0x7A89C197;

/// One message: whom it is for (the number of the pager), its kind, the words.
class PagerMessage {
  const PagerMessage(this.pager, this.kind, this.baud, this.text, {this.raw = ''});
  final int pager, kind, baud;
  final String text;

  /// The letters as they were sent, before anything was made of them.
  final String raw;

  Uint8List encode() => Uint8List.fromList(utf8.encode('POCSAG\t$baud\t$pager\t$kind\t$text\t${Uri.encodeComponent(raw)}'));
  static PagerMessage? parse(Uint8List b) {
    final p = utf8.decode(b, allowMalformed: true).split('\t');
    if (p.length < 5 || p[0] != 'POCSAG') return null;
    return PagerMessage(int.tryParse(p[2]) ?? 0, int.tryParse(p[3]) ?? 0, int.tryParse(p[1]) ?? 0, p[4],
        raw: p.length > 5 ? Uri.decodeComponent(p[5]) : '');
  }
}

class Pocsag implements RadioCarrier {
  Pocsag(void Function(Uint8List frame) onFrame) {
    _rates = [for (final b in const [512, 1200, 2400]) _Rate(b, this, onFrame)];
  }
  late final List<_Rate> _rates;

  /// The sum of the sound up to each value, so that a bit is one subtraction.
  static const int _size = 1 << 17;
  final Float64List _sum = Float64List(_size);
  int _n = 0;
  double _total = 0;

  double _bit(double at, double len) =>
      (_sum[(at + len).round() & (_size - 1)] - _sum[at.round() & (_size - 1)]) / len;

  @override
  int get nearly => _rates.fold(0, (n, r) => n + r.lost);

  @override
  void take(Float64List sound) {
    for (var from = 0; from < sound.length; from += 4096) {
      final to = math.min(from + 4096, sound.length);
      for (var k = from; k < to; k++) {
        _total += sound[k];
        _sum[++_n & (_size - 1)] = _total;
      }
      for (final r in _rates) {
        r.look(_n);
      }
    }
  }

  // ── code words ──────────────────────────────────────────────────────

  static int _check(int w) {
    var r = w >> 1;
    for (var k = 30; k >= 10; k--) {
      if (r >> k & 1 == 1) r ^= 0x769 << (k - 10);
    }
    var odd = 0;
    for (var x = w; x != 0; x &= x - 1) {
      odd ^= 1;
    }
    return r << 1 | odd;
  }

  /// [w] with up to two wrong bits mended, or null.
  static int? mend(int w) {
    final bad = _check(w);
    if (bad == 0) return w;
    for (var a = 0; a < 32; a++) {
      if (_wrong[a] == bad) return w ^ 1 << a;
    }
    for (var a = 0; a < 31; a++) {
      for (var b = a + 1; b < 32; b++) {
        if (_wrong[a] ^ _wrong[b] == bad) return w ^ (1 << a | 1 << b);
      }
    }
    return null;
  }

  static final List<int> _wrong = [for (var k = 0; k < 32; k++) _check(1 << k)];

  /// Twenty-one bits with their checksum.
  static int word(int bits21) {
    var r = bits21 << 10;
    for (var k = 30; k >= 10; k--) {
      if (r >> k & 1 == 1) r ^= 0x769 << (k - 10);
    }
    final w = (bits21 << 10 | r) << 1;
    return w | _check(w) & 1;
  }

  /// The words of a message out of its bits: letters of seven, or figures of four.
  static String words(List<int> bits, int kind) {
    String figures() {
      final out = StringBuffer();
      for (var k = 0; k + 4 <= bits.length; k += 4) {
        out.write('0123456789*U -)('[bits[k] | bits[k + 1] << 1 | bits[k + 2] << 2 | bits[k + 3] << 3]);
      }
      return '$out'.trimRight();
    }

    var a = letters(bits);
    final readable = a.runes.where((c) => c >= 32 && c < 127 || c == 10 || c == 13).length;
    if (kind == 0 || readable < a.length * 0.9) return figures();
    // Some networks move every letter up by one: a blank is a `!` then.
    if ('!'.allMatches(a).length > ' '.allMatches(a).length + 1) {
      a = moved(a);
    }
    return plain(a);
  }

  static String letters(List<int> bits) {
    final out = StringBuffer();
    for (var k = 0; k + 7 <= bits.length; k += 7) {
      var c = 0;
      for (var j = 0; j < 7; j++) {
        c |= bits[k + j] << j;
      }
      if (c == 0 || c == 3 || c == 4) break;
      out.writeCharCode(c);
    }
    return '$out';
  }

  /// Every letter one back.
  static String moved(String a) => String.fromCharCodes([for (final c in a.codeUnits) c > 32 ? c - 1 : c]);

  /// With the letters of German, and one blank between words.
  static String plain(String a) {
    const german = {'{': '\u00e4', '|': '\u00f6', '}': '\u00fc', '~': '\u00df'};
    return a.replaceAllMapped(RegExp('[{|}~]'), (m) => german[m[0]]!).replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  /// [m] as the sound of a sender [off] hertz beside its channel.
  static Float64List modulate(PagerMessage m, {double deviation = 4500, double off = 0}) {
    final bits = <int>[];
    for (final c in m.text.codeUnits) {
      for (var j = 0; j < 7; j++) {
        bits.add(c >> j & 1);
      }
    }
    while (bits.length % 20 != 0) {
      bits.add(0);
    }
    final all = <int>[for (var k = 0; k < (m.pager & 7) * 2; k++) _idle, word(m.pager >> 3 << 2 | m.kind)];
    for (var k = 0; k < bits.length; k += 20) {
      all.add(word(1 << 20 | bits.sublist(k, k + 20).fold(0, (v, b) => v << 1 | b)));
    }
    do {
      all.add(_idle);
    } while (all.length % 16 != 0);
    final air = <int>[for (var k = 0; k < 576; k++) 1 - k % 2];
    for (var k = 0; k < all.length; k++) {
      for (final w in [if (k % 16 == 0) _sync, all[k]]) {
        for (var j = 31; j >= 0; j--) {
          air.add(w >> j & 1);
        }
      }
    }
    final per = kAudioRate / m.baud;
    return Float64List.fromList([
      for (var k = 0; k < (air.length * per).floor(); k++) off + (air[k ~/ per] == 1 ? -deviation : deviation),
    ]);
  }
}

/// The search and the reading at one speed.
class _Rate {
  _Rate(this.baud, this.at, this.frame) : per = kAudioRate / baud;
  final int baud;
  final double per;
  final Pocsag at;
  final void Function(Uint8List frame) frame;
  int lost = 0;

  /// Where it searches next, or where the sync word of the batch being read began.
  double _from = 0;
  bool _reading = false;
  double _middle = 0;
  bool _turned = false;

  // The message being put together.
  int? _pager;
  int _kind = 0;
  final List<int> _bits = [];
  bool _broken = false;

  void look(int n) {
    // Older than what is kept: go on with what is there.
    final oldest = n - Pocsag._size + 8.0;
    if (_from < oldest) {
      _end();
      _reading = false;
      _from = oldest;
    }
    while (true) {
      if (!_reading) {
        if (_from + 33 * per + per >= n) return;
        if (_isSync(_from, 2)) {
          _settle(per * 0.9);
          _reading = true;
        } else {
          _from += per / 8;
        }
        continue;
      }
      final next = _from + 32 * 17 * per;
      if (next + 33 * per >= n) return;
      final words = [for (var w = 1; w <= 16; w++) Pocsag.mend(_read(_from + 32 * w * per))];
      // Noise looks like a sync word every few minutes, and one word of noise in
      // four can be "mended". Sixteen together tell the two apart.
      if (words.where((w) => w == null).length > 4) {
        _broken = true;
        _end();
        _reading = false;
        _from += per;
        continue;
      }
      for (var w = 0; w < 16; w++) {
        _word(words[w], w);
      }
      _from = next - per / 4;
      var found = false;
      for (var k = 0; k <= 4 && !found; k++, _from += found ? 0 : per / 8) {
        found = _isSync(_from, 4);
      }
      if (found) {
        _settle(per * 0.4);
      } else {
        _end();
        _reading = false;
      }
    }
  }

  /// Is there a sync word at [t], with at most [wrong] bits wrong?
  bool _isSync(double t, int wrong) {
    var mean = 0.0;
    final v = Float64List(32);
    for (var k = 0; k < 32; k++) {
      mean += v[k] = at._bit(t + k * per, per);
    }
    mean /= 32;
    var bad = 0;
    for (var k = 0; k < 32; k++) {
      // A 1 is the lower frequency.
      if ((v[k] < mean) != (_sync >> (31 - k) & 1 == 1)) bad++;
    }
    if (bad > wrong && bad < 32 - wrong) return false;
    _middle = mean;
    _turned = bad > 16;
    return true;
  }

  /// To where the bits are clearest, within [most] after here.
  void _settle(double most) {
    var best = -1.0, there = _from, middle = _middle;
    final turned = _turned;
    for (var t = _from; t <= _from + most; t += per / 16) {
      if (!_isSync(t, 4)) continue;
      var clear = 0.0;
      for (var k = 0; k < 32; k++) {
        clear += (at._bit(t + k * per, per) - _middle).abs();
      }
      if (clear > best) (best, there, middle) = (clear, t, _middle);
    }
    _from = there;
    _middle = middle;
    _turned = turned;
  }

  int _read(double t) {
    var w = 0;
    for (var k = 0; k < 32; k++) {
      final low = at._bit(t + k * per, per) < _middle;
      w = w << 1 | (low != _turned ? 1 : 0);
    }
    return w;
  }

  void _word(int? w, int place) {
    if (w == null) {
      if (_pager != null) _broken = true;
      return;
    }
    if (w == _idle) return _end();
    if (w >> 31 & 1 == 0) {
      _end();
      _pager = (w >> 13 & 0x3ffff) << 3 | place >> 1;
      _kind = w >> 11 & 3;
      return;
    }
    if (_pager == null || _bits.length > 8000) return;
    for (var k = 30; k > 10; k--) {
      _bits.add(w >> k & 1);
    }
  }

  void _end() {
    final p = _pager;
    if (p != null) {
      // Half a message is none.
      if (_broken) {
        lost++;
      } else {
        frame(PagerMessage(p, _kind, baud, Pocsag.words(_bits, _bits.isEmpty ? 3 : _kind), raw: Pocsag.letters(_bits)).encode());
      }
    }
    _pager = null;
    _bits.clear();
    _broken = false;
  }
}
