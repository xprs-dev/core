/*
 * fm_receiver -- radio samples in, the sound of one narrow FM channel out.
 *
 * A software radio delivers a wide band as pairs of numbers (I and Q), about
 * two million pairs a second. This takes the one channel somebody asked for
 * out of it, in three steps that each cost as little as the next allows:
 *
 *   1. the radio is tuned a quarter of its rate BELOW the channel, because
 *      every cheap receiver has a false signal exactly in the middle. Moving
 *      the channel back to the middle is then a swap of I and Q, no
 *      multiplication;
 *   2. three running sums (a CIC filter) bring the rate down to 192 kHz with
 *      additions only. This is the only work done for every sample;
 *   3. a real filter leaves 48 kHz of one channel, and the turn of the
 *      phase from one sample to the next is the FM sound.
 *
 * Pure: bytes in, samples out, no clock and no device. It runs on the worker
 * of radio_capture_linux.dart, never on the isolate that draws.
 */
import 'dart:math' as math;
import 'dart:typed_data';

/// The rate of the sound, and so of everything after this file.
const int kAudioRate = 48000;

/// The rate between the running sums and the filter.
const int _midRate = 192000;

class FmReceiver {
  /// [rate] is the rate of the radio, a multiple of 192000. [signed]: the
  /// samples are signed bytes (HackRF) and not unsigned ones (RTL2832).
  FmReceiver({required this.rate, required this.signed})
      : _dec = rate ~/ _midRate {
    if (rate % _midRate != 0) {
      throw ArgumentError.value(rate, 'rate', 'not a multiple of $_midRate');
    }
    // The gain of three running sums over _dec samples, and the full scale
    // of a sample as it is used here (twice the byte).
    _scale = 1 / (255.0 * _dec * _dec * _dec);
  }

  final int rate;
  final bool signed;
  final int _dec;
  late final double _scale;

  /// Where the radio has to be tuned to hear [hz].
  static int tuneFor(int hz, int rate) => hz - rate ~/ 4;

  // The running sums. Whole numbers: they wrap around, and the differences
  // are right all the same as long as the sums are 64 bits wide.
  int _phase = 0, _count = 0;
  int _i1 = 0, _i2 = 0, _i3 = 0, _q1 = 0, _q2 = 0, _q3 = 0;
  int _ci1 = 0, _ci2 = 0, _ci3 = 0, _cq1 = 0, _cq2 = 0, _cq3 = 0;

  static final Float64List _taps = _lowPass(48, 9000 / _midRate);
  final Float64List _hi = Float64List(96), _hq = Float64List(96);
  int _at = 0, _skip = 0;
  double _pi = 0, _pq = 0;

  /// The strength of the channel over the last block, in dB below the most
  /// the radio can show, and how far off the middle its carrier sits.
  double levelDb = -120;
  double offsetHz = 0;

  static Float64List _lowPass(int n, double cut) {
    final t = Float64List(n);
    var sum = 0.0;
    for (var k = 0; k < n; k++) {
      final x = k - (n - 1) / 2;
      final s = x == 0 ? 2 * cut : math.sin(2 * math.pi * cut * x) / (math.pi * x);
      t[k] = s * (0.54 - 0.46 * math.cos(2 * math.pi * k / (n - 1)));
      sum += t[k];
    }
    for (var k = 0; k < n; k++) {
      t[k] /= sum;
    }
    return t;
  }

  /// The sound in [bytes] (I and Q in turn), in hertz off the middle.
  Float64List take(Uint8List bytes) {
    final pairs = bytes.length >> 1;
    final out = Float64List(pairs ~/ (_dec * 4) + 2);
    var n = 0;
    var power = 0.0, turned = 0.0;
    var phase = _phase, count = _count;
    var i1 = _i1, i2 = _i2, i3 = _i3, q1 = _q1, q2 = _q2, q3 = _q3;
    for (var k = 0; k < pairs; k++) {
      var i = bytes[2 * k], q = bytes[2 * k + 1];
      if (signed) {
        i = (i > 127 ? i - 256 : i) << 1;
        q = (q > 127 ? q - 256 : q) << 1;
      } else {
        i = (i << 1) - 255;
        q = (q << 1) - 255;
      }
      // The channel sits a quarter of the rate above the middle: turn back
      // by a quarter of a circle for every sample.
      switch (phase) {
        case 0:
          i1 += i;
          q1 += q;
        case 1:
          i1 += q;
          q1 -= i;
        case 2:
          i1 -= i;
          q1 -= q;
        default:
          i1 -= q;
          q1 += i;
      }
      phase = (phase + 1) & 3;
      i2 += i1;
      i3 += i2;
      q2 += q1;
      q3 += q2;
      if (++count < _dec) continue;
      count = 0;
      final a1 = i3 - _ci1;
      _ci1 = i3;
      final a2 = a1 - _ci2;
      _ci2 = a1;
      final a3 = a2 - _ci3;
      _ci3 = a2;
      final b1 = q3 - _cq1;
      _cq1 = q3;
      final b2 = b1 - _cq2;
      _cq2 = b1;
      final b3 = b2 - _cq3;
      _cq3 = b2;
      // Written twice, so that the filter reads one straight run.
      _hi[_at] = _hi[_at + 48] = a3 * _scale;
      _hq[_at] = _hq[_at + 48] = b3 * _scale;
      _at = (_at + 1) % 48;
      if (++_skip < 4) continue;
      _skip = 0;
      var si = 0.0, sq = 0.0;
      for (var t = 0; t < 48; t++) {
        si += _taps[t] * _hi[_at + t];
        sq += _taps[t] * _hq[_at + t];
      }
      power += si * si + sq * sq;
      final hz = math.atan2(sq * _pi - si * _pq, si * _pi + sq * _pq) *
          kAudioRate /
          (2 * math.pi);
      _pi = si;
      _pq = sq;
      turned += hz;
      out[n++] = hz;
    }
    _phase = phase;
    _count = count;
    _i1 = i1;
    _i2 = i2;
    _i3 = i3;
    _q1 = q1;
    _q2 = q2;
    _q3 = q3;
    if (n > 0) {
      levelDb = 10 * math.log(power / n + 1e-12) / math.ln10;
      offsetHz = turned / n;
    }
    return Float64List.sublistView(out, 0, n);
  }
}
