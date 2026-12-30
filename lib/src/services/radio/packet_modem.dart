/*
 * packet_modem -- the sound of packet radio in, frames out (AX.25 over
 * 1200 baud AFSK, what APRS has used for thirty years).
 *
 * A bit is a tone of 1200 or 2200 Hz lasting 1/1200 s, and a frame is a run
 * of bits between two flags with a checksum at the end. XPRS on VHF rides in
 * the same frame (app/docs/spectrum.md 8.1), so what comes out of here may be
 * either, and says so itself.
 *
 * Radios treat the two tones differently: most weaken or lift the higher one
 * by a few dB. One comparison of the two is then right for some senders and
 * wrong for others, so five are made at once, each with its own idea of the
 * balance and its own clock. The checksum says which was right, and the same
 * frame out of several counts once.
 *
 * Pure: no clock and no device. [modulate] is the other direction, for tests:
 * nothing in this folder can transmit.
 */
import 'dart:math' as math;
import 'dart:typed_data';

import 'fm_receiver.dart' show kAudioRate;
import 'radio_languages.dart' show RadioCarrier;

const int _baud = 1200;
const double _mark = 1200, _space = 2200;
const int _window = kAudioRate ~/ _baud; // one bit

/// The checksum of a frame, as HDLC computes it.
int ax25Crc(List<int> b, [int? end]) {
  var c = 0xffff;
  final n = end ?? b.length;
  for (var k = 0; k < n; k++) {
    c ^= b[k];
    for (var j = 0; j < 8; j++) {
      c = (c & 1) != 0 ? (c >> 1) ^ 0x8408 : c >> 1;
    }
  }
  return c ^ 0xffff;
}

/// One idea of how much weaker the high tone arrives, with its own clock.
class _Slicer {
  _Slicer(this.gain, this.frame);
  final double gain;
  final void Function(Uint8List frame) frame;

  double _clock = 0;
  bool _was = false, _lastBit = false;
  int _ones = 0, _n = -1;
  final Uint8List _bytes = Uint8List(400);
  int badSum = 0;

  void take(double mark, double space) {
    final now = mark > space * gain;
    if (now != _was) {
      // A change of tone belongs halfway between two readings.
      _clock = 0.5 + (_clock - 0.5) * 0.74;
      _was = now;
    }
    _clock += _baud / kAudioRate;
    if (_clock < 1) return;
    _clock -= 1;
    // The same tone again is a 1, a change of tone a 0.
    final bit = now == _lastBit;
    _lastBit = now;
    _bit(bit);
  }

  void _bit(bool one) {
    if (one) {
      if (++_ones > 6) {
        _n = -1; // no frame looks like this: noise, or a sender giving up
        return;
      }
      _put(1);
      return;
    }
    final ones = _ones;
    _ones = 0;
    if (ones == 5) return; // put in by the sender, not part of the frame
    if (ones == 6) {
      // A flag. The seven bits of it already taken are not the frame's.
      final bits = _n - 7;
      if (bits >= 17 * 8 && bits % 8 == 0) _end(bits ~/ 8);
      _n = 0;
      return;
    }
    if (ones < 5) _put(0);
  }

  void _put(int bit) {
    if (_n < 0) return;
    final at = _n >> 3;
    if (at >= _bytes.length) {
      _n = -1;
      return;
    }
    if (_n & 7 == 0) _bytes[at] = 0;
    _bytes[at] |= bit << (_n & 7); // the lowest bit comes first
    _n++;
  }

  void _end(int len) {
    final sum = _bytes[len - 2] | _bytes[len - 1] << 8;
    if (ax25Crc(_bytes, len - 2) != sum) {
      badSum++;
      return;
    }
    frame(Uint8List.fromList(Uint8List.sublistView(_bytes, 0, len - 2)));
  }
}

class PacketModem implements RadioCarrier {
  PacketModem(this.onFrame) {
    _slicers = [
      for (final g in const [0.35, 0.6, 1.0, 1.7, 2.8]) _Slicer(g, _heard)
    ];
  }

  /// A frame whose checksum was right, without the checksum.
  final void Function(Uint8List frame) onFrame;
  late final List<_Slicer> _slicers;

  /// Frames that ended well but whose checksum was wrong, as the middle
  /// slicer counts them: how often something was nearly heard.
  @override
  int get nearly => _slicers[2].badSum;

  // The two tones as tables one second long would be 48000 entries; both fit
  // a whole number of turns in 240 samples (5 ms: 6 and 11 turns).
  static const int _turn = 240;
  static final Float64List _mc = _table(_mark, math.cos), _ms = _table(_mark, math.sin);
  static final Float64List _sc = _table(_space, math.cos), _ss = _table(_space, math.sin);
  static Float64List _table(double hz, double Function(double) f) =>
      Float64List.fromList(
          [for (var k = 0; k < _turn; k++) f(2 * math.pi * hz * k / kAudioRate)]);

  int _t = 0, _w = 0, _clock = 0;
  final Float64List _h = Float64List(_window * 4);
  final Float64List _sum = Float64List(4);
  final Map<int, int> _recent = {};

  void _heard(Uint8List f) {
    // The same frame out of another slicer, within a second.
    final key = Object.hashAll(f);
    final had = _recent[key];
    if (had != null && _clock - had < kAudioRate) return;
    _recent[key] = _clock;
    if (_recent.length > 64) _recent.remove(_recent.keys.first);
    onFrame(f);
  }

  @override
  void take(Float64List audio) {
    for (final x in audio) {
      final at = _w * 4;
      final a = x * _mc[_t], b = x * _ms[_t], c = x * _sc[_t], d = x * _ss[_t];
      _sum[0] += a - _h[at];
      _sum[1] += b - _h[at + 1];
      _sum[2] += c - _h[at + 2];
      _sum[3] += d - _h[at + 3];
      _h[at] = a;
      _h[at + 1] = b;
      _h[at + 2] = c;
      _h[at + 3] = d;
      if (++_t == _turn) _t = 0;
      if (++_w == _window) {
        _w = 0;
        // Adding and taking away for hours leaves a rest: start over from
        // the window itself, once per window.
        for (var j = 0; j < 4; j++) {
          var s = 0.0;
          for (var k = j; k < _h.length; k += 4) {
            s += _h[k];
          }
          _sum[j] = s;
        }
      }
      _clock++;
      final m = math.sqrt(_sum[0] * _sum[0] + _sum[1] * _sum[1]);
      final s = math.sqrt(_sum[2] * _sum[2] + _sum[3] * _sum[3]);
      for (final z in _slicers) {
        z.take(m, s);
      }
    }
  }

  /// [frame] as its sound, for tests: the turn in hertz an FM sender with
  /// [deviation] would make, the high tone [lift] times the low one.
  static Float64List modulate(List<int> frame,
      {double deviation = 3000, double lift = 1, int flags = 40}) {
    final sum = ax25Crc(frame);
    final bits = <int>[];
    void flag() => bits.addAll(const [0, 1, 1, 1, 1, 1, 1, 0]);
    for (var k = 0; k < flags; k++) {
      flag();
    }
    var ones = 0;
    for (final b in [...frame, sum & 0xff, sum >> 8]) {
      for (var j = 0; j < 8; j++) {
        final bit = b >> j & 1;
        bits.add(bit);
        ones = bit == 1 ? ones + 1 : 0;
        if (ones == 5) {
          bits.add(0);
          ones = 0;
        }
      }
    }
    flag();
    flag();
    final out = Float64List(bits.length * _window);
    var high = false;
    var turn = 0.0;
    var n = 0;
    for (final b in bits) {
      if (b == 0) high = !high;
      for (var k = 0; k < _window; k++) {
        turn += 2 * math.pi * (high ? _space : _mark) / kAudioRate;
        out[n++] = math.sin(turn) * deviation * (high ? lift : 1);
      }
    }
    return out;
  }
}
