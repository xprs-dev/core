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
 *      multiplication. Where several channels are heard at once, each has a
 *      receiver of its own on the same samples and sits where it sits: then
 *      it is one multiplication a sample ([radioTurns] says where to tune);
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

/// Where the radio is tuned for the channels [hz], all heard at once.
class RadioTurn {
  const RadioTurn(this.centre, this.hz);
  final int centre;
  final List<int> hz;
}

/// [hz] in as few turns as a radio of [rate] samples a second allows, the turn
/// of the first channel first. One turn: everything is heard all the time. More:
/// the radio goes from one to the next.
List<RadioTurn> radioTurns(List<int> hz, int rate) {
  final sorted = [...hz]..sort();
  final groups = <List<int>>[];
  for (final h in sorted) {
    // The edges of the band are weak, and there has to be room to keep the
    // false signal in the middle off every channel.
    if (groups.isNotEmpty && h - groups.last.first <= rate * 0.65) {
      groups.last.add(h);
    } else {
      groups.add([h]);
    }
  }
  final out = [
    for (final g in groups)
      RadioTurn(g.length == 1 ? FmReceiver.tuneFor(g.single, rate) : _centre(g, rate), g),
  ];
  if (hz.isNotEmpty) {
    out.insert(0, out.removeAt(out.indexWhere((t) => t.hz.contains(hz.first))));
  }
  return out;
}

/// The frequency furthest from every channel of [g] that has them all inside.
int _centre(List<int> g, int rate) {
  final edge = (rate * 0.36).round();
  var best = (g.first + g.last) ~/ 2, room = -1;
  for (var c = g.last - edge; c <= g.first + edge; c += 5000) {
    final near = g.map((h) => (h - c).abs()).reduce(math.min);
    if (near > room) (best, room) = (c, near);
  }
  return best;
}

/// How far off [hz] a radio listens as well, when nobody says where: a satellite
/// is heard too high while it comes and too low while it leaves, by up to 26
/// millionths of its frequency, and cheap receivers are a little off themselves.
/// One ear hears 3 kHz to each side well, so they stand 5 kHz apart.
List<int> dopplerEars(int hz) {
  final n = ((hz * 0.000026 + 1000 - 3000) / 5000).ceil().clamp(0, 6);
  return [0, for (var k = 1; k <= n; k++) ...[k * 5000, -k * 5000]];
}

/// The samples a second to ask of a radio: a HackRF does not go below a
/// million; a stick is asked for as few as will do, because each one costs the
/// processor, and for more when that spares it taking turns.
int radioRate(List<int> hz, {required bool signed}) =>
    signed || radioTurns(hz, 1920000).length < radioTurns(hz, 960000).length ? 1920000 : 960000;

class FmReceiver {
  /// [rate] is the rate of the radio, a multiple of 192000. [signed]: the
  /// samples are signed bytes (HackRF) and not unsigned ones (RTL2832).
  /// [shift]: how far above the frequency the radio is tuned to the channel is.
  /// [ears]: how far off the channel, in hertz, it listens as well, each with a
  /// sound of its own; the wide part of the work is done once for all of them.
  FmReceiver({required this.rate, required this.signed, int? shift, List<int> ears = const [0]})
      : _dec = rate ~/ _midRate,
        _step = shift == null || shift * 4 == rate ? 0 : (shift / rate * 4294967296).round(),
        ears = [for (final off in ears) FmEar(off)] {
    if (rate % _midRate != 0) {
      throw ArgumentError.value(rate, 'rate', 'not a multiple of $_midRate');
    }
    // The gain of three running sums over _dec samples, and the full scale
    // of a sample as it is used here (twice the byte).
    _scale = 1 / (255.0 * _dec * _dec * _dec);
  }

  final int rate;
  final bool signed;
  final List<FmEar> ears;
  final int _dec;
  late final double _scale;

  /// The turn of the channel for every sample, a whole circle being 2^32; 0
  /// for the quarter that needs no multiplication.
  final int _step;
  int _turn = 0;
  static final Int32List _cos = Int32List.fromList(
      [for (var k = 0; k < 1024; k++) (4096 * math.cos(2 * math.pi * k / 1024)).round()]);

  /// Where the radio has to be tuned to hear [hz].
  static int tuneFor(int hz, int rate) => hz - rate ~/ 4;

  /// Somebody needs the band as it is, 192000 samples a second and not the sound: then
  /// [band] is that of the last block, I and Q in turn, still with the droop of the
  /// three running sums over [sums] samples.
  bool wide = false;
  Float64List band = Float64List(0);
  int get sums => _dec;

  // The running sums. Whole numbers: they wrap around, and the differences
  // are right all the same as long as the sums are 64 bits wide.
  int _phase = 0, _count = 0;
  int _i1 = 0, _i2 = 0, _i3 = 0, _q1 = 0, _q2 = 0, _q3 = 0;
  int _ci1 = 0, _ci2 = 0, _ci3 = 0, _cq1 = 0, _cq2 = 0, _cq3 = 0;

  /// Of the ear in the middle, the first one.
  double get levelDb => ears.first.levelDb;
  double get offsetHz => ears.first.offsetHz;

  static Float64List lowPass(int n, double cut) {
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

  /// The sound in [bytes] (I and Q in turn), in hertz off the middle: of the first
  /// ear; each ear keeps its own ([FmEar.sound]).
  Float64List take(Uint8List bytes) {
    final pairs = bytes.length >> 1;
    for (final e in ears) {
      e.begin(pairs ~/ (_dec * 4) + 2);
    }
    final all = wide ? Float64List(2 * (pairs ~/ _dec + 2)) : null;
    var put = 0;
    var phase = _phase, count = _count;
    final step = _step;
    var turn = _turn;
    final scale = step == 0 ? _scale : _scale / 4096;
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
      if (step != 0) {
        final a = turn >> 22;
        final c = _cos[a], s = _cos[(a + 768) & 1023];
        turn = (turn + step) & 0xffffffff;
        i1 += i * c + q * s;
        q1 += q * c - i * s;
      } else {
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
      }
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
      if (all != null) {
        all[put++] = a3 * scale;
        all[put++] = b3 * scale;
      }
      for (var e = 0; e < ears.length; e++) {
        ears[e].take(a3 * scale, b3 * scale);
      }
    }
    if (all != null) band = Float64List.sublistView(all, 0, put);
    _phase = phase;
    _turn = turn;
    _count = count;
    _i1 = i1;
    _i2 = i2;
    _i3 = i3;
    _q1 = q1;
    _q2 = q2;
    _q3 = q3;
    for (final e in ears) {
      e.end();
    }
    return ears.first.sound;
  }
}

/// One narrow channel of what [FmReceiver] leaves of the band, [off] hertz beside
/// the middle: the filter and the turn of the phase.
class FmEar {
  FmEar(this.off) : _step = (off / _midRate * 4294967296).round() & 0xffffffff;
  final int off, _step;

  static final Float64List _taps = FmReceiver.lowPass(48, 9000 / _midRate);
  final Float64List _hi = Float64List(96), _hq = Float64List(96);
  int _at = 0, _skip = 0, _turn = 0, _n = 0;
  double _pi = 0, _pq = 0, _power = 0, _turned = 0;
  Float64List _out = Float64List(0);

  /// The sound of the last block.
  Float64List sound = Float64List(0);

  /// The strength of the channel over the last block, in dB below the most
  /// the radio can show, and how far off the middle its carrier sits.
  double levelDb = -120;
  double offsetHz = 0;

  void begin(int most) {
    _out = Float64List(most);
    _n = 0;
    _power = _turned = 0;
  }

  void take(double i, double q) {
    if (_step != 0) {
      final a = _turn >> 22;
      final c = FmReceiver._cos[a] / 4096, s = FmReceiver._cos[(a + 768) & 1023] / 4096;
      _turn = (_turn + _step) & 0xffffffff;
      final x = i * c + q * s;
      q = q * c - i * s;
      i = x;
    }
    // Written twice, so that the filter reads one straight run.
    _hi[_at] = _hi[_at + 48] = i;
    _hq[_at] = _hq[_at + 48] = q;
    _at = (_at + 1) % 48;
    if (++_skip < 4) return;
    _skip = 0;
    var si = 0.0, sq = 0.0;
    for (var t = 0; t < 48; t++) {
      si += _taps[t] * _hi[_at + t];
      sq += _taps[t] * _hq[_at + t];
    }
    _power += si * si + sq * sq;
    final hz = math.atan2(sq * _pi - si * _pq, si * _pi + sq * _pq) * kAudioRate / (2 * math.pi);
    _pi = si;
    _pq = sq;
    _turned += hz;
    _out[_n++] = hz;
  }

  void end() {
    if (_n > 0) {
      levelDb = 10 * math.log(_power / _n + 1e-12) / math.ln10;
      offsetHz = off + _turned / _n;
    }
    sound = Float64List.sublistView(_out, 0, _n);
  }
}
