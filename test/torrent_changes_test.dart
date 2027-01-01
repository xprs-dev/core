// A torrent several people build while its owner sleeps
// (torrent_log_io.dart, torrent_changes_io.dart): the archive keeps what a
// moderator and a contributor change and tells everybody, a reader sees it at
// once, the owner puts it into the signed list, and both are the same.
import 'dart:io';
import 'dart:typed_data';

import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/collections/collection_book_io.dart';
import 'package:xprs_core/src/services/collections/collection_pool_io.dart';
import 'package:xprs_core/src/services/collections/collection_served_io.dart' show collectionCallsignOf;
import 'package:xprs_core/src/services/collections/collection_state_io.dart';
import 'package:xprs_core/src/services/collections/torrent_change.dart';
import 'package:xprs_core/src/services/collections/torrent_changes_io.dart';
import 'package:xprs_core/src/services/collections/torrent_fold_io.dart';
import 'package:xprs_core/src/services/collections/torrent_log_io.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';
import 'package:xprs_core/src/services/xprs/xprs_vocab.dart' show xprsNowTs;

Uint8List _hex(String h) =>
    Uint8List.fromList([for (var i = 0; i < h.length; i += 2) int.parse(h.substring(i, i + 2), radix: 16)]);
String sha(int n) => n.toRadixString(16).padLeft(64, '0');

class _Who {
  _Who(String cls) {
    final k = NostrCrypto.generateKeyPair();
    hex = k.publicKeyHex;
    secret = k.privateKeyHex;
    d = BigInt.parse(secret, radix: 16);
    call = cls == 'X6' ? collectionCallsignOf(hex) : '$cls${NostrCrypto.deriveCallsign(hex)}';
  }
  late final String call, hex, secret;
  late final BigInt d;
  String get npub => NostrCrypto.encodeNpub(hex);
  XprsPacket says(String rest) => xprsSign(XprsPacket.parse(rest.replaceFirst(' ', ' f:$call '))!, d);
}

/// One device: its log and its changes.
class _Device {
  _Device(this.dir, this.name, int Function() now, Map<String, Uint8List> known, {required this.answers, required String x6}) {
    log = TorrentLog.debugFresh()
      ..answersFor = ((c) => answers && c == x6)
      ..reads = ((c) => c == x6)
      ..devicesOf = ((c) => ['X3OWNR', 'X3ARCH'])
      ..keyOf = ((c) => known[c])
      ..now = now;
    changes = TorrentChanges.debugFresh(log)
      ..now = now
      ..changed = ((_) => shown++);
  }
  final Directory dir;
  final String name;
  final bool answers;
  late final TorrentLog log;
  late final TorrentChanges changes;
  int shown = 0;
  String get at => '${dir.path}/$name';
  Future<void> start() async {
    await log.start('$at/log.zx');
    await changes.start(at);
  }

  Future<void> stop() async {
    await changes.stop();
    log.stop();
  }
}

void main() {
  late Directory dir;
  late _Device archive, reader, owner;
  late _Who x6, mod, cont, stranger;
  late String ownList, readList;
  var now = 0, n = 0;
  final online = <String, _Device>{};
  var reads = 0;

  String ts() => xprsNowTs(now += 1000);

  setUp(() async {
    now = DateTime.now().millisecondsSinceEpoch - 3600000;
    n = reads = 0;
    dir = Directory.systemTemp.createTempSync('torrent_changes_');
    x6 = _Who('X6');
    mod = _Who('X1');
    cont = _Who('X1');
    stranger = _Who('X1');
    final known = {x6.call: _hex(x6.hex), stranger.call: _hex(stranger.hex)};
    archive = _Device(dir, 'archive', () => now, known, answers: true, x6: x6.call);
    reader = _Device(dir, 'reader', () => now, known, answers: false, x6: x6.call);
    owner = _Device(dir, 'owner', () => now, known, answers: true, x6: x6.call);
    online
      ..clear()
      ..addAll({'X3ARCH': archive, mod.call: archive, cont.call: archive, stranger.call: archive});
    for (final d in [archive, reader, owner]) {
      d.changes.range = (_, holder, ref, off, len) async {
        reads++;
        final h = _hex(TorrentChanges.shaOf(ref));
        final from = online[holder]?.changes;
        final b = await from?.readRangeAsync(h, off, len);
        return b == null ? null : (b, 0);
      };
    }
    ownList = '${owner.at}/own.zx';
    readList = '${reader.at}/list.zx';
    await Directory(owner.at).create(recursive: true);
    await Directory(reader.at).create(recursive: true);
    final b = await XprsCollectionBook.create(ownList, name: 'Films', signKey: x6.secret);
    await b.addRefs([(path: 'Talks/one.mp4', size: 100, shaHex: sha(1)), (path: 'readme.txt', size: 5, shaHex: sha(3))],
        signKey: x6.secret);
    await b.close();
    File(ownList).copySync(readList);
    reader.changes.listOf = (c) => (path: readList, key: '');
    owner.changes
      ..listOf = ((c) => (path: ownList, key: x6.secret))
      ..act = ((c, act, {to = ''}) async {
        final p = x6.says('t:moderate d:$c ts:${ts()} ${[for (final e in act.entries) '${e.key}:${e.value}'].join(' ')}');
        owner.log.keep(p);
        archive.log.keep(p);
      });
    await archive.start();
    await reader.start();
    await owner.start();
  });
  tearDown(() async {
    for (final d in [archive, reader, owner]) {
      await d.stop();
    }
    await CollectionBookPool.instance.closeAll();
    CollectionState.closeAll();
    dir.deleteSync(recursive: true);
  });

  /// [who] says a change; the archive has its content, as their device gives it.
  Future<XprsPacket> change(_Who who, List<TorrentStep> steps, {String about = ''}) async {
    final a = await archive.changes.write(TorrentChange(steps, why: 'number ${++n}'));
    return who.says('t:file d:${x6.call} ts:${ts()} file:${a.ref.replaceFirst('file:', '')} size:${a.size} tag:collection'
        '${about.isEmpty ? '' : ' r:$about'} m:number $n');
  }

  XprsPacket grant(_Who by, _Who to, {bool moderator = false}) =>
      by.says('t:moderate d:${x6.call} ts:${ts()} grant:${to.call}${moderator ? ' role:mod' : ''} k:${to.npub}');

  /// [d] asks the archive, and hears what it tells [who].
  Future<List<String>> ask(_Device d, _Who who) async {
    final said = archive.log.answer(
        who.says('t:command d:X3ARCH ts:${ts()} cmd:history only:${x6.call}'), who.call, x6.call);
    for (final w in said) {
      d.log.keep(XprsPacket.parse(w)!);
    }
    await quiet(d);
    return said;
  }

  Future<Map<String, String>> files(_Device d, String list) => CollectionBookPool.instance
      .use(d.changes.shown(list), (b) async => {for (final e in await b.entries()) e.path: e.shaHex});

  test('a moderator and a contributor change it while the owner sleeps; readers see it, the owner signs it', () async {
    await owner.stop();
    for (final p in [grant(x6, mod, moderator: true), grant(mod, cont)]) {
      expect(archive.log.keep(p), isTrue);
    }
    final a = await change(mod, [TorrentStep.move('Talks/', 'Videos/')]);
    final b = await change(cont, [TorrentStep.add('Videos/new.mp4', sha: sha(7), size: 70)]);
    final c = await change(stranger, [TorrentStep.add('Videos/spam.mp4', sha: sha(8), size: 80)]);
    final d = await change(cont, [TorrentStep.remove('Videos/one.mp4', was: sha(1))]);
    for (final p in [a, b, c, d]) {
      expect(archive.log.keep(p), isTrue);
    }

    // Anybody hears who has a role and what counts, and not what waits.
    final said = await ask(reader, _Who('X1'));
    expect(said, hasLength(5));
    expect(said, isNot(contains(c.encode())));
    expect(await files(reader, readList), {'Videos/one.mp4': sha(1), 'Videos/new.mp4': sha(7), 'readme.txt': sha(3)});
    expect(reader.changes.shown(readList), isNot(readList));
    final h = await reader.changes.history(x6.call);
    expect(h.map((x) => (x['who'], x['waits'], x['skipped'] ?? 0)), [(cont.call, true, 1), (cont.call, true, 0), (mod.call, true, 0)]);
    expect(await reader.changes.roleOf(x6.call, cont.call), TorrentRole.contributor);

    // After a restart as well, and nothing is fetched again.
    final fetched = reads;
    await reader.stop();
    await reader.start();
    await reader.changes.settle(x6.call);
    expect((await files(reader, readList)).keys, contains('Videos/new.mp4'));
    expect(reads, fetched);

    // The owner wakes, and asks as it always does.
    await owner.start();
    await ask(owner, x6);
    final signed = await files(owner, ownList);
    expect(signed, await files(reader, readList));
    expect(owner.changes.shown(ownList), ownList);
    await CollectionBookPool.instance.use(ownList, (b) async {
      expect((await TorrentFold.people(b)).map((p) => (p.who, p.role, p.key)),
          unorderedEquals([(mod.call, TorrentRole.moderator, mod.hex), (cont.call, TorrentRole.contributor, cont.hex)]));
      expect(await b.admin(), x6.npub);
    });
    // Nobody is told of them any more; what waits still does.
    final after = archive.log.answer(
        x6.says('t:command d:X3ARCH ts:${ts()} cmd:history only:${x6.call}'), cont.call, x6.call);
    expect(after.where((w) => w.startsWith('t:file')), isEmpty);
    expect(archive.log.waitingChanges(x6.call).map((s) => s.id), [xprsIdentifier(c)]);

    // The new list reaches the reader: no working copy is needed.
    File(ownList).copySync(readList);
    await CollectionBookPool.instance.use(readList, (b) => b.reload());
    await reader.changes.settle(x6.call);
    expect(reader.changes.shown(readList), readList);
    expect(Directory('${reader.at}/.shown').listSync(), isEmpty);
    expect(await files(reader, readList), signed);
  });

  test('what somebody sent counts when a moderator accepts it; a part of it, or a no', () async {
    archive.log.keep(grant(x6, mod, moderator: true));
    final a = await change(stranger, [TorrentStep.add('Videos/a.mp4', sha: sha(10), size: 1)]);
    final b = await change(stranger, [TorrentStep.add('b.mp4', sha: sha(11), size: 1), TorrentStep.add('c.mp4', sha: sha(12), size: 1)]);
    final c = await change(stranger, [TorrentStep.add('d.mp4', sha: sha(13), size: 1)]);
    for (final p in [a, b, c]) {
      expect(archive.log.keep(p), isTrue);
    }
    expect(archive.log.keep(await change(stranger, [TorrentStep.add('e.mp4', sha: sha(14), size: 1)])), isFalse,
        reason: 'three a day from one person');
    // A moderator hears what waits.
    expect(await ask(reader, mod), containsAll([a.encode(), b.encode(), c.encode()]));
    expect((await reader.changes.waiting(x6.call)).map((w) => w.change?.added), [1, 2, 1]);

    final part = await change(mod, [TorrentStep.add('Videos/c.mp4', sha: sha(12), size: 1)], about: xprsIdentifier(b));
    for (final p in [
      mod.says('t:moderate d:${x6.call} ts:${ts()} r:${xprsIdentifier(a)} add:file'),
      part,
      mod.says('t:moderate d:${x6.call} ts:${ts()} r:${xprsIdentifier(c)} hide:message m:not about this'),
    ]) {
      expect(archive.log.keep(p), isTrue);
    }
    // A yes of somebody who decides nothing.
    archive.log.keep(stranger.says('t:moderate d:${x6.call} ts:${ts()} r:${xprsIdentifier(c)} add:file'));
    expect(archive.log.waitingChanges(x6.call), isEmpty);
    expect([for (final p in [a, b, c]) archive.log.fateOf(x6.call, xprsIdentifier(p)).state], ['accepted', 'part', 'refused']);
    expect(archive.log.fateOf(x6.call, xprsIdentifier(c)).words, 'not about this');
    // Who sent it hears all three, others only what counts.
    expect(await ask(reader, stranger), hasLength(greaterThanOrEqualTo(4)));
    await ask(owner, x6);
    expect((await files(owner, ownList)).keys, {'Talks/one.mp4', 'readme.txt', 'Videos/a.mp4', 'Videos/c.mp4'});
    await CollectionBookPool.instance.use(ownList, (b) async {
      expect(await TorrentFold.addedBy(b, 'Videos/a.mp4'), stranger.call);
      expect((await TorrentFold.history(b)).map((h) => (h.who, h.by)), [(mod.call, ''), (stranger.call, mod.call)]);
    });
  });

  test('a role ends: what came before counts, what is dated before and comes long after does not', () async {
    archive.log
      ..keep(grant(x6, mod, moderator: true))
      ..keep(grant(x6, cont));
    final before = await change(cont, [TorrentStep.add('a.mp4', sha: sha(20), size: 1)]);
    final hidden = await change(cont, [TorrentStep.add('late.mp4', sha: sha(21), size: 1)]);
    archive.log.keep(before);
    expect(archive.log.keep(mod.says('t:moderate d:${x6.call} ts:${ts()} revoke:${cont.call}')), isTrue);
    final after = await change(cont, [TorrentStep.add('b.mp4', sha: sha(22), size: 1)]);
    archive.log.keep(after);
    expect(archive.log.counting(x6.call).map((s) => s.id), [xprsIdentifier(before)]);
    now += TorrentLog.lateFor.inMilliseconds + 1000;
    expect(archive.log.keep(hidden), isFalse);
    // A moderator names no moderator and takes none away.
    archive.log
      ..keep(grant(mod, stranger, moderator: true))
      ..keep(mod.says('t:moderate d:${x6.call} ts:${ts()} revoke:${mod.call}'));
    expect(archive.log.roleAt(x6.call, stranger.call, now), TorrentRole.none);
    expect(archive.log.roleAt(x6.call, mod.call, now), TorrentRole.moderator);
  });

  test('somebody with a key that makes the same callsign is not the one who was named', () async {
    archive.log.keep(grant(x6, cont));
    final other = _Who('X1');
    final a = await archive.changes.write(TorrentChange([TorrentStep.add('a.mp4', sha: sha(20), size: 1)]));
    final forged = xprsSign(
        XprsPacket.parse('t:file f:${cont.call} d:${x6.call} ts:${ts()} file:${a.ref.replaceFirst('file:', '')} size:${a.size} tag:collection')!,
        other.d);
    expect(archive.log.keep(forged), isFalse);
    expect(archive.log.counting(x6.call), isEmpty);
  });

  test('a change whose content is not to be had does not keep the others out for good', () async {
    await ask(owner, x6);
    owner.log.keep(grant(x6, cont));
    final gone = cont.says('t:file d:${x6.call} ts:${ts()} file:${'A' * 43}.zx size:900 tag:collection');
    final there = await change(cont, [TorrentStep.add('a.mp4', sha: sha(20), size: 1)]);
    owner.log
      ..keep(gone)
      ..keep(there);
    await quiet(owner);
    expect((await files(owner, ownList)).keys, isNot(contains('a.mp4')), reason: 'the earlier one may still come');
    now += TorrentChanges.waitFor.inMilliseconds + 1;
    await owner.changes.settle(x6.call);
    expect((await files(owner, ownList)).keys, contains('a.mp4'));
  });
}

/// Until [d] has fetched and put in what it heard.
Future<void> quiet(_Device d) async {
  for (var i = 0; i < 4; i++) {
    await d.changes.idle();
  }
}
