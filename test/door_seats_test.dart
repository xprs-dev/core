import 'dart:async';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/station/ssh/ssh_connection.dart';
import 'package:xprs_core/src/services/station/ssh/ssh_packets.dart';
import 'package:xprs_core/src/services/station/ssh/ssh_wire.dart';
import 'package:xprs_core/src/services/terminal/door_connection.dart';
import 'package:xprs_core/src/services/terminal/door_listener_io.dart';

/// A client as the seats see it: how far it came is set by the test.
class _Client implements DoorConnection {
  final void Function() hangUp;
  final void Function(DoorOffence) blame;
  final Duration held;
  _Client(this.hangUp, this.blame, this.stage, this.held);

  @override
  DoorStage stage;
  @override
  bool answering = false;
  @override
  int lastTypedMs = DateTime.now().millisecondsSinceEpoch;
  String? away;
  bool gone = false;
  final Completer<void> ended = Completer();

  @override
  void start() {}
  @override
  void feed(Uint8List bytes) {}
  @override
  void lost() {
    if (gone) return;
    gone = true;
    ended.complete();
    hangUp();
  }

  @override
  void sendAway(String why) {
    away ??= why;
    lost();
  }
}

void main() {
  test('no piece given to the network is a packet of full size', () {
    for (final n in [0, 1, 1200, 1201, 2788, 9000]) {
      final b = Uint8List.fromList([for (var i = 0; i < n; i++) i & 255]);
      final p = DoorListener.pieces(b).toList();
      expect(p.every((x) => x.isNotEmpty && x.length <= 1200), isTrue);
      expect([for (final x in p) ...x], b);
    }
  });

  // The clock of the seats: moved by the tests that count, real for the
  // tests that wait for a deadline.
  int? clock;
  var born = DoorStage.inside;
  final made = <_Client>[];

  DoorSeats seats(
          {Duration handshake = DoorSeats.handshakeDeadline,
          Duration login = DoorSeats.loginDeadline,
          Duration newcomer = DoorSeats.newcomerDeadline,
          Duration heldLogin = DoorSeats.keyLogin,
          Duration idle = const Duration(minutes: 30)}) =>
      DoorSeats((send, hangUp, peer, blame, held) {
        final c = _Client(hangUp, blame, born, held);
        made.add(c);
        return c;
      },
          handshake: handshake,
          login: login,
          newcomer: newcomer,
          heldLogin: heldLogin,
          idle: idle,
          nowMs: () => clock ?? DateTime.now().millisecondsSinceEpoch);

  _Client? come(DoorSeats s, String peer,
          {DoorStage stage = DoorStage.inside, bool shared = false, int most = DoorSeats.maxPerPlace}) {
    born = stage;
    return s.take(peer, peer, send: (_) {}, hangUp: () {}, shared: shared, most: most)
        as _Client?;
  }

  setUp(() {
    clock = null;
    made.clear();
  });

  group('how long a place is held back', () {
    test('a few slips are nothing; more are refused until the time is up', () {
      final p = DoorPenalties();
      var now = 1000000;
      for (var i = 0; i < 7; i++) {
        expect(p.note('a', DoorOffence.wrong, now), isNull);
      }
      expect(p.refusedFor('a', now), Duration.zero); // 14 s owed
      expect(p.note('a', DoorOffence.wrong, now), const Duration(seconds: 16));
      expect(p.refusedFor('a', now), const Duration(seconds: 16));
      expect(p.refusedFor('b', now), Duration.zero);
      now += 15999;
      expect(p.refusedFor('a', now), isNot(Duration.zero));
      now += 2;
      expect(p.refusedFor('a', now), Duration.zero);
    });

    test('what is owed runs down with the clock', () {
      final p = DoorPenalties();
      var now = 1000000;
      expect(p.note('a', DoorOffence.silent, now), isNull); // 10 s
      now += 9000;
      expect(p.note('a', DoorOffence.silent, now), isNull); // 1 + 10 s
      now += 2000;
      expect(p.note('a', DoorOffence.silent, now), const Duration(seconds: 19));
    });

    test('who comes back pays double each time, up to ten minutes', () {
      final p = DoorPenalties();
      var now = 1000000;
      final held = <int>[];
      for (var i = 0; i < 9; i++) {
        final d = p.note('a', DoorOffence.fault, now)!;
        held.add(d.inSeconds);
        now += d.inMilliseconds + 1000; // back a second after it ran out
        expect(p.refusedFor('a', now), Duration.zero);
      }
      expect(held, [15, 30, 60, 120, 240, 480, 600, 600, 600]);
    });

    test('what it does while it is held back counts at the same rate', () {
      final p = DoorPenalties();
      const now = 1000000;
      // Four connections that sat there and ran out together.
      p.note('a', DoorOffence.silent, now);
      expect(p.note('a', DoorOffence.silent, now), const Duration(seconds: 20));
      p.note('a', DoorOffence.silent, now);
      p.note('a', DoorOffence.silent, now);
      expect(p.refusedFor('a', now), const Duration(seconds: 40));
    });

    test('an hour of quiet forgets it', () {
      final p = DoorPenalties();
      var now = 1000000;
      expect(p.note('a', DoorOffence.fault, now), const Duration(seconds: 15));
      now += 15000 + DoorPenalties.remember.inMilliseconds + 1;
      expect(p.note('a', DoorOffence.fault, now), const Duration(seconds: 15));
      now += 15000 + DoorPenalties.remember.inMilliseconds + 1;
      expect(p.refusedFor('a', now), Duration.zero);
      expect(p.places, 0);
    });

    test('the list of places does not grow without end', () {
      final p = DoorPenalties();
      for (var i = 0; i < DoorPenalties.maxPlaces + 500; i++) {
        p.note('p$i', DoorOffence.fault, 1000000);
      }
      expect(p.places, DoorPenalties.maxPlaces);
      expect(p.refusedFor('p0', 1000000), Duration.zero); // the oldest went
      expect(p.refusedFor('p600', 1000000), isNot(Duration.zero));
    });
  });

  group('who gets a seat', () {
    test('a place that misbehaved is held back, the others are not', () {
      clock = 1000000;
      final s = seats();
      final a = come(s, '1.1.1.1')!;
      a.blame(DoorOffence.tries);
      // One connection, for a private key only, and no second beside it.
      final key = come(s, '1.1.1.1', stage: DoorStage.handshake)!;
      expect(key.held, const Duration(seconds: 15));
      expect(come(s, '1.1.1.1'), isNull);
      expect(s.counts['held back'], 1);
      expect(come(s, '2.2.2.2')!.held, Duration.zero);
      clock = clock! + 15001;
      expect(come(s, '1.1.1.1')!.held, Duration.zero);
    });

    test('the narrow way: one at a time, one in two seconds, and who logged '
        'in leaves it free for the next person', () {
      clock = 1000000;
      final s = seats();
      come(s, '1.1.1.1')!
        ..blame(DoorOffence.tries)
        ..lost();
      final a = come(s, '1.1.1.1', stage: DoorStage.handshake)!;
      clock = clock! + 2000;
      expect(come(s, '1.1.1.1'), isNull, reason: 'the first still tries');
      a.stage = DoorStage.inside;
      final b = come(s, '1.1.1.1', stage: DoorStage.login)!;
      expect(b.held, isNot(Duration.zero));
      b.lost();
      expect(come(s, '1.1.1.1'), isNull, reason: 'two seconds have not passed');
      clock = clock! + 2000;
      expect(come(s, '1.1.1.1'), isNotNull);
      expect(a.gone, isFalse);
    });

    test('trying on the narrow way does not hold the place back for longer',
        () {
      clock = 1000000;
      final s = seats();
      come(s, '1.1.1.1')!
        ..blame(DoorOffence.tries)
        ..lost();
      for (var i = 0; i < 7; i++) {
        come(s, '1.1.1.1', stage: DoorStage.login)!
          ..blame(DoorOffence.fault)
          ..lost();
        clock = clock! + 2000;
      }
      expect(s.penalties.refusedFor('1.1.1.1', clock!),
          const Duration(seconds: 1));
    });

    test('many places held back take nothing from the others', () {
      clock = 1000000;
      final s = seats();
      for (var i = 0; i < 100; i++) {
        s.penalties.note('p$i', DoorOffence.fault, clock!);
      }
      var tried = 0;
      for (var i = 0; i < 100; i++) {
        final c = come(s, 'p$i', stage: DoorStage.handshake);
        if (c == null) continue;
        tried++;
        c.lost();
      }
      expect(tried, DoorSeats.keyBurst);
      for (var i = 0; i < DoorSeats.burst; i++) {
        expect(come(s, 'q$i'), isNotNull);
      }
    });

    test('nobody of another place leaves for one that is held back', () {
      clock = 1000000;
      final s = seats();
      for (var i = 0; i < DoorSeats.maxWaiting; i++) {
        come(s, '20.0.0.$i', stage: DoorStage.handshake);
      }
      s.penalties.note('1.1.1.1', DoorOffence.fault, clock!);
      expect(come(s, '1.1.1.1', stage: DoorStage.handshake), isNull);
      expect(made.any((c) => c.gone), isFalse);
    });

    test('a place many people share is held back for nothing', () {
      clock = 1000000;
      final s = seats();
      for (var i = 0; i < 100; i++) {
        final c = come(s, 'reticulum', shared: true, most: 24)!;
        c.blame(DoorOffence.fault);
        c.lost();
        clock = clock! + 1000;
      }
      expect(come(s, 'reticulum', shared: true, most: 24), isNotNull);
    });

    test('thirty connections a minute from one place, then it is held back',
        () {
      clock = 1000000;
      final s = seats();
      for (var i = 0; i < DoorSeats.perPlaceAMinute; i++) {
        come(s, '1.1.1.1')!.lost();
        clock = clock! + 1000; // one a second: the station has room
      }
      expect(come(s, '1.1.1.1'), isNull);
      expect(come(s, '1.1.1.1'), isNull);
      expect(come(s, '1.1.1.1'), isNull);
      expect(s.counts['too many from one place'], 3);
      // Three times over: fifteen seconds owed, so the minute is not enough.
      clock = clock! + 14000;
      expect(come(s, '1.1.1.1')!.held, isNot(Duration.zero));
      clock = clock! + 60000;
      expect(come(s, '1.1.1.1')!.held, Duration.zero);
    });

    test('from everywhere: forty at once, then ten a second', () {
      clock = 1000000;
      final s = seats();
      for (var i = 0; i < DoorSeats.burst; i++) {
        come(s, 'p$i')!.lost();
      }
      expect(come(s, 'q1'), isNull);
      expect(s.counts['too many at once'], 1);
      clock = clock! + 1000;
      for (var i = 0; i < DoorSeats.perSecond; i++) {
        expect(come(s, 'r$i'), isNotNull);
      }
      expect(come(s, 'q2'), isNull);
    });

    test('eight seats for one place; people inside are never sent away', () {
      clock = 1000000;
      final s = seats();
      final mine = [for (var i = 0; i < 8; i++) come(s, '1.1.1.1')!];
      clock = clock! + 5000;
      expect(come(s, '1.1.1.1'), isNull);
      expect(s.counts['place full'], 1);
      expect(mine.any((c) => c.gone), isFalse);
      // The whole door full of people who logged in: nobody leaves for one more.
      for (var p = 2; p <= 8; p++) {
        for (var i = 0; i < 8; i++) {
          come(s, '$p.$p.$p.$p')!;
        }
        clock = clock! + 5000;
      }
      expect(s.taken, DoorSeats.maxConnections);
      expect(come(s, '9.9.9.9'), isNull);
      expect(s.counts['door full'], 1);
      expect(made.where((c) => c.gone), isEmpty);
    });

    test('silent connections of one place make room for its next one', () {
      clock = 1000000;
      final s = seats();
      final quiet = [
        for (var i = 0; i < DoorSeats.maxWaitingPerPlace; i++)
          come(s, '1.1.1.1', stage: DoorStage.handshake)!
      ];
      final inside = come(s, '1.1.1.1')!;
      final next = come(s, '1.1.1.1', stage: DoorStage.handshake);
      expect(next, isNotNull);
      expect(quiet.first.away, DoorSeats.busy);
      expect(quiet.skip(1).any((c) => c.gone), isFalse);
      expect(inside.gone, isFalse);
      expect(s.counts['made room'], 1);
    });

    test('a door full of programs that say nothing still takes the next person',
        () {
      clock = 1000000;
      final s = seats();
      // Sixteen people inside, and thirty-two places that hold a seat each.
      _Client at(String peer, DoorStage stage) {
        clock = clock! + 500;
        return come(s, peer, stage: stage)!;
      }

      final people = [
        for (var p = 0; p < 4; p++)
          for (var i = 0; i < 4; i++) at('10.0.0.$p', DoorStage.inside)
      ];
      final squat = [
        for (var i = 0; i < DoorSeats.maxWaiting; i++)
          at('20.0.0.$i', DoorStage.handshake)
      ];
      expect(s.waiting, DoorSeats.maxWaiting);
      clock = clock! + 4000;
      final person = come(s, '30.0.0.1', stage: DoorStage.handshake);
      expect(person, isNotNull);
      expect(squat.first.away, DoorSeats.busy);
      expect(s.waiting, DoorSeats.maxWaiting);
      expect(people.any((c) => c.gone), isFalse);
    });

    test('who leaves first: no keys yet, then no login, then the welcome; '
        'never one whose password is being checked', () {
      clock = 1000000;
      final s = seats();
      final checking = come(s, '1.0.0.1', stage: DoorStage.login)!
        ..answering = true;
      final welcome = come(s, '1.0.0.2', stage: DoorStage.newcomer)!;
      final login = come(s, '1.0.0.3', stage: DoorStage.login)!;
      final silent = come(s, '1.0.0.4', stage: DoorStage.handshake)!;
      for (var i = 5; i <= 32; i++) {
        // They came in and logged in: a seat like anybody inside.
        clock = clock! + 500;
        come(s, '1.0.0.$i', stage: DoorStage.handshake)!.stage =
            DoorStage.inside;
      }
      for (var i = 0; i < 28; i++) {
        clock = clock! + 500;
        come(s, '2.0.0.$i', stage: DoorStage.newcomer)!.answering = true;
      }
      expect(s.waiting, DoorSeats.maxWaiting);
      clock = clock! + 4000;
      come(s, '3.0.0.1', stage: DoorStage.login)!.answering = true;
      expect(silent.gone, isTrue);
      expect(login.gone, isFalse);
      come(s, '3.0.0.2', stage: DoorStage.login)!.answering = true;
      expect(login.gone, isTrue);
      expect(welcome.gone, isFalse);
      come(s, '3.0.0.3', stage: DoorStage.login)!.answering = true;
      expect(welcome.gone, isTrue);
      expect(checking.gone, isFalse);
      // Only people whose answer the station owes are left waiting: refused.
      expect(s.waiting, DoorSeats.maxWaiting);
      expect(come(s, '3.0.0.4'), isNull);
      expect(checking.gone, isFalse);
    });
  });

  group('deadlines', () {
    Future<void> wait(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

    test('a connection that says nothing is sent away, and twice is an offence',
        () async {
      final s = seats(handshake: const Duration(milliseconds: 60));
      final a = come(s, '1.1.1.1', stage: DoorStage.handshake)!;
      final b = come(s, '1.1.1.1', stage: DoorStage.handshake)!;
      await wait(150);
      expect(a.away, 'No login was started.');
      expect(b.away, 'No login was started.');
      expect(s.taken, 0);
      expect(come(s, '1.1.1.1')!.held, isNot(Duration.zero)); // 20 s owed
      expect(s.counts['took too long'], 2);
    });

    test('the login has its own time, and a password being checked has all '
        'the time it needs', () async {
      final s = seats(
          handshake: const Duration(milliseconds: 40),
          login: const Duration(milliseconds: 160));
      final slow = come(s, '1.1.1.1', stage: DoorStage.handshake)!;
      final checked = come(s, '2.2.2.2', stage: DoorStage.handshake)!;
      await wait(20);
      slow.stage = DoorStage.login;
      checked
        ..stage = DoorStage.login
        ..answering = true;
      await wait(80);
      expect(slow.gone, isFalse); // past the handshake deadline
      await wait(140);
      expect(slow.away, 'Login took too long.');
      expect(checked.gone, isFalse);
      checked.lost();
    });

    test('the narrow way is quick, and running out there is no offence',
        () async {
      final s = seats(heldLogin: const Duration(milliseconds: 80));
      final now = DateTime.now().millisecondsSinceEpoch;
      s.penalties.note('1.1.1.1', DoorOffence.fault, now);
      final c = come(s, '1.1.1.1', stage: DoorStage.login)!;
      await c.ended.future.timeout(DoorSeats.keyHandshake * 1.5);
      expect(c.away, 'Login took too long.');
      // 15 s from then, as before it tried.
      expect(s.penalties.refusedFor('1.1.1.1', now),
          const Duration(seconds: 15));
    });

    test('somebody new has time to read the welcome, and once the key is '
        'made only the idle time counts', () async {
      final s = seats(
          handshake: const Duration(milliseconds: 30),
          login: const Duration(milliseconds: 60),
          newcomer: const Duration(milliseconds: 200),
          idle: const Duration(milliseconds: 500));
      final reads = come(s, '1.1.1.1', stage: DoorStage.newcomer)!;
      final saves = come(s, '2.2.2.2', stage: DoorStage.newcomer)!;
      await wait(120);
      expect(reads.gone, isFalse); // past the login deadline
      saves.stage = DoorStage.inside; // the key is on the screen
      await wait(140);
      expect(reads.away, contains('Connect again'));
      expect(saves.gone, isFalse);
      await wait(350);
      expect(saves.away, contains('without typing'));
      expect(come(s, '1.1.1.1'), isNotNull); // reading slowly is no offence
    });
  });

  group('one connection, before it is inside', () {
    late List<DoorOffence> blamed;
    late bool hung;
    late SshConnection c;

    Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 30));

    Uint8List kexinit() => (SshWriter()
          ..byte(SshMsg.kexinit)
          ..raw(Uint8List(16))
          ..names(['curve25519-sha256'])
          ..names(['ssh-ed25519'])
          ..names(['aes256-gcm@openssh.com'])
          ..names(['aes256-gcm@openssh.com'])
          ..names(['hmac-sha2-256'])
          ..names(['hmac-sha2-256'])
          ..names(['none'])
          ..names(['none'])
          ..names([])
          ..names([])
          ..boolean(false)
          ..uint32(0))
        .bytes();

    Uint8List share() => (SshWriter()
          ..byte(SshMsg.kexEcdhInit)
          ..string(Uint8List.fromList(List.generate(32, (i) => i + 1))))
        .bytes();

    void plain(Uint8List payload) => c.feed(SshPackets.seal(payload, null));

    setUp(() async {
      blamed = [];
      hung = false;
      final door = SshDoor(session: (_) {});
      final host = await Ed25519().newKeyPair();
      c = SshConnection(
          hostKey: host,
          hostPublic:
              Uint8List.fromList((await host.extractPublicKey()).bytes),
          door: door,
          send: (_) {},
          hangUp: () => hung = true,
          blame: blamed.add)
        ..start();
      c.feed(Uint8List.fromList('SSH-2.0-test\r\n'.codeUnits));
    });

    test('it is at the handshake until the station has shown its key: the '
        'person may take their time to accept it', () async {
      expect(c.stage, DoorStage.handshake);
      plain(kexinit());
      await settle();
      expect(c.stage, DoorStage.handshake);
      plain(share());
      await settle();
      expect(hung, isFalse);
      expect(c.stage, DoorStage.login);
      plain(Uint8List.fromList([SshMsg.newkeys]));
      await settle();
      expect(c.stage, DoorStage.login);
      expect(blamed, isEmpty);
    });

    test('a key exchange asked twice ends it', () async {
      plain(kexinit());
      plain(kexinit());
      await settle();
      expect(hung, isTrue);
      expect(blamed, [DoorOffence.fault]);
    });

    test('nor again before the first one is finished', () async {
      plain(kexinit());
      plain(share());
      await settle();
      plain(kexinit());
      await settle();
      expect(hung, isTrue);
      expect(blamed, [DoorOffence.fault]);
    });

    test('a second key share without asking ends it: each costs the station '
        'a key exchange', () async {
      plain(kexinit());
      plain(share());
      plain(share());
      await settle();
      expect(hung, isTrue);
      expect(blamed, [DoorOffence.fault]);
    });

    test('more than a login needs, sent before the login, ends it', () async {
      final filler = (SshWriter()
            ..byte(SshMsg.ignore)
            ..string(Uint8List(1000)))
          .bytes();
      for (var i = 0; i < 70 && !hung; i++) {
        plain(filler);
        await Future<void>.delayed(Duration.zero);
      }
      await settle();
      expect(hung, isTrue);
      expect(blamed, [DoorOffence.fault]);
    });
  });
}
