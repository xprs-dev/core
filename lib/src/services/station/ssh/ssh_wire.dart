/*
 * The SSH wire types (RFC 4251 section 5): bytes, booleans, uint32,
 * strings, mpints and name-lists, read and written.
 */
import 'dart:convert';
import 'dart:typed_data';

class SshWriter {
  final BytesBuilder _b = BytesBuilder(copy: false);

  void byte(int v) => _b.addByte(v & 0xff);
  void boolean(bool v) => byte(v ? 1 : 0);

  void uint32(int v) {
    _b.add([(v >> 24) & 0xff, (v >> 16) & 0xff, (v >> 8) & 0xff, v & 0xff]);
  }

  void raw(List<int> v) => _b.add(v);

  void string(List<int> v) {
    uint32(v.length);
    _b.add(v);
  }

  void text(String s) => string(utf8.encode(s));
  void names(List<String> n) => text(n.join(','));

  /// An unsigned big-endian magnitude as an mpint: leading zeros dropped,
  /// a zero byte added when the top bit is set.
  void mpintBytes(List<int> magnitude) {
    var i = 0;
    while (i < magnitude.length && magnitude[i] == 0) {
      i++;
    }
    final m = magnitude.sublist(i);
    if (m.isNotEmpty && (m[0] & 0x80) != 0) {
      uint32(m.length + 1);
      _b.addByte(0);
      _b.add(m);
    } else {
      string(m);
    }
  }

  Uint8List bytes() => _b.toBytes();
}

class SshFormatException implements Exception {
  final String what;
  const SshFormatException(this.what);
  @override
  String toString() => 'SshFormatException: $what';
}

class SshReader {
  final Uint8List _d;
  int _o;
  SshReader(this._d, [this._o = 0]);

  bool get done => _o >= _d.length;
  int get offset => _o;

  void _need(int n) {
    if (_o + n > _d.length) throw const SshFormatException('short packet');
  }

  int byte() {
    _need(1);
    return _d[_o++];
  }

  bool boolean() => byte() != 0;

  int uint32() {
    _need(4);
    final v = (_d[_o] << 24) | (_d[_o + 1] << 16) | (_d[_o + 2] << 8) | _d[_o + 3];
    _o += 4;
    return v;
  }

  Uint8List string() {
    final n = uint32();
    _need(n);
    final v = Uint8List.sublistView(_d, _o, _o + n);
    _o += n;
    return v;
  }

  String text() => utf8.decode(string(), allowMalformed: true);
  List<String> names() {
    final t = text();
    return t.isEmpty ? const [] : t.split(',');
  }

  /// An mpint as its unsigned magnitude (positive values only).
  BigInt mpint() {
    final b = string();
    var v = BigInt.zero;
    for (final x in b) {
      v = (v << 8) | BigInt.from(x);
    }
    return v;
  }

  Uint8List rest() => Uint8List.sublistView(_d, _o);
}
