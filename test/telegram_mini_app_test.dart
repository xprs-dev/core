// A Mini App's launch data is believed only when Telegram signed it for this
// bot, and not long ago. The vector was computed apart from this code, in
// Python, the way core.telegram.org/bots/webapps describes.
import 'package:test/test.dart';
import 'package:xprs_core/src/services/bridges/telegram/telegram_mini_app.dart';
import 'package:xprs_core/src/services/station/station_web_server_io.dart';

const _token = '123456:TEST-token';
const _signed = 'query_id=AAH&user=%7B%22id%22%3A42%2C%22first_name%22%3A%22Ana%22%2C'
    '%22language_code%22%3A%22pt%22%7D&auth_date=1765900000&start_param=p_X1WATT'
    '&signature=sigsig&hash=11550f606a74d4c3b0b9b4b4879b8a5ddd3224f5de9b8056a0aeae3c379a4d2b';
final _signedAt = DateTime.fromMillisecondsSinceEpoch(1765900000 * 1000, isUtc: true);

void main() {
  test('signed for this bot: the person and what the link asked for', () {
    final d = telegramInitDataCheck(_signed, _token,
        now: _signedAt.add(const Duration(minutes: 3)));
    expect(d, isNotNull);
    expect(d!.tgCallsign, 'TG42');
    expect(d.user?['language_code'], 'pt');
    expect(d.startParam, 'p_X1WATT');
    expect(d.fields.containsKey('hash'), isFalse);
  });

  test('another bot, a changed field or no hash: not believed', () {
    final soon = _signedAt.add(const Duration(minutes: 3));
    expect(telegramInitDataCheck(_signed, '999:other', now: soon), isNull);
    expect(
        telegramInitDataCheck(_signed.replaceFirst('p_X1WATT', 'p_X1ABCD'), _token, now: soon),
        isNull);
    expect(telegramInitDataCheck(_signed.split('&hash=').first, _token, now: soon), isNull);
    expect(telegramInitDataCheck('', _token, now: soon), isNull);
  });

  test('older than a day, or from the future: not believed', () {
    expect(telegramInitDataCheck(_signed, _token, now: _signedAt.add(const Duration(days: 2))),
        isNull);
    expect(
        telegramInitDataCheck(_signed, _token,
            now: _signedAt.subtract(const Duration(hours: 1))),
        isNull);
  });

  test('a Mini App lives at a one-word path of the station', () {
    expect(StationWebServer.isAppPath('/map/'), isTrue);
    expect(StationWebServer.isAppPath('/ham-net/'), isTrue);
    for (final p in ['/', '/map', '/Map/', '/api/', '/lib/', '/app/', '/a/', '/map/x/', '/m p/']) {
      expect(StationWebServer.isAppPath(p), isFalse, reason: p);
    }
  });
}
