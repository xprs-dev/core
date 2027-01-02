/*
 * Cross-wapp event broker
 *
 * Singleton routing pub/sub between WASM modules and the core. Each wapp
 * engine registers an opaque engineId and its wake-up on load, subscribes to topics on demand
 * (via hal_event_subscribe), and drains pending events from its private
 * queue (via hal_event_available + hal_event_recv).
 *
 * publish() fans out an event to every engine that is subscribed to the
 * topic, appending to each engine's queue. It also fires a
 * [WappEventBridgeEvent] on the host [EventBus] so Dart-side observers
 * can watch wapp pub/sub traffic for debugging or bridging.
 */

import 'dart:async';
import 'dart:collection';

import '../event_bus.dart';

class _PendingEvent {
  final String topic;
  final String data;
  _PendingEvent(this.topic, this.data);
}

class _EngineState {
  final Set<String> subscribedTopics = {};
  final Queue<_PendingEvent> queue = Queue();

  /// Called once per publish that queued something for this engine. The
  /// engine passes its own wake-up here, so the broker never needs to know
  /// what an engine is, which is what lets it live in the core.
  void Function()? onEvent;
}

class WappEventBroker {
  WappEventBroker._();
  static final WappEventBroker instance = WappEventBroker._();

  /// Cap a single engine's queue so a runaway publisher cannot drown the
  /// host. Drops the oldest event when full.
  static const int maxQueuePerEngine = 1024;

  final Map<String, _EngineState> _engines = {};

  /// Wake each engine in a turn of its own, in the order of the publishes.
  /// A message for three wapps was all three of them inside the turn that took
  /// the packet in (app performance.md 8.69). Set at the start of the mesh;
  /// tests are woken at once.
  static bool ownTurns = false;

  /// Register a subscriber (a wapp engine). Idempotent. [onEvent] is how it is
  /// woken when something it subscribed to is published.
  void registerEngine(String engineId, {void Function()? onEvent}) {
    final st = _engines.putIfAbsent(engineId, _EngineState.new);
    if (onEvent != null) st.onEvent = onEvent;
  }

  /// Unregister and drop all queued events + subscriptions for [engineId].
  void unregisterEngine(String engineId) {
    _engines.remove(engineId);
  }

  /// Somebody started listening to [topic], and nobody was before.
  ///
  /// A door that opens late is the ordinary case, not an edge: the spool
  /// drains at boot while the chat engine is still reading its wasm. The core
  /// re-offers what it could not deliver then (MeshCourier), which is why this
  /// says WHICH topic and only fires on the first subscriber.
  void Function(String topic)? onFirstSubscriber;

  /// Subscribe [engineId] to [topic]. Returns 0 on success, -1 if the
  /// engine is unknown.
  int subscribe(String engineId, String topic) {
    final state = _engines[engineId];
    if (state == null) return -1;
    final first = !hasSubscriber(topic);
    state.subscribedTopics.add(topic);
    if (first) {
      try {
        onFirstSubscriber?.call(topic);
      } catch (_) {
        // A listener that throws must not cost the wapp its subscription.
      }
    }
    return 0;
  }

  /// Unsubscribe [engineId] from [topic]. Returns 0 on success, -1 if
  /// the engine is unknown.
  int unsubscribe(String engineId, String topic) {
    final state = _engines[engineId];
    if (state == null) return -1;
    state.subscribedTopics.remove(topic);
    return 0;
  }

  /// Publish [data] on [topic]. Delivered to every engine that has
  /// subscribed to the exact topic string, including [fromEngineId]
  /// itself if it is subscribed. Returns the number of engines notified.
  int publish(String fromEngineId, String topic, String data) {
    var notified = 0;
    final delivered = <String>[];
    for (final entry in _engines.entries) {
      final state = entry.value;
      if (!state.subscribedTopics.contains(topic)) continue;
      if (state.queue.length >= maxQueuePerEngine) {
        state.queue.removeFirst();
      }
      state.queue.add(_PendingEvent(topic, data));
      notified++;
      delivered.add(entry.key);
    }
    // CALL the engines that registered for this topic. An event bus delivers;
    // it does not leave a note and hope somebody looks. Queuing alone meant
    // the wapp found the event on its next `module_tick`, which is why every
    // responsive wapp declared a 500-1000ms interval and spent its time
    // asking whether anything had arrived -- measured at 18.8% of the main
    // isolate across the background wapps, almost all of it finding nothing.
    //
    // Delivery happens after every queue is filled, so a handler that runs
    // synchronously sees all of this publish's events rather than racing the
    // loop still filling the others. The queue stays because `hal_event_recv`
    // is how the wapp reads what it was handed.
    for (final id in delivered) {
      if (ownTurns) {
        _takeTurn(id);
      } else {
        _wake(id);
      }
    }
    EventBus().fire(WappEventBridgeEvent(
      fromEngineId: fromEngineId,
      topic: topic,
      data: data,
    ));
    return notified;
  }

  /// Who is still to be woken, in order ([ownTurns]). One timer after the
  /// other: timers that are due together run back to back, and no picture is
  /// drawn between them.
  final Queue<Object> _turns = Queue();
  bool _turning = false;

  void _takeTurn(String id) => _queueTurn(id);

  /// [job] in a turn of its own, after everybody who waits for one already.
  void later(void Function() job) => _queueTurn(job);

  void _queueTurn(Object what) {
    _turns.add(what);
    if (_turning) return;
    _turning = true;
    Timer.run(_nextTurn);
  }

  /// [engineId] left events in its queue and goes on in a later turn: the one
  /// it is waiting for already, or another.
  void wakeAgain(String engineId) {
    if (!_turns.contains(engineId)) _takeTurn(engineId);
  }

  void _nextTurn() {
    final next = _turns.isEmpty ? null : _turns.removeFirst();
    _turning = _turns.isNotEmpty;
    if (_turning) Timer.run(_nextTurn);
    if (next is String) _wake(next);
    if (next is! void Function()) return;
    try {
      next();
    } catch (e) {
      EventBus().fire(WappEventBridgeEvent(
          fromEngineId: '', topic: 'system.error', data: 'turn: $e'));
    }
  }

  void _wake(String id) {
    final wake = _engines[id]?.onEvent; // gone meanwhile: nobody to wake
    if (wake == null) return;
    try {
      wake();
    } catch (e) {
      EventBus().fire(WappEventBridgeEvent(
          fromEngineId: id, topic: 'system.error', data: 'deliver: $e'));
    }
  }

  /// Bytes-of-data of the next pending event for [engineId], or 0 if
  /// the queue is empty / engine unknown. Wapps poll this from
  /// hal_event_available before calling [recv].
  int availableSize(String engineId) {
    final state = _engines[engineId];
    if (state == null || state.queue.isEmpty) return 0;
    // 0 says "none": an event without content would stay in front for good
    // and hold up all that follow.
    final n = state.queue.first.data.length;
    return n == 0 ? 1 : n;
  }

  /// Pop the next pending event for [engineId] or return null if none.
  ({String topic, String data})? recv(String engineId) {
    final state = _engines[engineId];
    if (state == null || state.queue.isEmpty) return null;
    final ev = state.queue.removeFirst();
    return (topic: ev.topic, data: ev.data);
  }

  // ── Inspection helpers (debug API / future task monitor UI) ────────

  /// Whether any engine is listening on [topic] right now.
  ///
  /// A publisher asks before it does work: with nobody subscribed there is
  /// nothing to deliver, so arming a timer or encoding a payload is pure
  /// waste. It also keeps a unit test — where no engine is ever registered —
  /// from leaving a live timer behind after the test zone is torn down, which
  /// is the shape of intermittent failure this tree has already paid for once.
  bool hasSubscriber(String topic) {
    for (final state in _engines.values) {
      if (state.subscribedTopics.contains(topic)) return true;
    }
    return false;
  }

  int subscriptionCount(String engineId) =>
      _engines[engineId]?.subscribedTopics.length ?? 0;

  int queueDepth(String engineId) => _engines[engineId]?.queue.length ?? 0;

  Iterable<String> registeredEngines() => _engines.keys;
}
