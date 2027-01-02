// Changes of several people put into the list of a torrent
// (torrent_change.dart, torrent_fold_io.dart): what each may do, two who change
// the same file, what is taken back, and the folders still counted right.
import 'dart:io';

import 'package:reticulum/reticulum.dart' show NostrCrypto;
import 'package:test/test.dart';
import 'package:xprs_core/src/services/collections/collection_book_io.dart';
import 'package:xprs_core/src/services/collections/torrent_change.dart';
import 'package:xprs_core/src/services/collections/torrent_fold_io.dart';

String sha(int n) => n.toRadixString(16).padLeft(64, '0');

void main() {
  late Directory dir;
  late XprsCollectionBook b;
  final key = NostrCrypto.generateKeyPair().privateKeyHex;
  var n = 0;
  setUp(() async {
    n = 0;
    dir = Directory.systemTemp.createTempSync('torrent_fold_');
    b = await XprsCollectionBook.create('${dir.path}/a.zx', name: 'Films', signKey: key);
    await b.addRefs([
      (path: 'Talks/one.mp4', size: 100, shaHex: sha(1)),
      (path: 'Talks/two.mp4', size: 200, shaHex: sha(2)),
      (path: 'readme.txt', size: 5, shaHex: sha(3)),
    ], signKey: key, pieceLists: {'Talks/one.mp4': sha(91)});
  });
  tearDown(() async {
    await b.close();
    dir.deleteSync(recursive: true);
  });

  TorrentChangeBy by(String who, TorrentRole role, List<TorrentStep> steps, {String undoes = ''}) {
    final c = TorrentChange.decode(TorrentChange(steps, why: 'because', undoes: undoes).encode())!;
    return TorrentChangeBy(c, id: 'id${++n}', who: who, ts: 1000 + n, role: role);
  }

  Future<TorrentFolded?> fold(List<TorrentChangeBy> cs) => TorrentFold.fold(b, cs, signKey: key);
  Future<Map<String, String>> files() async => {for (final e in await b.entries()) e.path: e.shaHex};
  /// The counts kept of each folder are those of its files.
  Future<void> counted() async {
    final all = await b.entries();
    expect(await b.count(), all.length);
    expect(await b.bytes(), all.fold<int>(0, (s, e) => s + e.size));
    final top = await b.level('');
    for (final f in top['folders'] as List) {
      final under = all.where((e) => e.path.startsWith('${(f as Map)['name']}/'));
      expect((f['files'], f['bytes']), (under.length, under.fold<int>(0, (s, e) => s + e.size)), reason: '${f['name']}');
    }
  }

  test('a moderator adds, describes, moves and removes; the history says so and each is taken back', () async {
    final g = b.generation;
    final add = by('X1MODE', TorrentRole.moderator, [
      TorrentStep.add('Talks/2027/three.mp4', sha: sha(4), size: 400, list: sha(94), title: 'Three', tags: ['talk']),
      TorrentStep.add('Talks/2027/four.mp4', sha: sha(5), size: 50),
    ]);
    final r = (await fold([add]))!;
    expect(b.generation, g + 1, reason: 'one change is one version');
    expect(r.came.map((c) => c.$1), ['Talks/2027/three.mp4', 'Talks/2027/four.mp4']);
    expect(await b.pieceListOf('Talks/2027/three.mp4'), sha(94));
    expect((await b.describe('Talks/2027/three.mp4'))!.file.title, 'Three');
    await counted();
    expect(await fold([add]), isNull, reason: 'the same change again changes nothing');
    expect(b.generation, g + 1);

    await fold([
      by('X1MODE', TorrentRole.moderator, [
        TorrentStep.move('Talks/', 'Videos/'),
        TorrentStep.describe('Videos/one.mp4', was: sha(1), description: 'The first'),
        TorrentStep.remove('readme.txt', was: sha(3)),
      ])
    ]);
    expect(await files(), {
      'Videos/one.mp4': sha(1), 'Videos/two.mp4': sha(2),
      'Videos/2027/three.mp4': sha(4), 'Videos/2027/four.mp4': sha(5),
    });
    expect(await b.pieceListOf('Videos/one.mp4'), sha(91));
    expect((await b.describe('Videos/2027/three.mp4'))!.file.title, 'Three', reason: 'moved with what is said of it');
    await counted();
    final h = await TorrentFold.history(b);
    expect(h.map((x) => (x.id, x.added, x.moved, x.described, x.removed)), [('id2', 0, 4, 1, 1), ('id1', 2, 0, 0, 0)]);
    expect(h.first.canUndo, isTrue);

    final back = (await TorrentFold.undoOf(b, 'id2'))!;
    expect(back.undoes, 'id2');
    await fold([by('X1MODE', TorrentRole.moderator, back.steps, undoes: back.undoes)]);
    expect((await files()).keys, {'Talks/one.mp4', 'Talks/two.mp4', 'Talks/2027/three.mp4', 'Talks/2027/four.mp4', 'readme.txt'});
    expect((await b.describe('Talks/one.mp4'))!.file.description, anyOf(isNull, isEmpty));
    await counted();
  });

  test('the folder of the owner: one entry for several versions, taken back while it only added files', () async {
    Future<void> add(String id, List<(String, int)> fs) => b.addRefs(
        [for (final (p, n) in fs) (path: p, size: 10, shaHex: sha(n))],
        signKey: key, note: (db, wrote, first) => TorrentFold.noteFolder(db, id, 1000, wrote: wrote, first: first));
    final g = b.generation;
    await add('own-1', [('Talks/three.mp4', 4), ('Talks/one.mp4', 1)]);
    await add('own-1', [('Talks/four.mp4', 5)]);
    expect(b.generation, g + 2, reason: 'the entry is no version of its own');
    var h = (await TorrentFold.history(b)).single;
    // one.mp4 is listed with 100 bytes: another size is another file.
    expect((h.id, h.who, h.ts, h.added, h.updated, h.canUndo, h.folder), ('own-1', '', 1000, 3, 1, false, true));
    await add('own-2', [('Talks/five.mp4', 6)]);
    await add('own-2', [('Talks/six.mp4', 7)]);
    final back = (await TorrentFold.undoOf(b, 'own-2'))!;
    expect(back.undoes, 'own-2');
    expect(back.steps.map((s) => s.path), ['Talks/five.mp4', 'Talks/six.mp4']);
    await b.removeRefs(['Talks/two.mp4', 'not there'], signKey: key,
        note: (db, n) => TorrentFold.noteFolder(db, 'own-2', 2000, gone: n));
    h = (await TorrentFold.history(b)).first;
    expect((h.id, h.ts, h.added, h.removed, h.canUndo), ('own-2', 1000, 2, 1, false));
    await add('own-2', [('Talks/seven.mp4', 8)]);
    expect((await TorrentFold.history(b)).first.canUndo, isFalse, reason: 'not again after something was removed');
    await add('own-3', [for (var i = 0; i <= TorrentFold.undoMax; i++) ('many/$i', 100 + i)]);
    h = (await TorrentFold.history(b)).first;
    expect((h.added, h.canUndo), (TorrentFold.undoMax + 1, false));
    await counted();
  });

  test('a contributor changes only what they added', () async {
    await fold([
      by('X1CONT', TorrentRole.contributor, [TorrentStep.add('Talks/mine.mp4', sha: sha(7), size: 7)]),
      by('X1ELSE', TorrentRole.contributor, [TorrentStep.add('Talks/theirs.mp4', sha: sha(8), size: 8)]),
    ]);
    expect(await TorrentFold.addedBy(b, 'Talks/mine.mp4'), 'X1CONT');
    final r = (await fold([
      by('X1CONT', TorrentRole.contributor, [
        TorrentStep.remove('Talks/'),
        TorrentStep.describe('readme.txt', was: sha(3), title: 'Mine now'),
        TorrentStep.add('readme.txt', sha: sha(9), size: 1, was: sha(3)),
      ])
    ]))!;
    expect((await files()).keys, {'Talks/one.mp4', 'Talks/two.mp4', 'Talks/theirs.mp4', 'readme.txt'});
    expect(r.past.single.removed, 1);
    expect(r.past.single.skipped, 5);
    expect(r.past.single.some, contains('Talks/one.mp4: permission denied: added by another user'));
    expect(r.renamed, [('Talks/mine.mp4', '')]);
    await counted();
    // Moved by a moderator it is still theirs.
    await fold([by('X1MODE', TorrentRole.moderator, [TorrentStep.move('Talks/theirs.mp4', 'theirs.mp4', was: sha(8))])]);
    expect(await TorrentFold.addedBy(b, 'theirs.mp4'), 'X1ELSE');
  });

  test('two change the same file: the earlier one counts, the other is told of', () async {
    final r = (await fold([
      by('X1MODE', TorrentRole.moderator, [TorrentStep.move('readme.txt', 'about.txt', was: sha(3))]),
      by('X1TWOO', TorrentRole.moderator, [
        TorrentStep.move('readme.txt', 'info.txt', was: sha(3)),
        TorrentStep.add('about.txt', sha: sha(6), size: 6),
      ]),
    ]))!;
    expect((await files())['about.txt'], sha(3));
    expect((await files()).containsKey('info.txt'), isFalse);
    expect(r.past.last.some, ['readme.txt: no longer in the torrent', 'about.txt: a file with this name exists']);
    await counted();
  });

  test('the same changes come to the same list, in the list of the owner and in a copy', () async {
    await b.close();
    File('${dir.path}/a.zx').copySync('${dir.path}/copy.zx');
    b = await XprsCollectionBook.open('${dir.path}/a.zx');
    final copy = await XprsCollectionBook.open('${dir.path}/copy.zx');
    final cs = [
      by('X1MODE', TorrentRole.moderator, [TorrentStep.move('Talks/', 'Videos/')]),
      by('X1CONT', TorrentRole.contributor, [TorrentStep.add('Videos/new.mp4', sha: sha(7), size: 7)]),
    ];
    await fold(cs);
    for (final c in cs) {
      await TorrentFold.fold(copy, [c], signKey: '');
    }
    Future<List<(String, String, int)>> rows(XprsCollectionBook x) async =>
        [for (final e in await x.entries()) (e.path, e.shaHex, e.size)];
    expect(await rows(copy), await rows(b));
    await copy.close();
  });

  test('who has a role is in the signed list', () async {
    final roles = [
      (who: 'X1CONT', role: TorrentRole.contributor, key: sha(50), since: 10, until: null as int?),
      (who: 'X1MODE', role: TorrentRole.moderator, key: sha(51), since: 5, until: 99 as int?),
    ];
    expect(await TorrentFold.people(b), isEmpty);
    await TorrentFold.fold(b, const [], signKey: key, roles: roles);
    expect(await TorrentFold.people(b), roles);
    final g = b.generation;
    expect(await TorrentFold.fold(b, const [], signKey: key, roles: roles), isNull);
    expect(b.generation, g, reason: 'nobody changed: no new version');
  });

  test('a file packed in the list is moved and removed too', () async {
    final f = File('${dir.path}/note.md')..writeAsStringSync('hello');
    await b.add([(f.path, 'note.md'), (f.path, 'old.md')], signKey: key);
    final e = (await b.describe('note.md'))!.file;
    await fold([
      by('X1MODE', TorrentRole.moderator, [
        TorrentStep.move('note.md', 'Notes/note.md', was: e.shaHex),
        TorrentStep.remove('old.md', was: e.shaHex),
      ])
    ]);
    expect((await files()).keys, containsAll(['Notes/note.md']));
    expect((await files()).keys, isNot(anyOf(contains('note.md'), contains('old.md'))));
  });

  test('a change that is none is not taken', () {
    String one(String step) => '{"format":"${TorrentChange.format}"}\n$step';
    for (final s in [
      '{"do":"add","path":"../x","sha":"${sha(1)}","size":1}',
      '{"do":"add","path":"x.txt","size":1}',
      '{"do":"add","path":"x.txt","sha":"${sha(1)}"}',
      '{"do":"move","path":"a/","to":"a/b/"}',
      '{"do":"move","path":"a.txt","to":"b.txt"}',
      '{"do":"remove","path":"a.txt"}',
      '{"do":"other","path":"a.txt"}',
      'nothing',
    ]) {
      expect(TorrentChange.decode(one(s)), isNull, reason: s);
    }
    expect(TorrentChange.decode('{"format":"${TorrentChange.format}"}'), isNull);
    expect(TorrentChange.decode(one('{"do":"remove","path":"a/"}')), isNotNull);
  });
}
