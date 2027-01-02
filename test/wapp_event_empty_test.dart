// An event without content does not hold up the ones behind it.
import 'package:test/test.dart';
import 'package:xprs_core/src/services/events/wapp_event_broker.dart';

void main() {
  test('an event without content is there, and the next one after it', () {
    final b = WappEventBroker.instance;
    b.registerEngine('empty-event');
    addTearDown(() => b.unregisterEngine('empty-event'));
    b.subscribe('empty-event', 'chat.more');
    b.publish('empty-event', 'chat.more', '');
    b.publish('empty-event', 'chat.more', 'two');
    expect(b.availableSize('empty-event'), greaterThan(0));
    expect(b.recv('empty-event')!.data, '');
    expect(b.availableSize('empty-event'), 3);
    expect(b.recv('empty-event')!.data, 'two');
    expect(b.availableSize('empty-event'), 0);
  });
}
