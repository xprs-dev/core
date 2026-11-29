import 'package:test/test.dart';
import 'package:xprs_core/src/platform/core_host.dart';
import 'package:xprs_core/src/platform/key_value_store.dart';
import 'package:xprs_core/src/services/station/station_host.dart';
import 'package:xprs_core/src/services/web_chat_api.dart';
import 'package:xprs_core/src/services/xprs/xprs_group_mirror.dart';
import 'package:xprs_core/src/services/xprs/xprs_ingest.dart';
import 'package:xprs_core/src/services/xprs/xprs_vocab.dart';

/// A phone and a server are the same archiver: whoever hosts the station,
/// StationHost.run makes Administration's mesh settings take effect and
/// keeps shared rooms in step. A phone used to save them and apply nothing.
class _Ticks implements KeepAlive {
  final List<void Function()> listeners = [];
  @override
  bool get ticks => true;
  @override
  Future<void> hold(String reason) async {}
  @override
  Future<void> release(String reason) async {}
  @override
  void addTickListener(void Function() l) => listeners.add(l);
  @override
  void removeTickListener(void Function() l) => listeners.remove(l);
}

void main() {
  test('the administrator\'s mesh settings apply at once and on every change', () {
    final ticks = _Ticks();
    CoreHost.keepAlive = ticks;
    final store = MemoryKeyValueStore();
    final api = WebChatApi(
      publicRows: ({sinceMs, untilMs, required types, from, visitor, room, required limit}) => [],
      held: (t) => 0,
      receive: (_) {},
      mayAir: (_) => true,
      selfCallsign: () => 'X3TEST',
      keyOf: (_) => null,
      appPath: () => null,
      store: store,
    );
    StationHost.instance.selfCall = () => 'X3TEST';
    StationHost.instance.run(api);
    expect(StationHost.instance.api, same(api));
    expect(XprsIngest.mesh.reachChat, XprsReach.global, reason: 'the default');
    api.onSettings!({'reach_chat': 'local', 'reach_alerts': 'local'});
    expect(XprsIngest.mesh.reachChat, XprsReach.local);
    expect(XprsIngest.mesh.reachAlerts, XprsReach.local);
    // Shared rooms: the mirror reads this station's pairs and keeps its marks
    // with the station's settings.
    expect(XprsGroupMirror.instance.store, same(store));
    expect(XprsGroupMirror.instance.pairs, isNotNull);
    expect(api.onSync, isNotNull);
    // It rides the host's heartbeat, not a timer of its own; once.
    expect(ticks.listeners, hasLength(1));
    StationHost.instance.run(api);
    expect(ticks.listeners, hasLength(1), reason: 'a second run is ignored');
  });
}
