/*
 * The way of the `xprs` command over Reticulum (app/docs/plan-ssh.md, F): a
 * small leaf node that enters the network at a hub's `/rns` (the door the
 * browsers use), opens a link to a station and gives an [SshLine] on the
 * link's channel. The station's half is services/terminal/terminal_rns.dart.
 *
 * The station may be the hub itself, or any station the hub finds by its
 * callsign: one at home with no open port is reached too. Whoever answers
 * for a callsign proves it first (/xprs/prove): the hub in the middle cannot
 * stand in for it.
 */
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart';

import '../../station/ssh/ssh_client_io.dart';
import '../../station/station_api.dart' show stationProofFault;
import '../terminal_rns.dart';

/// Why there is no line; [why] is a sentence without its end.
class XprsRnsFault implements Exception {
  final String why;
  const XprsRnsFault(this.why);
  @override
  String toString() => why;
}

/// A link to a station, proven when it was named by its callsign.
class XprsRnsLink {
  XprsRnsLink._(this._ws, this._gw, this.link, this.call);
  final WebSocket _ws;
  final RnsGatewayClient _gw;
  final RnsRequestClient link;

  /// The station at the other end.
  final String call;

  /// The way into the network is gone.
  void Function()? onLost;

  static String _hex(Uint8List b) =>
      b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

  /// A link to station [call], or to the hub's own when it is empty. Throws
  /// [XprsRnsFault].
  static Future<XprsRnsLink> open(Uri hub, {String call = ''}) async {
    final name = hub.host;
    final WebSocket ws;
    try {
      ws = await WebSocket.connect('$hub',
              customClient: HttpClient()
                ..connectionTimeout = const Duration(seconds: 8))
          .timeout(const Duration(seconds: 10));
    } on Object {
      throw XprsRnsFault('$name does not answer over Reticulum');
    }
    final gw = RnsGatewayClient(ws.add);
    XprsRnsLink? made;
    final answers = <String, Completer<Map<String, dynamic>>>{};
    ws.listen((m) {
      if (m is List<int>) {
        unawaited(gw.onFrame(Uint8List.fromList(m)));
      } else if (m is String) {
        try {
          final j = jsonDecode(m) as Map<String, dynamic>;
          final c = answers.remove('${j['op']}');
          if (c != null) c.complete(j);
        } catch (_) {
          // Not one of ours.
        }
      }
    }, onDone: () => made?._lost(), onError: (Object _) => made?._lost());
    Future<Map<String, dynamic>> ask(Map<String, Object?> q, String op) {
      final c = answers[op] = Completer();
      ws.add(jsonEncode(q));
      // Finding a station elsewhere takes the hub up to twelve seconds.
      return c.future.timeout(const Duration(seconds: 15),
          onTimeout: () => throw XprsRnsFault('$name does not answer'));
    }

    try {
      final own = '${(await ask({'op': 'hello'}, 'gateway'))['station'] ?? ''}'
          .toUpperCase();
      final c = call.isEmpty ? own : call.toUpperCase();
      final r = await ask({'op': 'resolve', 'call': c}, 'resolved');
      final key = r['rns'];
      if (key is! String || !RegExp(r'^[0-9a-f]{128}$').hasMatch(key)) {
        throw XprsRnsFault('$name does not know where $c is');
      }
      final link = gw.client(RnsIdentity.fromPublicKey(Uint8List.fromList([
        for (var i = 0; i < 128; i += 2)
          int.parse(key.substring(i, i + 2), radix: 16)
      ])));
      if (!await link.open(timeout: const Duration(seconds: 15))) {
        throw XprsRnsFault('$c does not answer');
      }
      // The certificate of the hub says it is the hub; for a callsign only
      // its own key does.
      if (call.isNotEmpty) {
        final rnd = Random.secure();
        final nonce = [for (var i = 0; i < 8; i++) rnd.nextInt(256)]
            .map((b) => b.toRadixString(16).padLeft(2, '0'))
            .join();
        final fault = stationProofFault(
            await link.request('/xprs/prove', nonce,
                timeout: const Duration(seconds: 15)),
            c,
            nonce,
            _hex(link.linkId!));
        if (fault != null) throw XprsRnsFault('$c did not prove itself: $fault');
      }
      return made = XprsRnsLink._(ws, gw, link, c);
    } on Object {
      unawaited(ws.close());
      rethrow;
    }
  }

  /// The way in broke: what waits for an answer is told.
  void _lost() {
    _gw.drop(link);
    onLost?.call();
  }

  void close() {
    _gw.drop(link);
    unawaited(_ws.close());
  }
}

/// The terminal door of a station, on the channel of a link to it.
class XprsRnsLine implements SshLine {
  XprsRnsLine._(this._link, this._ch);
  final XprsRnsLink _link;
  final RnsChannel _ch;
  final List<Uint8List> _early = [];
  void Function(Uint8List)? _onBytes;
  void Function()? _onGone;
  bool _gone = false;

  /// A line to station [call], or to the hub's own when it is empty. Throws
  /// [XprsRnsFault].
  static Future<XprsRnsLine> open(Uri hub, {String call = ''}) async {
    final link = await XprsRnsLink.open(hub, call: call);
    try {
      final c = link.call;
      final ch = link.link.channel;
      if (ch == null) throw XprsRnsFault('$c does not answer');
      final l = XprsRnsLine._(link, ch);
      link.onLost = l._lost;
      ch
        ..onData = l._data
        ..onClosed = l._lost;
      // Twice: one answer may be lost, and asking again changes nothing.
      const wait = Duration(seconds: 4);
      final yes =
          await link.link.request(TerminalRns.path, null, timeout: wait) ??
              await link.link.request(TerminalRns.path, null, timeout: wait);
      if (yes != true) {
        throw XprsRnsFault(yes == TerminalRns.full
            ? 'All places at $c are taken'
            : '$c has no terminal over Reticulum');
      }
      return l;
    } on Object {
      link.close();
      rethrow;
    }
  }

  void _data(int stream, Uint8List bytes, bool end) {
    if (stream != TerminalRns.stream) return;
    if (bytes.isNotEmpty) {
      final f = _onBytes;
      f == null ? _early.add(bytes) : f(bytes);
    }
    if (end) _lost();
  }

  void _lost() {
    if (_gone) return;
    _gone = true;
    _onGone?.call();
    _link.close();
  }

  @override
  void listen(void Function(Uint8List bytes) onBytes, void Function() onGone) {
    _onBytes = onBytes;
    _onGone = onGone;
    _early
      ..forEach(onBytes)
      ..clear();
    if (_gone) onGone();
  }

  @override
  void send(Uint8List bytes) => _ch.write(TerminalRns.stream, bytes);

  @override
  void hangUp() {
    unawaited(_ch.settled(const Duration(seconds: 1)).whenComplete(_lost));
  }
}
