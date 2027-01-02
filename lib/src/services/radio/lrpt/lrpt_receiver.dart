/*
 * lrpt_receiver -- the frames of a weather satellite (METEOR-M, LRPT) out of samples.
 *
 * The signal: 72000 symbols a second, OQPSK, half of them for correction, in frames
 * of 1024 bytes. The way from samples to frames, each step as its model in
 * ccsds-meteor-lrpt-receiver (Rodean Azari, MIT licence, see
 * third_party/ccsds-meteor-lrpt-receiver/LICENSE), made to
 * run on a stream:
 *
 *   1. turned to the middle by what is known of its shift, filtered with the shape of
 *      a symbol (the droop of the running sums before it taken out), twice as dense;
 *   2. the carrier is followed (Costas), then the symbols (Gardner, each rail by
 *      itself). Where the carrier is at first is read from the fourth power of the
 *      signal, which has a line there;
 *   3. the beginning of a frame is looked for, and believed when a second one
 *      stands a frame later; a few may be missed;
 *   4. errors are corrected twice: Viterbi, then Reed-Solomon. Only a frame that came
 *      out whole is given on, so noise gives nothing.
 *
 * While nothing is there it rests: a sixth of a second is looked at in every second, and
 * only a signal wakes the rest of the work.
 *
 * The shift of the carrier is measured, as everywhere here: it says that a satellite
 * passes. Pure: no clock, no isolate, no file.
 */
import 'dart:math' as math;
import 'dart:typed_data';

const int kLrptSymbols = 72000;
const int _frameSoft = 16384, _margin = 128, _transient = 12, _patternLength = 52;

class LrptReceiver {
  /// [rate]: samples a second given to [take]. [sums]: how many samples the three
  /// running sums before it put into one (fm_receiver.dart), 1 when there are none.
  LrptReceiver(this.rate, this.onFrame, {int sums = 1}) : _taps = _filter(rate, sums) {
    _step = 2.0 * rate / kLrptSymbols / 2;
    _limit = _step * 0.01;
  }

  final int rate;

  /// A frame that came out whole: the 892 bytes after the mark of its beginning.
  final void Function(Uint8List frame) onFrame;

  /// The beginnings of frames stand where they should.
  bool get locked => _locked;

  /// How far off the middle the carrier is, in hertz; only worth something while [locked].
  double get offsetHz => (_nco + _freq * 2) * rate / (2 * math.pi);

  /// The signal over the noise of the symbols, in dB.
  double get quality => _quality;

  int frames = 0, broken = 0;

  // ── 1: turn, filter ─────────────────────────────────────────────────

  static const int _half = 20;
  final List<Float64x2List> _taps;
  final Float64x2List _h = Float64x2List(4 * _half + 2);

  /// How long it goes on working after a sign of a signal, and how long it rests without
  /// one, in samples.
  int _hope = 0, _rest = 0;

  static const int _circle = 4096;
  static const double _perTurn = _circle / (2 * math.pi);
  static final Float64List _sin = Float64List.fromList(
      [for (var k = 0; k < _circle + _circle ~/ 4; k++) math.sin(2 * math.pi * k / _circle)]);
  int _at = 0;
  double _nco = 0, _ncoTurn = 0, _power = 0;

  /// Root raised cosine of 0.5, over the droop of three running sums; two filters, for
  /// the sample and for the middle between two.
  static List<Float64x2List> _filter(int rate, int sums) {
    double shape(double f) {
      const a = 0.5, r = kLrptSymbols;
      final x = f.abs();
      final h = x <= r * (1 - a) / 2
          ? 1.0
          : x >= r * (1 + a) / 2
              ? 0.0
              : math.cos(math.pi / (2 * r * a) * (x - r * (1 - a) / 2));
      double sinc(double v) => v == 0 ? 1 : math.sin(math.pi * v) / (math.pi * v);
      return h / (sums == 1 ? 1 : math.pow(sinc(f / rate) / sinc(f / rate / sums), 3));
    }

    const n = 2 * _half + 1;
    final out = [Float64x2List(n), Float64x2List(n)];
    for (var half = 0; half < 2; half++) {
      for (var k = 0; k < n; k++) {
        final t = (k - _half + half / 2) / rate;
        var sum = 0.0;
        for (var f = 125.0; f < 54000; f += 250) {
          sum += shape(f) * math.cos(2 * math.pi * f * t);
        }
        out[half][k] = Float64x2.splat(
            sum * 2 * 250 / rate * (0.54 + 0.46 * math.cos(math.pi * (k - _half + half / 2) / (_half + 1))));
      }
    }
    return out;
  }

  /// [iq]: I and Q in turn.
  void take(Float64List iq) {
    const n = 2 * _half + 1;
    final h = _h, sin = _sin, t0 = _taps[0], t1 = _taps[1];
    for (var k = 0; k + 1 < iq.length; k += 2) {
      if (_rest > 0) {
        final skip = math.min(_rest, (iq.length - k) ~/ 2);
        _rest -= skip;
        k += 2 * skip - 2;
        continue;
      }
      var i = iq[k], q = iq[k + 1];
      if (_nco != 0) {
        final a = (_ncoTurn * _perTurn).toInt() & (_circle - 1);
        final s = sin[a], c = sin[a + _circle ~/ 4];
        _ncoTurn += _nco;
        if (_ncoTurn > 2 * math.pi) _ncoTurn -= 2 * math.pi;
        if (_ncoTurn < 0) _ncoTurn += 2 * math.pi;
        final x = i * c + q * s;
        q = q * c - i * s;
        i = x;
      }
      h[_at] = h[_at + n] = Float64x2(i, q);
      if (++_at == n) _at = 0;
      var a = Float64x2.zero(), b = Float64x2.zero();
      for (var j = 0, m = _at; j < n; j++, m++) {
        final v = h[m];
        a += v * t0[j];
        b += v * t1[j];
      }
      final works = _locked || _hope > 0;
      if (works && !_locked) _hope--;
      _sample(a.x, a.y, works);
      _sample(b.x, b.y, works);
      // What the loop has learned goes to the front, a little at a time: the filter
      // stays in the middle of the signal.
      if (++_since >= 256) {
        _since = 0;
        if (_locked) {
          final d = _freq * 0.05;
          _freq -= d;
          _nco += 2 * d;
        } else {
          _look();
        }
      }
    }
  }

  int _since = 0;

  // ── where the carrier is ────────────────────────────────────────────

  static const int _lookLog = 16, _lookSize = 1 << _lookLog;
  final Float64List _lr = Float64List(_lookSize), _li = Float64List(_lookSize);
  int _looked = 0;
  bool _ready = false;

  void _keep(double i, double q) {
    if (_ready) return;
    // To the fourth, at full density; the line stands at four times the shift.
    final a = i * i - q * q, b = 2 * i * q;
    final w = 0.5 - 0.5 * _sin[(_looked >> _lookLog - 12) + _circle ~/ 4];
    _lr[_looked] = (a * a - b * b) * w;
    _li[_looked] = 2 * a * b * w;
    if (++_looked == _lookSize) _ready = true;
  }

  /// While no frame is found: a third of a second of signal says where to begin.
  void _look() {
    if (!_ready) return;
    _ready = false;
    _looked = 0;
    fourier(_lr, _li);
    final most = (4 * 15000 * _lookSize / (2 * rate)).floor();
    var best = 0.0, at = 0;
    final all = <double>[];
    for (var k = -most; k <= most; k++) {
      final j = k & (_lookSize - 1);
      final p = math.sqrt(_lr[j] * _lr[j] + _li[j] * _li[j]);
      all.add(p);
      if (p > best) (best, at) = (p, k);
    }
    all.sort();
    // Noise reaches about nine times its middle.
    if (best < 10 * all[all.length >> 1]) {
      if (_hope <= 0) _rest = rate * 5 ~/ 6;
      return;
    }
    _hope = 2 * rate;
    // In turns of a sample, of what is left after the turn that is made already.
    final shift = at / 4 * 2 * math.pi / _lookSize;
    if ((shift - _freq).abs() * rate * 2 / (2 * math.pi) < 40) return;
    _nco += 2 * shift;
    _freq = 0;
  }

  // ── 2: carrier and symbols ──────────────────────────────────────────

  static const double _bw = 0.0008, _alpha = 4 * 0.707 * _bw, _beta = 4 * _bw * _bw;
  double _phase = 0, _freq = 0;

  void _sample(double i, double q, bool works) {
    _power += 0.00002 * (i * i + q * q - _power);
    final g = _power <= 0 ? 0.0 : 1 / math.sqrt(_power / 2);
    i *= g;
    q *= g;
    if (!_locked) _keep(i, q);
    if (!works) return;
    final at = (_phase * _perTurn).toInt() & (_circle - 1);
    final s = _sin[at], c = _sin[at + _circle ~/ 4];
    final a = i * c + q * s, b = q * c - i * s;
    final e = _within((a > 0 ? b : -b) - (b > 0 ? a : -a), 1);
    _freq = _within(_freq + _beta * e, 0.13);
    _phase += _freq + _alpha * e;
    if (_phase > 2 * math.pi) _phase -= 2 * math.pi;
    if (_phase < 0) _phase += 2 * math.pi;
    _time(a, b);
  }

  static double _within(double v, double most) => v > most ? most : v < -most ? -most : v;

  late final double _step, _limit;
  double _i0 = 0, _i1 = 0, _i2 = 0, _i3 = 0, _q0 = 0, _q1 = 0, _q2 = 0, _q3 = 0;

  /// How far the next one lies behind [_i1].
  double _next = 1, _drift = 0;
  double _si1 = 0, _si2 = 0, _sq1 = 0, _sq2 = 0;
  bool _real = true;

  static double _between(double a, double b, double c, double d, double m) =>
      b + 0.5 * m * (c - a + m * (2 * a - 5 * b + 4 * c - d + m * (3 * (b - c) + d - a)));

  /// Two values a symbol; one is the middle of a symbol on one rail and the change
  /// between two on the other, in turn.
  void _time(double i, double q) {
    _i0 = _i1;
    _i1 = _i2;
    _i2 = _i3;
    _i3 = i;
    _q0 = _q1;
    _q1 = _q2;
    _q2 = _q3;
    _q3 = q;
    _next -= 1;
    while (_next < 1) {
      final yi = _between(_i0, _i1, _i2, _i3, _next), yq = _between(_q0, _q1, _q2, _q3, _next);
      final e = _within(_real ? _si1 * (_si2 - yi) : _sq1 * (_sq2 - yq), 1);
      _si2 = _si1;
      _si1 = yi;
      _sq2 = _sq1;
      _sq1 = yq;
      _drift = _within(_drift + 0.0001 * e, _limit);
      _next += _step + _drift + 0.02 * e;
      _symbol(_real ? yi : yq);
      _real = !_real;
    }
  }

  // ── 3: frames ───────────────────────────────────────────────────────

  final Float32List _soft = Float32List(8 * _frameSoft);

  /// How many are there, and from where a beginning is looked for.
  int _n = 0, _pos = _margin + 2;
  double _level = 1, _spread = 0, _quality = 0;
  bool _locked = false, _turned = false;
  int _missed = 0;
  static const double _enough = 0.75;
  static const int _patience = 4;

  static final Float64List _pattern = _encodedMark();

  void _symbol(double v) {
    final a = v.abs();
    _level += 0.0001 * (a - _level);
    _spread += 0.0001 * ((a - _level) * (a - _level) - _spread);
    _soft[_n++] = _level > 0 ? v / _level : 0;
    if (_n == _soft.length) _forget();
    if (_locked) {
      if (_n >= _pos - _transient + _frameSoft + _margin) _frame();
    } else if (_n & 2047 == 0) {
      _search();
    }
  }

  /// How like the beginning of a frame it is at [p], turned by a quarter or not: 1 is
  /// what it should be.
  double _like(int p, bool turned) {
    var even = 0.0, odd = 0.0;
    for (var k = 0; k < _patternLength; k += 2) {
      even += _pattern[k] * _soft[p + k];
      odd += _pattern[k + 1] * _soft[p + k + 1];
    }
    return (turned ? even - odd : even + odd).abs() / _patternLength;
  }

  void _search() {
    final end = _n - _frameSoft - _patternLength;
    for (; _pos < end; _pos++) {
      var even = 0.0, odd = 0.0;
      for (var k = 0; k < _patternLength; k += 2) {
        even += _pattern[k] * _soft[_pos + k];
        odd += _pattern[k + 1] * _soft[_pos + k + 1];
      }
      final straight = (even + odd).abs() / _patternLength, turned = (even - odd).abs() / _patternLength;
      if (straight < _enough && turned < _enough) continue;
      final t = turned > straight;
      if (_like(_pos + _frameSoft, t) < _enough) continue;
      _locked = true;
      _turned = t;
      _missed = 0;
      return;
    }
  }

  /// The one that begins at [_pos] is there to its end.
  void _frame() {
    final good = _like(_pos, _turned) >= _enough;
    _missed = good ? 0 : _missed + 1;
    final whole = _decode(_pos - _transient);
    if (whole != null) {
      frames++;
      _missed = 0;
      // Of a symbol without noise the spread is none.
      _quality = 10 * math.log(_level * _level / math.max(_spread, 1e-9)) / math.ln10;
      onFrame(whole);
    } else {
      broken++;
    }
    if (_missed > _patience) {
      _locked = false;
      _pos = _pos - _patience * _frameSoft + 1;
      if (_pos < _margin + 2) _pos = _margin + 2;
      _looked = 0;
      _ready = false;
      _hope = 3 * rate;
      return;
    }
    _pos += _frameSoft;
  }

  /// The older half is not needed any more.
  void _forget() {
    const gone = 3 * _frameSoft;
    _soft.setRange(0, _n - gone, _soft, gone);
    _n -= gone;
    _pos -= gone;
    if (_pos < _margin + 2) _pos = _margin + 2;
  }

  // ── 4: correction ───────────────────────────────────────────────────

  Uint8List? _decode(int start) {
    const bits = _frameSoft ~/ 2, all = bits + _margin;
    final from = start - _margin;
    if (from < 0) return null;
    for (var k = 0; k < 2 * all; k++) {
      final v = (_soft[from + k] * 48).round().clamp(-127, 127);
      _hard[k] = _turned && k.isOdd ? -v : v;
    }
    viterbi(_hard, all, _bits);
    final out = Uint8List(1024);
    var was = _bits[_margin ~/ 2 - 1];
    for (var k = 0; k < bits; k++) {
      final b = _bits[_margin ~/ 2 + k];
      if (b != was) out[k >> 3] |= 128 >> (k & 7);
      was = b;
    }
    for (var k = 0; k < 1020; k++) {
      out[4 + k] ^= _noise[k % 255];
    }
    final word = Uint8List(255);
    for (var c = 0; c < 4; c++) {
      for (var k = 0; k < 255; k++) {
        word[k] = out[4 + 4 * k + c];
      }
      if (ReedSolomon.correct(word) < 0) return null;
      for (var k = 0; k < 223; k++) {
        out[4 + 4 * k + c] = word[k];
      }
    }
    return Uint8List.sublistView(out, 4, 896);
  }

  final Int32List _hard = Int32List(_frameSoft + 2 * _margin);
  final Uint8List _bits = Uint8List(_frameSoft ~/ 2 + _margin);

  /// The sequence every frame is mixed with (CCSDS).
  static final Uint8List _noise = () {
    final out = Uint8List(255);
    var r = 0xff;
    for (var k = 0; k < 2040; k++) {
      out[k >> 3] |= (r >> 7) << (7 - (k & 7));
      final b = (r >> 7 ^ r >> 4 ^ r >> 2 ^ r) & 1;
      r = (r << 1 | b) & 0xff;
    }
    return out;
  }();

  /// The mark 1ACFFC1D as it is on the air, without what the frame before decides.
  static Float64List _encodedMark() {
    final bits = Uint8List(32);
    var last = 0;
    for (var k = 0; k < 32; k++) {
      last ^= 0x1acffc1d >> (31 - k) & 1;
      bits[k] = last;
    }
    final all = encode(bits);
    return Float64List.fromList([for (var k = _transient; k < 64; k++) 2.0 * all[k] - 1]);
  }

  /// The code of the signal, as it is sent: two for every bit. For the mark and for tests.
  static Uint8List encode(Uint8List bits) {
    final out = Uint8List(2 * bits.length);
    var r = 0;
    for (var k = 0; k < bits.length; k++) {
      r = (r << 1 | bits[k]) & 127;
      out[2 * k] = _odd(r & 0x4f);
      out[2 * k + 1] = _odd(r & 0x6d);
    }
    return out;
  }

  static int _odd(int v) {
    v ^= v >> 4;
    return 0x6996 >> (v & 15) & 1;
  }

  // For each state: what it is sent as when it came from the lower of the two before
  // it; from the upper one both are the other way round.
  static final Int32List _one = Int32List.fromList([for (var s = 0; s < 64; s++) _odd(s & 0x4f) == 1 ? 1 : -1]);
  static final Int32List _two = Int32List.fromList([for (var s = 0; s < 64; s++) _odd(s & 0x6d) == 1 ? 1 : -1]);
  static final Int32List _ma = Int32List(64), _mb = Int32List(64);
  static Uint8List _from = Uint8List(0);

  /// The most likely [n] bits behind [soft], two values for each.
  static void viterbi(Int32List soft, int n, Uint8List out) {
    if (_from.length < 64 * n) _from = Uint8List(64 * n);
    var m = _ma..fillRange(0, 64, 0), next = _mb;
    final from = _from, one = _one, two = _two;
    for (var t = 0; t < n; t++) {
      final a = soft[2 * t], b = soft[2 * t + 1], base = 64 * t;
      for (var s = 0; s < 64; s++) {
        // The seventh bit is in both codes: from the upper state both turn round.
        final g = a * one[s] + b * two[s];
        final x = m[s >> 1] + g, y = m[s >> 1 | 32] - g;
        if (y > x) {
          next[s] = y;
          from[base + s] = 32;
        } else {
          next[s] = x;
          from[base + s] = 0;
        }
      }
      final o = m;
      m = next;
      next = o;
    }
    var s = 0;
    for (var k = 1; k < 64; k++) {
      if (m[k] > m[s]) s = k;
    }
    for (var t = n - 1; t >= 0; t--) {
      out[t] = s & 1;
      s = s >> 1 | from[64 * t + s];
    }
  }
}

/// Reed-Solomon (255, 223) as CCSDS has it, in the ordinary basis.
class ReedSolomon {
  static const int _roots = 32, _first = 112, _skip = 11;
  static final Uint8List _exp = Uint8List(510), _log = Uint8List(256);
  static final bool _made = () {
    var x = 1;
    for (var k = 0; k < 255; k++) {
      _exp[k] = _exp[k + 255] = x;
      _log[x] = k;
      x <<= 1;
      if (x > 255) x ^= 0x187;
    }
    return true;
  }();

  static int _mul(int a, int b) => a == 0 || b == 0 ? 0 : _exp[_log[a] + _log[b]];
  static int _inv(int a) => _exp[(255 - _log[a]) % 255];
  static int _pow(int e) => _exp[(_skip * e) % 255];

  static bool _check(Uint8List w, Uint8List syndrome) {
    var any = 0;
    for (var j = 0; j < _roots; j++) {
      final r = _log[_pow(_first + j)];
      var s = 0;
      for (var k = 0; k < 255; k++) {
        s = (s == 0 ? 0 : _exp[_log[s] + r]) ^ w[k];
      }
      syndrome[j] = s;
      any |= s;
    }
    return any == 0;
  }

  /// Corrects [w] in place. How many bytes were wrong, -1 when there were too many.
  static int correct(Uint8List w) {
    // Not in an assert: a build for release leaves those out, and the tables empty.
    if (!_made) return -1;
    final s = Uint8List(_roots);
    if (_check(w, s)) return 0;
    var at = Uint8List(2 * _roots + 2)..[0] = 1, was = Uint8List(2 * _roots + 2)..[0] = 1;
    var degree = 0, gap = 1, last = 1;
    for (var r = 0; r < _roots; r++) {
      var d = s[r];
      for (var k = 1; k <= degree; k++) {
        d ^= _mul(at[k], s[r - k]);
      }
      if (d == 0) {
        gap++;
        continue;
      }
      final f = _mul(d, _inv(last)), now = Uint8List.fromList(at);
      for (var k = 0; k + gap < now.length; k++) {
        now[k + gap] ^= _mul(f, was[k]);
      }
      if (2 * degree <= r) {
        degree = r + 1 - degree;
        was = at;
        last = d;
        gap = 1;
      } else {
        gap++;
      }
      at = now;
    }
    if (degree == 0 || degree > _roots ~/ 2 || at[degree] == 0) return -1;
    final omega = Uint8List(_roots);
    for (var k = 0; k < _roots; k++) {
      for (var j = 0; j <= degree && k + j < _roots; j++) {
        omega[k + j] ^= _mul(s[k], at[j]);
      }
    }
    var found = 0;
    final fixed = Uint8List.fromList(w);
    for (var d = 0; d < 255; d++) {
      final x = _inv(_pow(d));
      var v = 0, slope = 0, over = 0;
      for (var k = degree; k >= 0; k--) {
        v = _mul(v, x) ^ at[k];
      }
      if (v != 0) continue;
      found++;
      for (var k = degree; k >= 1; k--) {
        slope = _mul(slope, x) ^ (k.isOdd ? at[k] : 0);
      }
      if (slope == 0) return -1;
      for (var k = _roots - 1; k >= 0; k--) {
        over = _mul(over, x) ^ omega[k];
      }
      // The power of the place, to one less the first root.
      fixed[254 - d] ^= _mul(_mul(_exp[(_skip * d * (1 - _first)) % 255], over), _inv(slope));
    }
    if (found != degree || !_check(fixed, s)) return -1;
    w.setAll(0, fixed);
    return found;
  }
}

/// The spectrum of [re] and [im], in place; as many as a power of two.
void fourier(Float64List re, Float64List im) {
  final n = re.length;
  for (var i = 1, j = 0; i < n; i++) {
    var bit = n >> 1;
    for (; j & bit != 0; bit >>= 1) {
      j ^= bit;
    }
    j ^= bit;
    if (i < j) {
      final a = re[i], b = im[i];
      re[i] = re[j];
      im[i] = im[j];
      re[j] = a;
      im[j] = b;
    }
  }
  for (var size = 2; size <= n; size <<= 1) {
    final half = size >> 1, turn = -2 * math.pi / size;
    for (var k = 0; k < half; k++) {
      final c = math.cos(turn * k), s = math.sin(turn * k);
      for (var i = k; i < n; i += size) {
        final j = i + half;
        final a = re[j] * c - im[j] * s, b = re[j] * s + im[j] * c;
        re[j] = re[i] - a;
        im[j] = im[i] - b;
        re[i] += a;
        im[i] += b;
      }
    }
  }
}
