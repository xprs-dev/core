/// The DNS questions mail needs and the platform does not answer: MX and
/// TXT (and A / AAAA beside them), asked of the machine own resolver
/// (`/etc/resolv.conf`) over UDP, over TCP when the answer is cut (RFC 1035,
/// RFC 5966).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

/// No answer could be had: try later. A name that does not exist is an
/// empty answer, not this.
class EmailDnsUnavailable implements Exception {
  const EmailDnsUnavailable(this.name);
  final String name;
  @override
  String toString() => 'no DNS answer for $name';
}

class EmailDns {
  EmailDns({this.servers, this.port = 53, this.timeout = const Duration(seconds: 5)});

  /// Resolvers to ask; those of the machine when null.
  final List<String>? servers;
  final int port;
  final Duration timeout;

  static const int _a = 1, _mx = 15, _txt = 16, _aaaa = 28;
  static final Random _rng = Random.secure();

  /// `(preference, host)`, the preferred first. A host of `''` is the null
  /// MX of RFC 7505: the domain takes no mail.
  Future<List<(int, String)>> mx(String name) async {
    final rows = await _ask(name, _mx);
    final out = _read(name, () => [
          for (final (m, at, _) in rows)
            ((m[at] << 8) | m[at + 1], _name(m, at + 2).$1)
        ]);
    return out..sort((a, b) => a.$1.compareTo(b.$1));
  }

  Future<List<String>> txt(String name) async {
    final rows = await _ask(name, _txt);
    return _read(name,
        () => [for (final (m, at, len) in rows) _strings(m, at, len)]);
  }

  /// A record that cannot be read is no answer, not an error of ours.
  static T _read<T>(String name, T Function() f) {
    try {
      return f();
    } catch (_) {
      throw EmailDnsUnavailable(name);
    }
  }

  Future<List<InternetAddress>> a(String name) => _addresses(name, _a, 4);
  Future<List<InternetAddress>> aaaa(String name) => _addresses(name, _aaaa, 16);

  Future<List<InternetAddress>> _addresses(String name, int type, int n) async => [
        for (final (m, at, len) in await _ask(name, type))
          if (len == n)
            InternetAddress.fromRawAddress(
                Uint8List.fromList(m.sublist(at, at + n)))
      ];

  static String _strings(Uint8List m, int at, int len) {
    final b = StringBuffer();
    var i = at;
    while (i < at + len) {
      final n = m[i++];
      b.write(latin1.decode(m.sublist(i, i + n)));
      i += n;
    }
    return b.toString();
  }

  Future<List<String>> _servers() async {
    final given = servers;
    if (given != null) return given;
    try {
      final out = [
        for (final l in await File('/etc/resolv.conf').readAsLines())
          if (l.trim().startsWith('nameserver'))
            l.trim().split(RegExp(r'\s+')).last
      ];
      if (out.isNotEmpty) return out.take(3).toList();
    } catch (_) {}
    return const ['127.0.0.1'];
  }

  Future<List<(Uint8List, int, int)>> _ask(String name, int type) async {
    final q = _question(name, type);
    if (q == null) return const [];
    for (var round = 0; round < 2; round++) {
      for (final s in await _servers()) {
        try {
          final server = InternetAddress(s);
          var r = await _udp(server, q);
          if (r != null && (r[2] & 0x02) != 0) r = await _tcp(server, q);
          if (r == null) continue;
          final code = r[3] & 0x0f;
          if (code == 3) return const []; // no such name
          if (code != 0) continue;
          return _answers(r, type);
        } catch (_) {
          // The next resolver, or the next round.
        }
      }
    }
    throw EmailDnsUnavailable(name);
  }

  static Uint8List? _question(String name, int type) {
    final b = BytesBuilder();
    b.add([_rng.nextInt(256), _rng.nextInt(256), 1, 0, 0, 1, 0, 0, 0, 0, 0, 0]);
    final n = name.endsWith('.') ? name.substring(0, name.length - 1) : name;
    if (n.isEmpty || n.length > 253) return null;
    for (final label in n.split('.')) {
      final l = latin1.encode(label);
      if (l.isEmpty || l.length > 63) return null;
      b
        ..addByte(l.length)
        ..add(l);
    }
    b.add([0, type >> 8, type & 255, 0, 1]);
    return b.takeBytes();
  }

  /// The answer to THIS question: its id, and the question repeated.
  static bool _matches(Uint8List q, Uint8List r) {
    if (r.length < q.length || r[0] != q[0] || r[1] != q[1]) return false;
    if ((r[2] & 0x80) == 0) return false;
    return latin1.decode(r.sublist(12, q.length)).toLowerCase() ==
        latin1.decode(q.sublist(12)).toLowerCase();
  }

  Future<Uint8List?> _udp(InternetAddress server, Uint8List q) async {
    final s = await RawDatagramSocket.bind(
        server.type == InternetAddressType.IPv6
            ? InternetAddress.anyIPv6
            : InternetAddress.anyIPv4,
        0);
    final got = Completer<Uint8List?>();
    final sub = s.listen((e) {
      if (e != RawSocketEvent.read) return;
      final d = s.receive();
      if (d == null || got.isCompleted) return;
      if (d.port == port &&
          d.address.address == server.address &&
          _matches(q, d.data)) {
        got.complete(d.data);
      }
    }, onError: (_) {
      if (!got.isCompleted) got.complete(null);
    });
    try {
      s.send(q, server, port);
      return await got.future.timeout(timeout, onTimeout: () => null);
    } finally {
      await sub.cancel();
      s.close();
    }
  }

  Future<Uint8List?> _tcp(InternetAddress server, Uint8List q) async {
    final s = await Socket.connect(server, port, timeout: timeout);
    try {
      s.add([q.length >> 8, q.length & 255, ...q]);
      final b = BytesBuilder();
      await for (final c in s.timeout(timeout)) {
        b.add(c);
        final all = b.toBytes();
        if (all.length < 2) continue;
        final n = (all[0] << 8) | all[1];
        if (all.length < n + 2) continue;
        final r = Uint8List.sublistView(all, 2, n + 2);
        return _matches(q, r) ? r : null;
      }
      return null;
    } finally {
      s.destroy();
    }
  }

  static List<(Uint8List, int, int)> _answers(Uint8List m, int type) {
    final out = <(Uint8List, int, int)>[];
    var at = 12;
    for (var i = (m[4] << 8) | m[5]; i > 0; i--) {
      at = _name(m, at).$2 + 4;
    }
    for (var i = (m[6] << 8) | m[7]; i > 0; i--) {
      at = _name(m, at).$2;
      final t = (m[at] << 8) | m[at + 1];
      final len = (m[at + 8] << 8) | m[at + 9];
      at += 10;
      if (at + len > m.length) break;
      if (t == type) out.add((m, at, len));
      at += len;
    }
    return out;
  }

  /// The name at [at], lower case, and where it ends.
  static (String, int) _name(Uint8List m, int at) {
    final labels = <String>[];
    var i = at;
    int? end;
    for (var hops = 0; hops < 128; hops++) {
      final n = m[i];
      if (n == 0) return (labels.join('.').toLowerCase(), end ?? i + 1);
      if (n >= 0xc0) {
        end ??= i + 2;
        i = ((n & 0x3f) << 8) | m[i + 1];
        continue;
      }
      labels.add(latin1.decode(m.sublist(i + 1, i + 1 + n)));
      i += n + 1;
    }
    throw const FormatException('DNS name');
  }
}
