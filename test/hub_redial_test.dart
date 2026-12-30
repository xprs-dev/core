/// A hub that dropped is dialled again soon, not at the next slow check.
library;

import 'dart:async';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/reticulum/hub_redial.dart';

void main() {
  Future<void> wait(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

  test('tried until the hub is back, then no more', () async {
    final held = <String>{};
    var n = 0;
    final r = HubRedial(
        first: const Duration(milliseconds: 5),
        connected: () => held,
        attempt: () async {
          if (++n == 3) held.add('hub:4242');
        });
    r.lost('hub:4242');
    await wait(400);
    expect(n, 3);
  });

  test('a hub that stays away is left to the regular check', () async {
    var n = 0;
    final r = HubRedial(
        first: const Duration(milliseconds: 2),
        tries: 4,
        connected: () => const {},
        attempt: () async {
          n++;
          throw StateError('refused');
        });
    r.lost('hub:4242');
    await wait(400);
    expect(n, 4);
    r.lost('hub:4242');
    await wait(400);
    expect(n, 8, reason: 'dropped anew, tried anew');
  });

  test('with no regular check of its own it goes on by itself, while it is wanted', () async {
    var n = 0, wanted = true;
    final r = HubRedial(
        first: const Duration(milliseconds: 1),
        tries: 2,
        then: const Duration(milliseconds: 10),
        wanted: () => wanted,
        connected: () => const {},
        attempt: () async => n++);
    r.lost('hub:4242');
    await wait(400);
    expect(n, greaterThan(5));
    wanted = false;
    await wait(60);
    final then = n;
    await wait(100);
    expect(n, then, reason: 'nothing left to do');
  });

  test('a phone on battery, which holds no hubs, does nothing', () async {
    var n = 0;
    final r = HubRedial(
        first: const Duration(milliseconds: 1),
        wanted: () => false,
        connected: () => const {},
        attempt: () async => n++);
    r.lost('hub:4242');
    await wait(50);
    expect(n, 0);
  });

  test('one attempt at a time, however many hubs drop', () async {
    var now = 0, most = 0, n = 0;
    final r = HubRedial(
        first: const Duration(milliseconds: 2),
        tries: 3,
        connected: () => const {},
        attempt: () async {
          n++;
          most = ++now > most ? now : most;
          await wait(20);
          now--;
        });
    r.lost('a:1');
    r.lost('b:1');
    await wait(5);
    r.lost('c:1');
    await wait(400);
    expect(most, 1);
    expect(n, lessThanOrEqualTo(4));
  });
}
