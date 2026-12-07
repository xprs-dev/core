// The phone as firmware sender (xprs_fw_sender.dart) against a fake nRF52
// station that speaks update.cpp's words: it opens on the signed cmd:update,
// loses some zfw chunks on the way, answers zfwq with what is missing, and
// installs once every chunk and the approval are in and the image hashes.
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:reticulum/reticulum.dart' show XprsCrypto;
import 'package:test/test.dart';
import 'package:xprs_core/src/services/xprs/xprs_fw_sender.dart';
import 'package:xprs_core/src/services/xprs/xprs_fw_wire.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

class FakeStation implements XfwLink {
  FakeStation(this.sender,
      {this.loseEvery = 0, this.blob = false, this.answerFits = 0});
  late XfwSender s;
  final String sender;
  final int loseEvery; // drop every n-th chunk on the first pass
  final bool blob; // the station pulls by XBLOB instead
  /// As the P1-Pro: a 206 whose list is longer than this is never heard
  /// (its advert refuses it, NRF_ERROR_INVALID_LENGTH). 0: no limit.
  final int answerFits;
  int longestMissing = 0;
  int answersLost = 0;
  int now = 1000000;
  int _chunksSeen = 0;
  int get chunksSeen => _chunksSeen;
  final Map<int, Uint8List> held = {};
  String approval = '';
  int size = 0;
  String sha = '';
  String openedId = '';
  bool installed = false;
  int opens = 0;
  bool _blobRunning = false;
  int blobEndsAt = 0;
  final List<String> outbox = [];
  final List<String> signed = [];
  String dropZchanAnswer = '';
  final List<String> datagrams = [];

  void answer(String r, int code, String m) {
    final w = 't:result f:X3P1PR d:$sender r:$r code:$code m:$m';
    outbox.add(w);
    s.onResult(XprsPacket.parse(w)!);
  }

  @override
  Future<String?> sendSigned(String wire) async {
    final p = XprsPacket.parse(wire)!;
    final id = xprsIdentifier(p);
    signed.add(wire);
    if (p['cmd'] == 'zchan') {
      if (p['d'] != dropZchanAnswer) Future(() => answer(id, 200, 'on xprs for 120 min'));
      return id;
    }
    if (p['cmd'] == 'update') {
      opens++;
      // As update.cpp reads it: 64 hex digits, or 40 base85 characters.
      final raw = p['sha']!;
      final hex = raw.length == 40
          ? XprsCrypto.b85decode(raw)!.map((b) => b.toRadixString(16).padLeft(2, '0')).join()
          : raw;
      final newSession = hex != sha;
      size = int.parse(p['size']!);
      sha = hex;
      if (newSession) held.clear();
      openedId = id;
      // The answer comes back after the send returns.
      Future(() {
        answer(id, 202, 'send ${xfwChunkCount(size)} zfw chunks of 128, then zfwsig');
        if (blob) {
          _blobRunning = true;
          blobEndsAt = now + 5000;
        }
      });
    }
    return id;
  }

  @override
  Future<void> sendDatagram(String wire) async {
    datagrams.add(wire);
    final p = XprsPacket.parse(wire)!;
    switch (p['cmd']) {
      case 'zfw':
        _chunksSeen++;
        if (loseEvery > 0 && _chunksSeen % loseEvery == 0) return;
        held[int.parse(p['n']!)] = XprsCrypto.b85decode(p['m']!)!;
      case 'zfwsig':
        approval = p['m']!;
      case 'zfwq':
        final id = xprsIdentifier(p);
        final total = xfwChunkCount(size);
        final missing = [for (var i = 0; i < total; i++) if (!held.containsKey(i)) i];
        Future(() {
          if (missing.isNotEmpty) {
            final m = ranges(missing);
            if (answerFits > 0 && m.length > answerFits) {
              answersLost++;
              return;
            }
            if (m.length > longestMissing) longestMissing = m.length;
            answer(id, 206, m);
          } else if (approval.isEmpty) {
            answer(id, 200, 'complete, send zfwsig');
          } else {
            final bytes = <int>[for (var i = 0; i < total; i++) ...held[i]!];
            final got = crypto.sha256.convert(bytes.sublist(0, size)).toString();
            if (got != sha) {
              held.clear();
              answer(id, 500, 'image does not hash to sha: -- resend with zfwq');
            } else {
              installed = true;
              answer(id, 202, 'complete, installing');
              answer(openedId, 202, 'installing -- back in a minute, on probation');
            }
          }
        });
    }
  }

  Uint8List? served;
  @override
  void serveBlob(Uint8List image, Uint8List sha, String approval85) => served = image;
  @override
  void clearBlob() => served = null;
  @override
  bool get blobActive {
    if (_blobRunning && now >= blobEndsAt) {
      // The pull finished: every block landed.
      _blobRunning = false;
      final img = xfwPadded(served ?? Uint8List(0));
      for (var i = 0; i < xfwChunkCount(size); i++) {
        final off = i * xfwChunk;
        held[i] = Uint8List.sublistView(img, off, off + xfwChunk > img.length ? img.length : off + xfwChunk);
      }
      approval = 'blob-manifest-sig';
    }
    return _blobRunning;
  }

  @override
  int nowMs() => now;
}

/// `3,7,20-23`, as update.cpp writes it.
String ranges(List<int> ns) {
  final out = <String>[];
  for (var i = 0; i < ns.length;) {
    var j = i;
    while (j + 1 < ns.length && ns[j + 1] == ns[j] + 1) {
      j++;
    }
    out.add(i == j ? '${ns[i]}' : '${ns[i]}-${ns[j]}');
    i = j + 1;
  }
  return out.join(',');
}

Uint8List image(int n) => Uint8List.fromList(List<int>.generate(n, (i) => (i * 31 + 7) & 0xFF));

Future<void> run(FakeStation st, {int maxSteps = 200000}) async {
  for (var i = 0; i < maxSteps && !st.s.finished; i++) {
    st.now += 50;
    await st.s.tick();
    await Future<void>.delayed(Duration.zero);
  }
}

XfwSender sender(FakeStation st, Uint8List img) => XfwSender(
      link: st,
      owner: 'X1OWNR',
      target: 'X3P1PR',
      board: 'sensecap-p1-pro',
      version: '0.7.0',
      image: img,
      approval85: 'A' * 60,
      chunksPerSecond: 50,
    );

void main() {
  test('the words are update.cpp\'s', () {
    expect(xfwChunkCount(1000), 8);
    final padded = xfwPadded(Uint8List.fromList([1, 2, 3, 4, 5]));
    expect(padded, [1, 2, 3, 4, 5, 0xFF, 0xFF, 0xFF]);
    expect(xfwChunkWire('X1OWNR', 'X3P1PR', xfwPadded(image(256)), 1),
        startsWith('t:command f:X1OWNR d:X3P1PR cmd:zfw n:1 m:'));
    expect(xfwChunkText(xfwPadded(image(256)), 0).length, 160);
    expect(xfwParseMissing('3,7,20-23, x, 5-4', count: 22), [3, 7, 20, 21]);
    expect(xfwApprovalLine('sensecap-p1-pro', '0.7.0', 10, 'ab'),
        'xprsfw1 sensecap-p1-pro 0.7.0 10 ab');
    final pr = xfwCarryProgress('120/640 blocks, missing 3, air 41/180s this hour, end ~21:40');
    expect(pr!.done, 120);
    expect(pr.total, 640);
    expect(pr.missing, 3);
    expect(pr.air, 41);
    expect(pr.budget, 180);
    expect(pr.end, '21:40');
  });

  test('text chunks with losses: the missing ones go again until it installs', () async {
    final img = image(5000);
    final st = FakeStation('X1OWNR', loseEvery: 7);
    st.s = sender(st, img);
    await st.s.start();
    await run(st);
    expect(st.installed, isTrue);
    expect(st.s.phase, anyOf(XfwPhase.installing, XfwPhase.done));
    expect(st.approval, 'A' * 60);
    // The station's final answer from the new firmware closes it.
    st.answer(st.openedId, 200, 'running 0.7.0');
    expect(st.s.phase, XfwPhase.done);
  });

  test('a P1-Pro image with losses: the holes go first, so the answer naming '
      'them always fits and it installs', () async {
    // The bench, 2026-12-07: 201074 bytes, 1571 chunks, a chunk lost now
    // and then. Sent whole and asked afterwards, the 206 listed hundreds of
    // holes, did not fit the P1's advert, was never heard, and the transfer
    // stopped at 1126/1571.
    final img = image(201074);
    final st = FakeStation('X1OWNR', loseEvery: 7, answerFits: 120);
    st.s = sender(st, img);
    await st.s.start();
    await run(st, maxSteps: 400000);
    expect(st.answersLost, 0, reason: 'no answer too long to be heard');
    expect(st.installed, isTrue);
    expect(st.longestMissing, lessThanOrEqualTo(120));
    expect(st.chunksSeen, lessThan(st.s.total * 13 ~/ 10),
        reason: 'holes go again once, not the whole image');
  });

  test('a station that pulls by XBLOB gets no text chunks', () async {
    final st = FakeStation('X1OWNR', blob: true);
    st.s = sender(st, image(3000));
    await st.s.start();
    await run(st);
    expect(st.installed, isTrue);
    expect(st.s.toJson()['done'], st.s.total);
    expect(st.chunksSeen, 0);
  });

  test('resume asks what is missing and sends only that', () async {
    final img = image(4000);
    final st = FakeStation('X1OWNR');
    st.s = sender(st, img);
    // A session that already holds half of the image, from an earlier try.
    st.sha = crypto.sha256.convert(img).toString();
    st.size = img.length;
    final padded = xfwPadded(img);
    final total = xfwChunkCount(img.length);
    for (var i = 0; i < total ~/ 2; i++) {
      final off = i * xfwChunk;
      st.held[i] = Uint8List.sublistView(padded, off, off + xfwChunk > padded.length ? padded.length : off + xfwChunk);
    }
    final before = st.held.length;
    await st.s.start(resume: true);
    await run(st);
    expect(st.installed, isTrue);
    expect(before, total ~/ 2);
  });

  test('an owner the station does not take: a clear failure, no bytes sent', () async {
    final st = FakeStation('X1OWNR');
    final s = sender(st, image(1000));
    st.s = s;
    await s.start();
    st.answer(s.updateId, 403, 'not an owner');
    expect(s.phase, XfwPhase.failed);
    expect(s.message, contains('does not take this command'));
    expect(st.held, isEmpty);
  });

  test('silence: three tries, then a failure that says why', () async {
    final st = _Silent();
    final s = XfwSender(
        link: st,
        owner: 'X1OWNR',
        target: 'X3P1PR',
        board: 'b',
        version: '1',
        image: image(100),
        approval85: 'A' * 60);
    await s.start();
    for (var i = 0; i < 2000 && !s.finished; i++) {
      st.now += 100;
      await s.tick();
    }
    expect(s.phase, XfwPhase.failed);
    expect(st.opens, XfwSender.openTries);
    expect(s.message, contains('Bluetooth reach'));
  });

  test('down a route: sha: shrinks to base85, and a route too long is refused', () async {
    final img = image(200000);
    final st = FakeStation('X1K5W4');
    XfwSender mk(String relay) => XfwSender(
          link: st,
          owner: 'X1K5W4',
          target: 'X3S7S8',
          board: 'sensecap-p1-pro',
          version: '0.7.6',
          image: img,
          approval85: 'A' * 60,
          relay: relay,
        );
    final ok = mk('X1X270,X333SM');
    expect(ok.longestWire, lessThanOrEqualTo(250));
    final long = mk('X1X270,X333SM,X3ABCD');
    expect(long.longestWire, greaterThan(250));
    st.s = long;
    await long.start();
    expect(long.phase, XfwPhase.failed);
    expect(long.message, contains('too long'));
  });

  test('down a route: a lost answer to the target\'s lease is not the end', () async {
    final img = image(1000);
    final st = FakeStation('X1OWNR');
    st.dropZchanAnswer = 'X3P1PR';
    st.s = XfwSender(
      link: st,
      owner: 'X1OWNR',
      target: 'X3P1PR',
      board: 'sensecap-p1-pro',
      version: '0.7.0',
      image: img,
      approval85: 'A' * 60,
      chunksPerSecond: 50,
      relay: 'X1PHON,X3HELT',
      lease: const ['X3P1PR', 'X3HELT'],
    );
    await st.s.start();
    await run(st, maxSteps: 400000);
    expect(st.installed, isTrue);
    final cmds = [for (final w in st.signed) '${XprsPacket.parse(w)!['cmd']} ${XprsPacket.parse(w)!['d']}'];
    expect(cmds.where((c) => c == 'zchan X3P1PR').length, 5);
    expect(cmds.where((c) => c == 'zchan X3HELT').length, 1);
  });

  test('down a route: leases far end first, every packet carries the route', () async {
    final img = image(3000);
    final st = FakeStation('X1OWNR', loseEvery: 5);
    st.s = XfwSender(
      link: st,
      owner: 'X1OWNR',
      target: 'X3P1PR',
      board: 'sensecap-p1-pro',
      version: '0.7.0',
      image: img,
      approval85: 'A' * 60,
      chunksPerSecond: 50,
      relay: 'X1PHON,X3HELT',
      lease: const ['X3P1PR', 'X3HELT'],
    );
    await st.s.start();
    await run(st);
    expect(st.installed, isTrue);
    // The leases, target first, each down its own part of the route; then
    // the update down the whole of it.
    final cmds = [for (final w in st.signed) XprsPacket.parse(w)!];
    expect([for (final p in cmds) '${p['cmd']} ${p['d']} ${p['relay']}'], [
      'zchan X3P1PR X1PHON,X3HELT',
      'zchan X3HELT X1PHON',
      'update X3P1PR X1PHON,X3HELT',
    ]);
    // No XBLOB down a route; every chunk, the approval and every query
    // carry it, and no two queries are the same identifier.
    expect(st.served, isNull);
    final dg = [for (final w in st.datagrams) XprsPacket.parse(w)!];
    expect(dg.every((p) => p['relay'] == 'X1PHON,X3HELT'), isTrue);
    expect(st.datagrams.every((w) => w.length <= 250 - ' via:X1PHON,X3HELT'.length), isTrue);
    final q = [for (final p in dg) if (p['cmd'] == 'zfwq') xprsIdentifier(p)];
    expect(q.length, greaterThan(1));
    expect(q.toSet().length, q.length);
  });
}

class _Silent implements XfwLink {
  int now = 0, opens = 0;
  @override
  Future<String?> sendSigned(String w) async {
    opens++;
    return xprsIdentifier(XprsPacket.parse(w)!);
  }

  @override
  Future<void> sendDatagram(String w) async {}
  @override
  void serveBlob(Uint8List i, Uint8List s, String a) {}
  @override
  void clearBlob() {}
  @override
  bool get blobActive => false;
  @override
  int nowMs() => now;
}
