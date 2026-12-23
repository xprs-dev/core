/*
 * The Telegram link on a worker isolate of its own (`tg-link`), the one
 * long-lived worker shape of performance.md 8.1: a handshake, tagged lists,
 * calls answered by number, an exit listener that fails what was in flight.
 *
 * Main -> worker:  [id, op, args]          (id 0: no answer wanted)
 * Worker -> main:  ['r', id, result] | ['e', id, message, rpc]
 *                  ['ev', event]  (TgLinkMessage, TgLinkPeers, ...)
 *                  ['part', id, TransferableTypedData]  (a download's piece;
 *                  the worker waits for ['ack'] before the next one, so at
 *                  most one 512 KiB piece is in flight)
 *                  ['log', line]
 */
import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:mtproto/mtproto.dart';

import '../../log_service.dart';
import 'telegram_connect.dart';
import 'telegram_engine.dart';
import 'telegram_link.dart';

/// A link whose client runs on the `tg-link` worker; null when it could not
/// start.
Future<TelegramLink?> spawnTelegramLink(AppInfo info) async {
  final port = ReceivePort('tg-link');
  final exit = ReceivePort();
  final link = _WorkerLink(port, exit);
  try {
    link._isolate = await Isolate.spawn(_entry, [port.sendPort, info],
        debugName: 'tg-link', onExit: exit.sendPort);
  } catch (e) {
    port.close();
    exit.close();
    LogService.instance.add('Telegram: the worker did not start: $e');
    return null;
  }
  return link._ready.future.timeout(const Duration(seconds: 20), onTimeout: () {
    link._died('did not answer');
    return null;
  });
}

class _WorkerLink implements TelegramLink {
  _WorkerLink(this._in, this._exit) {
    _in.listen(_onMessage);
    _exit.listen((_) => _died('stopped'));
  }

  final ReceivePort _in, _exit;
  final Completer<_WorkerLink?> _ready = Completer();
  final _events = StreamController<Object>.broadcast();
  final Map<int, Completer<Object?>> _calls = {};
  final Map<int, Future<bool> Function(Uint8List)> _parts = {};
  Isolate? _isolate;
  SendPort? _to;
  int _next = 1;
  bool _alive = true;

  @override
  Stream<Object> get events => _events.stream;

  void _onMessage(Object? m) {
    if (m is SendPort) {
      _to = m;
      if (!_ready.isCompleted) _ready.complete(this);
      return;
    }
    if (m is! List || m.isEmpty) return;
    switch (m[0]) {
      case 'r':
        _parts.remove(m[1]);
        _calls.remove(m[1])?.complete(m[2]);
      case 'e':
        _parts.remove(m[1]);
        _calls
            .remove(m[1])
            ?.completeError(TelegramLinkError('${m[2]}', rpc: m[3] == true));
      case 'ev':
        _events.add(m[1] as Object);
      case 'part':
        final id = m[1] as int;
        final bytes = (m[2] as TransferableTypedData).materialize().asUint8List();
        final onPart = _parts[id];
        if (onPart == null) {
          _send(0, 'ack', [id, false]);
          return;
        }
        onPart(bytes).then((ok) => _send(0, 'ack', [id, ok]),
            onError: (Object _) => _send(0, 'ack', [id, false]));
      case 'log':
        LogService.instance.add('${m[1]}');
    }
  }

  void _died(String why) {
    if (!_alive) return;
    _alive = false;
    for (final c in _calls.values) {
      if (!c.isCompleted) {
        c.completeError(TelegramLinkError('the Telegram worker $why'));
      }
    }
    _calls.clear();
    _parts.clear();
    if (!_ready.isCompleted) _ready.complete(null);
    _events.add(TgLinkGone(why));
    _in.close();
    _exit.close();
  }

  void _send(int id, String op, List<Object?> args) {
    if (_alive && _to != null) _to!.send([id, op, args]);
  }

  Future<T> _call<T>(String op, [List<Object?> args = const []]) {
    if (!_alive || _to == null) {
      return Future.error(TelegramLinkError('the Telegram worker stopped'));
    }
    final id = _next++;
    final c = Completer<Object?>();
    _calls[id] = c;
    _send(id, op, args);
    return c.future.then((v) => v as T);
  }

  @override
  Future<void> connect({String? session, String? peers, int homeDc = 2}) =>
      _call('connect', [session, peers, homeDc]);
  @override
  Future<LoginStep> qrLogin() => _call('qrLogin');
  @override
  Future<String> sendCode(String phone) => _call('sendCode', [phone]);
  @override
  Future<LoginStep> signIn(String code) => _call('signIn', [code]);
  @override
  Future<LoginStep> checkPassword(String password) =>
      _call('checkPassword', [password]);
  @override
  Future<int?> start() => _call('start');
  @override
  void setShown(Set<String> keys) => _send(0, 'setShown', [keys.toList()]);
  @override
  Future<List<TgPeer>> contacts() =>
      _call<List<Object?>>('contacts').then((l) => l.cast<TgPeer>());
  @override
  Future<List<(TgPeer, TgMessage?)>> dialogs({int limit = 100}) =>
      _call<List<Object?>>('dialogs', [limit])
          .then((l) => l.cast<(TgPeer, TgMessage?)>());
  @override
  Future<List<TgMessage>> history(String chat, {int limit = 30, int? topic}) =>
      _call<List<Object?>>('history', [chat, limit, topic])
          .then((l) => l.cast<TgMessage>());
  @override
  Future<int?> send(String chat, String text, {int? replyTo, int? topic}) =>
      _call('send', [chat, text, replyTo, topic]);
  @override
  Future<void> react(String chat, int msg, String emoji) =>
      _call('react', [chat, msg, emoji]);
  @override
  Future<Uint8List?> photo(String key) => _call('photo', [key]);
  @override
  Future<(Uint8List, String)?> emojiPicture(int emojiId) =>
      _call('emojiPicture', [emojiId]);
  @override
  Future<List<TgTopic>> forumTopics(String chat) =>
      _call<List<Object?>>('forumTopics', [chat]).then((l) => l.cast<TgTopic>());
  @override
  Future<TgMessage?> message(String chat, int msg) =>
      _call('message', [chat, msg]);

  @override
  Future<bool> downloadTo(
      TgFile f, Future<bool> Function(Uint8List part) onPart) {
    if (!_alive || _to == null) {
      return Future.error(TelegramLinkError('the Telegram worker stopped'));
    }
    final id = _next++;
    final c = Completer<Object?>();
    _calls[id] = c;
    _parts[id] = onPart;
    _send(id, 'downloadTo', [f]);
    return c.future.then((v) => v == true);
  }

  @override
  Future<void> logOut() => _call('logOut');

  @override
  Future<void> close() async {
    if (!_alive) return;
    try {
      await _call<Object?>('close').timeout(const Duration(seconds: 10));
    } catch (_) {}
    _alive = false;
    _isolate?.kill(priority: Isolate.beforeNextEvent);
    _in.close();
    _exit.close();
    await _events.close();
  }
}

void _entry(List<Object?> args) {
  final out = args[0] as SendPort;
  final info = args[1] as AppInfo;
  LogService.instance.onLine = (l) => out.send(['log', l]);
  final engine = TelegramEngine((ev) => out.send(['ev', ev]),
      appInfo: info, connector: telegramConnector());
  final acks = <int, Completer<bool>>{};
  final inbox = ReceivePort();
  out.send(inbox.sendPort);

  Future<Object?> run(int id, String op, List<Object?> a) async {
    switch (op) {
      case 'connect':
        await engine.connect(a[0] as String?, a[1] as String?, a[2] as int);
        return null;
      case 'qrLogin':
        return engine.qrLogin();
      case 'sendCode':
        return engine.sendCode(a[0] as String);
      case 'signIn':
        return engine.signIn(a[0] as String);
      case 'checkPassword':
        return engine.checkPassword(a[0] as String);
      case 'start':
        return engine.start();
      case 'contacts':
        return engine.contacts();
      case 'dialogs':
        return engine.dialogs(a[0] as int);
      case 'history':
        return engine.history(a[0] as String, a[1] as int, a[2] as int?);
      case 'send':
        return engine.send(
            a[0] as String, a[1] as String, a[2] as int?, a[3] as int?);
      case 'react':
        await engine.react(a[0] as String, a[1] as int, a[2] as String);
        return null;
      case 'photo':
        return engine.photo(a[0] as String);
      case 'emojiPicture':
        return engine.emojiPicture(a[0] as int);
      case 'forumTopics':
        return engine.forumTopics(a[0] as String);
      case 'message':
        return engine.message(a[0] as String, a[1] as int);
      case 'downloadTo':
        return engine.downloadTo(a[0] as TgFile, (bytes) {
          final c = Completer<bool>();
          acks[id] = c;
          out.send(['part', id, TransferableTypedData.fromList([bytes])]);
          return c.future;
        });
      case 'logOut':
        await engine.logOut();
        return null;
      case 'close':
        await engine.close();
        return null;
    }
    throw TelegramLinkError('unknown op $op');
  }

  inbox.listen((m) {
    if (m is! List || m.length != 3) return;
    final id = m[0] as int, op = m[1] as String, a = m[2] as List<Object?>;
    if (op == 'ack') {
      acks.remove(a[0])?.complete(a[1] == true);
      return;
    }
    if (op == 'setShown') {
      engine.setShown({...(a[0] as List).cast<String>()});
      return;
    }
    run(id, op, a).then((r) {
      if (id != 0) out.send(['r', id, r]);
      if (op == 'close') {
        inbox.close();
        Isolate.exit();
      }
    }, onError: (Object e) {
      acks.remove(id)?.complete(false);
      if (id == 0) return;
      if (e is RpcError) {
        out.send(['e', id, e.message, true]);
      } else {
        out.send(['e', id, '$e', false]);
      }
    });
  });
}
