/*
 * mqtt_client_io — the smallest MQTT 3.1.1 subscriber that does the job.
 *
 * CONNECT, SUBSCRIBE at QoS 0, read PUBLISH, answer the broker's keepalive.
 * Nothing is published. The listener (xprs_mqtt_listener_io.dart) is the one
 * user, on Meshtastic's broker; no package does this without pulling in more
 * than it.
 *
 * Event-driven: data arrives on the socket's own stream. The two timers are
 * the protocol's keepalive (a PINGREQ every [keepAlive], 90 s, never under a
 * minute) and a one-shot reconnect that is armed only while the connection is
 * down, doubling from 5 s to 10 min.
 */

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'dart:convert';

typedef MqttPublishHandler = void Function(String topic, Uint8List payload);

class MqttSubscriber {
  MqttSubscriber({
    required this.host,
    this.port = 1883,
    required this.username,
    required this.password,
    required this.topics,
    required this.onPublish,
    this.onState,
    String? clientId,
    this.keepAlive = const Duration(seconds: 90),
  }) : clientId = clientId ?? 'xprs-${DateTime.now().microsecondsSinceEpoch}';

  final String host;
  final int port;
  final String username;
  final String password;
  final List<String> topics;
  final MqttPublishHandler onPublish;

  /// "connected", or "down: " and why: for the log and the status.
  final void Function(String state)? onState;
  final String clientId;
  final Duration keepAlive;

  Socket? _sock;
  StreamSubscription<Uint8List>? _sub;
  Timer? _ping;
  Timer? _retry;
  Duration _backoff = const Duration(seconds: 5);
  bool _stopped = true;
  final BytesBuilder _in = BytesBuilder(copy: false);

  bool get connected => _sock != null;

  void start() {
    if (!_stopped) return;
    _stopped = false;
    _connect();
  }

  Future<void> stop() async {
    _stopped = true;
    _retry?.cancel();
    _retry = null;
    await _close('stopped');
  }

  Future<void> _connect() async {
    if (_stopped) return;
    try {
      final s = await Socket.connect(host, port,
          timeout: const Duration(seconds: 20));
      if (_stopped) {
        s.destroy();
        return;
      }
      _sock = s;
      _in.clear();
      _sub = s.listen(_onData,
          onError: (Object e) => _down('socket error: $e'),
          onDone: () => _down('closed by the broker'),
          cancelOnError: true);
      s.add(_connectPacket());
    } catch (e) {
      _down('connect failed: $e');
    }
  }

  Uint8List _connectPacket() {
    final vh = BytesBuilder()
      ..add(_str('MQTT'))
      ..addByte(4) // 3.1.1
      ..addByte(0xC2) // username, password, clean session
      ..add(_u16(keepAlive.inSeconds));
    final pl = BytesBuilder()
      ..add(_str(clientId))
      ..add(_str(username))
      ..add(_str(password));
    return _packet(0x10, [...vh.toBytes(), ...pl.toBytes()]);
  }

  void _onData(Uint8List chunk) {
    _in.add(chunk);
    var buf = _in.takeBytes();
    var off = 0;
    while (true) {
      if (buf.length - off < 2) break;
      var mult = 1, len = 0, i = off + 1, ok = false;
      while (i < buf.length && i < off + 5) {
        final d = buf[i++];
        len += (d & 0x7f) * mult;
        mult *= 128;
        if (d & 0x80 == 0) {
          ok = true;
          break;
        }
      }
      if (!ok) break;
      if (buf.length - i < len) break;
      _onPacket(buf[off], Uint8List.sublistView(buf, i, i + len));
      off = i + len;
    }
    if (off < buf.length) _in.add(Uint8List.sublistView(buf, off));
  }

  void _onPacket(int header, Uint8List body) {
    switch (header >> 4) {
      case 2: // CONNACK
        if (body.length >= 2 && body[1] == 0) {
          _backoff = const Duration(seconds: 5);
          _subscribe();
          _ping?.cancel();
          _ping = Timer.periodic(keepAlive, (_) => _send(_packet(0xC0, const [])));
          onState?.call('connected');
        } else {
          _down('refused, code ${body.length >= 2 ? body[1] : -1}');
        }
      case 3: // PUBLISH (QoS 0 only: we subscribe at 0)
        if (body.length < 2) return;
        final tl = (body[0] << 8) | body[1];
        if (body.length < 2 + tl) return;
        final topic = utf8.decode(body.sublist(2, 2 + tl), allowMalformed: true);
        final qos = (header >> 1) & 3;
        final start = 2 + tl + (qos > 0 ? 2 : 0);
        if (start > body.length) return;
        try {
          onPublish(topic, Uint8List.sublistView(body, start));
        } catch (_) {}
      default: // SUBACK, PINGRESP: nothing to do
        break;
    }
  }

  /// Publish [payload] on [topic] at QoS 0. False while not connected.
  bool publish(String topic, Uint8List payload) {
    if (_sock == null) return false;
    _send(_packet(0x30, [..._str(topic), ...payload]));
    return true;
  }

  void _subscribe() {
    final b = BytesBuilder()..add(_u16(1));
    for (final t in topics) {
      b
        ..add(_str(t))
        ..addByte(0);
    }
    _send(_packet(0x82, b.toBytes()));
  }

  void _send(Uint8List p) {
    try {
      _sock?.add(p);
    } catch (e) {
      _down('send failed: $e');
    }
  }

  void _down(String why) {
    _close(why);
    if (_stopped || _retry != null) return;
    final wait = _backoff;
    _backoff = _backoff * 2 > const Duration(minutes: 10)
        ? const Duration(minutes: 10)
        : _backoff * 2;
    _retry = Timer(wait, () {
      _retry = null;
      _connect();
    });
  }

  Future<void> _close(String why) async {
    _ping?.cancel();
    _ping = null;
    final s = _sock;
    _sock = null;
    await _sub?.cancel();
    _sub = null;
    if (s != null) {
      try {
        s.destroy();
      } catch (_) {}
      onState?.call('down: $why');
    }
  }

  static Uint8List _packet(int header, List<int> body) {
    final b = BytesBuilder()..addByte(header);
    var n = body.length;
    do {
      var d = n % 128;
      n ~/= 128;
      if (n > 0) d |= 0x80;
      b.addByte(d);
    } while (n > 0);
    b.add(body);
    return b.toBytes();
  }

  static List<int> _u16(int v) => [(v >> 8) & 0xff, v & 0xff];

  static List<int> _str(String s) {
    final b = utf8.encode(s);
    return [..._u16(b.length), ...b];
  }
}
