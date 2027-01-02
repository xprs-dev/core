// An ask for the archive on a socket is answered once, on that socket: the
// funnel worked out, signed and sent the same page a second time (n5,
// 2026-12-31). The one answer carries what the two did together: the keys of
// the page, and who else to ask. The archives known read the same on the
// reading thread.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/preferences_service.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_archivers_known.dart';
import 'package:xprs_core/src/services/xprs/xprs_history_server.dart';
import 'package:xprs_core/src/services/xprs/xprs_ingest.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';
import 'package:xprs_core/src/services/xprs/xprs_tcp.dart';

XprsPacket _p(String w) => XprsPacket.parse(w)!;

/// The accepted socket, from a peer on the internet: the lane the visitors of
/// a public station come in on.
class _FromAfar implements Socket {
  _FromAfar(this._s);
  final Socket _s;
  @override
  InternetAddress get remoteAddress => InternetAddress('203.0.113.5');
  @override
  Future<void> get done => _s.done;
  @override
  void write(Object? o) => _s.write(o);
  @override
  void add(List<int> data) => _s.add(data);
  @override
  void destroy() => _s.destroy();
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

void main() {
  final a = XprsArchive.instance;
  final srv = XprsHistoryServer.instance;
  final d = BigInt.parse('11' * 32, radix: 16);
  final pub = Uint8List.fromList(HEX.decode(NostrCrypto.derivePublicKey('11' * 32)));
  late Directory dir;
  late List<String> aired;

  void put(String w, int i) =>
      a.admit(_p(w), bearer: 'lan', nowMs: DateTime.utc(2026, 12, 1, 10, i).millisecondsSinceEpoch);

  setUp(() async {
    await PreferencesService.instance();
    dir = Directory.systemTemp.createTempSync('xprs-once');
    aired = [];
    srv
      ..reset()
      ..signingKey = (() => d)
      ..txOverride = (key, bytes, ttl) async {
        aired.add(utf8.decode(bytes));
        return true;
      }
      ..install();
    XprsTcp.selfCallsign = () => 'X3GW';
    a.selfCallsign = 'X3GW';
  });
  tearDown(() {
    XprsTcp.selfCallsign = null;
    a.selfCallsign = '';
    XprsIngest.onCommand = null;
    srv.txOverride = null;
    xprsForgetKnownArchivers();
    a
      ..close()
      ..offThreadWrites = false;
    dir.deleteSync(recursive: true);
  });

  /// What comes back on a real socket until a final code, and for 300 ms more.
  Future<List<String>> ask(String wire) async {
    final door = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    door.listen((s) => s.listen(XprsTcp.attach(_FromAfar(s), 'test')));
    final s = await Socket.connect(InternetAddress.loopbackIPv4, door.port);
    final got = <String>[];
    final ended = Completer<void>();
    s.cast<List<int>>().transform(utf8.decoder).transform(const LineSplitter()).listen((l) {
      got.add(l);
      final c = _p(l)['code'];
      if (c != null && c != '202' && !ended.isCompleted) ended.complete();
    });
    s.write('$wire\n');
    await ended.future.timeout(const Duration(seconds: 10));
    await Future<void>.delayed(const Duration(milliseconds: 300));
    s.destroy();
    await door.close();
    return got;
  }

  for (final threads in [false, true]) {
    group(threads ? 'with threads' : 'without threads', () {
      setUp(() async {
        a.offThreadWrites = threads;
        a.init('${dir.path}/a.zx');
        while (threads && !(a.writesOffThread && a.callTypeIndexReady)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      });

      test('one answer, in order, signed, with the keys of the page', () async {
        put('t:identity f:X3OBS k:abc ts:2026-12-01_10:00:00', 0);
        put('t:observation f:X3OBS hears:X1A ts:2026-12-01_10:01:00', 1);
        put('t:message f:X1A ts:2026-12-01_10:02:00 m:hello', 2);
        a.flush();
        if (threads) await a.flushNow();
        expect(a.writesOffThread, threads);
        final got = await ask('t:command f:X1B d:X3GW ts:2026-12-01_12:00:00 '
            'cmd:history kind:message,observation until:2026-12-01_11:00:00');
        printOnFailure('$got\naired $aired');
        final codes = [for (final w in got) if (_p(w)['code'] case final c?) c];
        expect(codes, ['202', '200']);
        expect(_p(got.first)['code'], '202');
        expect(_p(got.last)['code'], '200');
        expect(got.where((w) => w.contains('m:hello')), hasLength(1));
        expect(got[1], contains('t:identity f:X3OBS'),
            reason: 'the key that vouches for the observation comes first');
        for (final w in [got.first, got.last]) {
          expect(xprsVerify(_p(w), pub), XprsSigState.verified);
        }
        expect(aired, isEmpty, reason: 'the funnel answered the same ask again');
      });

      test('nothing held: one 404', () async {
        final got = await ask('t:command f:X1B d:X3GW ts:2026-12-01_12:00:01 '
            'cmd:history since:2027-01-01_00:00:00');
        expect([for (final w in got) _p(w)['code']], ['404']);
        expect(aired, isEmpty);
      });

      test('the archives known are the same read either way', () async {
        for (var i = 0; i < 5; i++) {
          put('t:service f:X3AR$i serve:archive,files count:$i room:yes '
              'size:${i + 1}GB ts:2026-12-01_10:0$i:00', i);
          put('t:observation f:X3AR$i serve:archive source:grid uplink:wifi '
              'ts:2026-12-01_10:1$i:00', 10 + i);
        }
        threads ? await a.flushNow() : a.flush();
        final now = DateTime.utc(2026, 12, 1, 11).millisecondsSinceEpoch;
        String say(XprsKnownArchiver k) =>
            '${k.callsign} ${k.sizeBytes} ${k.stale} ${k.uplinkRank} ${k.announcedMs}';
        final later = (await xprsKnownArchiversLater(nowMs: now)).map(say).toList();
        // Two who ask at once: one read, one answer.
        xprsForgetKnownArchivers();
        final both = await Future.wait(
            [xprsKnownArchiversLater(nowMs: now), xprsKnownArchiversLater(nowMs: now)]);
        expect(identical(both[0], both[1]), isTrue);
        expect(both[0].map(say), later);
        xprsForgetKnownArchivers();
        if (threads) {
          // Who cannot wait is told of nobody, and the list is read meanwhile,
          // never here (487 ms of the thread that draws, TANK2, 2027-01-02).
          expect(xprsKnownArchivers(), isEmpty);
          await xprsKnownArchiversLater();
          expect(xprsKnownArchivers(), hasLength(5));
          a.offThreadWrites = false; // the same list as one read here
        }
        xprsForgetKnownArchivers();
        final here = xprsKnownArchivers(nowMs: now).map(say).toList();
        expect(here, hasLength(5));
        expect(later, here);
      });
    });
  }
}
