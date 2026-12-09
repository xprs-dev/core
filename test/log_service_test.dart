// The log ring /api/log serves: the newest 2000 lines, trimmed by half a
// ring at a time so a full ring does not move every row for each new line
// (performance.md 8.35).
import 'package:test/test.dart';
import 'package:xprs_core/src/services/log_service.dart';

void main() {
  test('keeps the newest 2000 lines, in order, past many trims', () {
    final log = LogService.instance;
    for (var i = 0; i < 9000; i++) {
      log.add('line $i');
    }
    expect(log.length, 2000);
    final all = log.tail(0);
    expect(all.length, 2000);
    expect(all.first, endsWith('line 7000'));
    expect(all.last, endsWith('line 8999'));
    final three = log.tail(3);
    expect(three.map((l) => l.split('  ').last), ['line 8997', 'line 8998', 'line 8999']);
    expect(log.tail(5000).length, 2000);
  });
}
