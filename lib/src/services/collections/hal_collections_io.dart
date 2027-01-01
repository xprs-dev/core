/*
 * hal_collections, the host side: one JSON request against the collections
 * on this device (XprsCollectionShelf, app/docs/plan-collections-impl.md §4.2),
 * for every host that runs wapps: the app, and the keeper of the `xprs` command
 * (terminal/client/torrent_keeper_io.dart), whose person is at a terminal
 * ([TorrentDesk]). The web build has none (it does not compile zx archives).
 */
import 'dart:async';

import 'package:reticulum/reticulum.dart' show PieceOrder;

import '../log_service.dart';
import '../preferences_service.dart';
import 'collection_follow_io.dart';
import 'collection_ref.dart';
import 'collection_shelf_io.dart';
import 'torrent_desk_io.dart';
import 'torrent_twin_io.dart';
import 'xprs_keep_for.dart';

/// What a request asks: [value] to write back (a list, a map, an answer), or
/// only [code] (0 queued, -1 malformed, -3 not ready). [desk]: the person is at
/// a terminal, and may ask what only such a one does.
///
/// While the other program of this person runs (TorrentTwin), what is about a
/// torrent of that one goes there. [local]: it came from there, so it is about
/// one here; [show] then shows a file to whoever asked.
({int code, Object? value}) halCollectionsRequest(Map<String, dynamic> req,
    {TorrentDesk? desk, TorrentShow? show, bool local = false}) {
  if (!local) {
    final r = TorrentTwin.instance.route(req, desk);
    if (r != null) return r;
  }
  final shelf = XprsCollectionShelf.instance;
  final follows = XprsCollectionFollows.instance;
  String s(String k) => (req[k] ?? '').toString();
  final tag = s('req');
  String key() => '${s('id')}|${s('prefix')}';
  const queued = (code: 0, value: null);
  ({int code, Object? value}) later(Future<Object?> Function() work) {
    unawaited(shelf.answerLater(tag, work));
    return queued;
  }

  if (desk != null) {
    final r = _atDesk(desk, s);
    if (r != null) return r;
  }
  switch (s('op')) {
    case 'list':
      return (code: 0, value: [for (final r in shelf.list()) r.toJson()]);
    case 'caps':
      // Every host makes collections: the host's picker (fs.pick) reaches a
      // phone's folders too, asking for the access it needs.
      return (code: 0, value: const {'write': true});
    case 'result':
      final r = shelf.takeResult(tag);
      return r == null ? (code: -3, value: null) : (code: 0, value: r);
    case 'create':
      shelf.create(tag, s('name'), s('folder'), private: s('private') == 'true', zx: s('zx') == 'true');
      return queued;
    case 'add':
      shelf.add(tag, s('id'), s('from'), at: s('at'));
      return queued;
    case 'browse':
      shelf.browse(tag, s('id'), s('prefix'));
      return queued;
    case 'describe':
      shelf.describe(tag, s('id'), s('path'), sha: s('sha'));
      return queued;
    // A torrent's reference to a path in it, and where one leads
    // (collection_ref.dart): written and read by the same best match.
    case 'reference':
      shelf.reference(tag, s('id'), s('path'), version: s('version') == '1');
      return queued;
    // What an address names (ref), at once: {x6, whole?, place, here}; -4
    // when it is none.
    case 'read':
      final r = shelf.readRef(s('ref'));
      return r == null ? (code: -4, value: null) : (code: 0, value: r);
    case 'resolve':
      shelf.resolve(tag, s('id'), s('ref'));
      return queued;
    // Torrents and files of others, by words ('q'), at the archives.
    case 'find':
      if (s('q').isEmpty) break;
      shelf.find(tag, s('q'));
      return queued;
    // What a picture in a torrent looks like, as a question for 'find'.
    case 'likeness':
      if (s('id').isEmpty || s('path').isEmpty) break;
      shelf.likeness(tag, s('id'), s('path'));
      return queued;
    case 'search':
      shelf.search(tag, s('id'), s('q'));
      return queued;
    // What a file of an own collection is: title, description, tags
    // (comma-separated), in a new signed version.
    case 'describe_as':
      if (s('id').isEmpty || s('path').isEmpty) break;
      shelf.describeAs(tag, s('id'), s('path'),
          title: s('title'),
          description: s('description'),
          tags: s('tags').split(','));
      return queued;
    // What this device shares and what it cost (CollectionStats).
    case 'stats':
      return (code: 0, value: shelf.stats());
    case 'open':
      shelf.open(tag, s('id'), s('path'),
          generation: int.tryParse(s('generation')) ?? 0,
          to: show == null ? null : (file) async => (await show(file)).isEmpty);
      return queued;
    // A video or a song, played while the rest of it comes.
    case 'play':
      if (s('id').isEmpty || s('path').isEmpty) break;
      shelf.play(tag, s('id'), s('path'),
          to: show == null
              ? null
              : (url, {required name, required type}) async => (await show('$url', type: type)).isEmpty);
      return queued;
    // A file of a followed torrent, a folder of it ('path') or all of it
    // (no path), fetched from whoever has it; `order`: any | sequential,
    // `now`: before the others.
    case 'download':
      if (s('id').isEmpty) break;
      shelf.download(tag, s('id'), s('path'),
          order: s('order'), now: s('now') == 'true');
      return queued;
    // What is being fetched and what was, of one torrent ('id') or all.
    case 'downloads':
      return (
        code: 0,
        value: [
          for (final d in shelf.downloads.all)
            if (s('id').isEmpty || d.x6 == s('id')) d.view()
        ]
      );
    // One of them by its hash ('sha').
    case 'download_pause':
      shelf.downloads.pause(s('sha'));
      return queued;
    case 'download_resume':
      shelf.downloads.resume(s('sha'));
      return queued;
    case 'download_remove':
      unawaited(shelf.downloads
          .remove(s('sha'), deleteFile: s('file') == 'true')
          .then((_) => shelf.note(tag, null)));
      return queued;
    case 'download_order':
      shelf.downloads.setOrder(
          s('sha'),
          s('order') == 'sequential'
              ? PieceOrder.sequential
              : PieceOrder.any);
      return queued;
    case 'follow':
      // An X6 needs no holder: the core asks the archivers where it is.
      if (s('id').isEmpty || (s('holder').isEmpty && !s('id').toUpperCase().startsWith('X6'))) break;
      // The whole address (what `read` said), so no other key gets in.
      final whole = parseTorrentRef(s('whole'));
      unawaited(follows.follow(s('id'), s('holder').toUpperCase(),
          key: whole?.key ?? '',
          prefix: s('prefix'),
          name: s('name'),
          private: s('private') == 'true',
          // Followed privately: this device gives nothing of it to others.
          alone: s('alone').isEmpty ? null : s('alone') == 'true',
          unsure: s('private') == 'unsure',
          mode: CollectionFetchMode.values.firstWhere((m) => m.name == s('mode'),
              orElse: () => CollectionFetchMode.notify)));
      return queued;
    case 'keep':
      if (s('id').isEmpty || s('holder').isEmpty) break;
      unawaited(shelf.keep(s('id'), s('holder').toUpperCase()));
      return queued;
    case 'unfollow':
      unawaited(_leave(shelf, s, () => shelf.unfollow(key())));
      return queued;
    case 'ask':
      unawaited(follows.askNow(key()));
      return queued;
    case 'clear':
      unawaited(follows.clearNews(key()));
      return queued;
    case 'mode':
      final m = CollectionFetchMode.values.where((m) => m.name == s('mode')).firstOrNull;
      if (m == null) break;
      unawaited(follows.setMode(key(), m));
      return queued;
    // Follow privately, or like everything else ('on').
    case 'alone':
      unawaited(shelf.setAlone(key(), s('on') == 'true'));
      return queued;
    // Where the copies are, asked now: {of, here:{whole,files}, rows:[{call,
    // whole?,files?,away?,answer?}]}.
    case 'copies':
      if (s('id').isEmpty) break;
      shelf.copies(tag, s('id'));
      return queued;
    // Ask a device to keep a whole copy ('on'), or to give it up.
    case 'keep_on':
      if (s('id').isEmpty || s('device').isEmpty) break;
      shelf.askKeep(tag, s('id'), s('device'), on: s('on') != 'false');
      return queued;
    // What this device gives to others: read, or set with 'mb', 'on', or
    // 'call' and 'gb' (0 takes it back).
    case 'sharing':
      return _sharing(s);
    case 'forget':
      unawaited(_leave(shelf, s, () => shelf.forget(s('id'))));
      return queued;
    case 'cancel':
      shelf.cancel(s('id'));
      return queued;
    // Submissions (plan-collections §2b.3).
    case 'submissions':
      return (code: 0, value: shelf.submissions(s('id')));
    // A file or folder of this device, for a torrent of somebody else: added
    // at once by who has a role in it, else offered; what was
    // sent before, and what became of it.
    case 'send':
      if (s('id').isEmpty || s('from').isEmpty) break;
      return later(() => shelf.addToOthers(s('id'), s('from'), at: s('at'), why: s('note')));
    // What moderators and contributors do in a torrent of somebody else, and
    // its owner too (torrent_team_io.dart). Each answers {change, skipped?,
    // some?}.
    case 'take_out':
      if (s('id').isEmpty || s('path').isEmpty) break;
      return later(() => shelf.removeFrom(s('id'), s('path'), why: s('note')));
    case 'move':
      if (s('id').isEmpty || s('path').isEmpty || s('to').isEmpty) break;
      return later(() => shelf.moveIn(s('id'), s('path'), s('to'), why: s('note')));
    case 'undo':
      if (s('id').isEmpty || s('change').isEmpty) break;
      return later(() => shelf.undo(s('id'), s('change')));
    // What happened to it, the newest first: {rows}.
    case 'history':
      if (s('id').isEmpty) break;
      return later(() async => {'rows': await shelf.historyOf(s('id'))});
    // Who has which role, and the person here: {me, open, rows, stopped?}.
    case 'team':
      if (s('id').isEmpty) break;
      return later(() => shelf.team(s('id')));
    // May everybody send files to an own torrent ('on')?
    case 'sending':
      if (s('id').isEmpty) break;
      unawaited(shelf.setSending(s('id'), s('on') == 'true').then((e) => shelf.note(tag, e)));
      return queued;
    case 'stop_sender':
      if (s('id').isEmpty || s('who').isEmpty) break;
      unawaited(shelf.stopSender(s('id'), s('who')).then((e) => shelf.note(tag, e)));
      return queued;
    // Where its files are kept: in ZX archives ('zx') or in folders. Said back at
    // once, the work is told as every work is.
    case 'keep_files':
      if (s('id').isEmpty) break;
      return later(() => shelf.keepFiles(s('id'), zx: s('zx') == 'true'));
    case 'kept_how':
      if (s('id').isEmpty) break;
      return later(() => shelf.keptHow(s('id')));
    case 'free_room':
      if (s('id').isEmpty) break;
      return later(() => shelf.freeRoom(s('id')));
    // Earlier contents of a file, and one of them back.
    case 'contents':
      if (s('id').isEmpty || s('path').isEmpty) break;
      return later(() => shelf.contentsOf(s('id'), s('path')));
    case 'bring_back':
      if (s('id').isEmpty || s('path').isEmpty || s('sha').isEmpty) break;
      return later(() => shelf.bringBack(s('id'), s('path'), s('sha')));
    // The whole torrent as one file, and such a file opened.
    case 'save_as_one':
      if (s('id').isEmpty || s('to').isEmpty) break;
      return later(() => shelf.saveAsOne(s('id'), s('to')));
    case 'open_one':
      if (s('from').isEmpty) break;
      return later(() => shelf.openOne(s('from')));
    // What was sent and waits: {rows: [{sub, from, words, files, bytes, rows}]}.
    case 'requests':
      if (s('id').isEmpty) break;
      return later(() async => {'rows': await shelf.requests(s('id'))});
    case 'sent':
      return (code: 0, value: shelf.sent(s('id')));
    // `only`: these files of it, by their `n`; `at`: into this folder instead.
    case 'accept':
      if (!shelf.isChange(s('id'), s('sub'))) {
        shelf.accept(tag, s('id'), s('sub'));
        return queued;
      }
      return later(() => shelf.acceptChange(s('id'), s('sub'),
          at: s('at'), only: s('only').isEmpty ? null : [for (final n in s('only').split(',')) ?int.tryParse(n.trim())]));
    case 'refuse':
      unawaited(shelf.isChange(s('id'), s('sub'))
          ? shelf.refuseChange(s('id'), s('sub'), why: s('note')).then((_) => shelf.note(tag, null))
          : shelf.refuse(s('id'), s('sub')));
      return queued;
    // Moderators of an own collection (plan-collections §2b.2).
    case 'moderators':
      return (code: 0, value: shelf.moderators(s('id')));
    case 'appoint':
      unawaited(shelf.appoint(s('id'), s('who'), role: s('role').isEmpty ? 'mod' : s('role')).then((e) => shelf.note(tag, e)));
      return queued;
    case 'dismiss':
      unawaited(shelf.dismiss(s('id'), s('who')));
      return queued;
    // Who an own private collection is shared with (plan-collections §2e).
    case 'members':
      return (code: 0, value: shelf.members(s('id')));
    case 'invite':
      if (s('id').isEmpty || s('who').isEmpty) break;
      unawaited(shelf.invite(s('id'), s('who'), under: s('under')).then((e) => shelf.note(tag, e)));
      return queued;
    case 'uninvite':
      unawaited(shelf.removeMember(s('id'), s('who')));
      return queued;
    case 'answer':
      unawaited(shelf.answerAsked(s('id'), s('yes') == 'true'));
      return queued;
    // Who sees an own collection, changed after it was made: `private`
    // true or false. Answers [req] with `{}` or `{error}`.
    case 'privacy':
      if (s('id').isEmpty) break;
      unawaited(shelf.setPrivate(s('id'), s('private') == 'true').then((e) => shelf.note(tag, e)));
      return queued;
    // Where an own collection's files come from on this device.
    case 'sources':
      return (code: 0, value: shelf.sources(s('id')));
    // Look at its sources again: new and changed files are listed.
    // `asked`: its owner tapped Refresh (whatever its size, however lately).
    case 'rescan':
      if (s('id').isEmpty) break;
      unawaited(shelf.rescan(s('id'), asked: s('asked') == 'true'));
      return queued;
  }
  return (code: -1, value: null);
}

/// Removes a torrent: what its ZX archives hold is extracted first, or deleted with
/// them (`files:delete`). What fails is said by the work itself, and nothing is removed.
Future<void> _leave(XprsCollectionShelf shelf, String Function(String k) s, Future<void> Function() go) async {
  try {
    // A followed folder of a torrent goes alone.
    if (s('prefix').isEmpty) await shelf.leaveArchives(s('id'), delete: s('files') == 'delete');
  } catch (e) {
    LogService.instance.add('collections: ${s('id')} not removed: $e');
    return;
  }
  await go();
}

({int code, Object? value}) _sharing(String Function(String k) s) {
  final shelf = XprsCollectionShelf.instance;
  final p = PreferencesService.instanceSync;
  if (p == null) return (code: -3, value: null);
  final mb = int.tryParse(s('mb')), gb = double.tryParse(s('gb').replaceAll(',', '.'));
  if (mb != null) p.torrentHostMb = mb;
  if (s('on').isNotEmpty) p.xprsHosting = s('on') == 'true';
  if (s('call').isNotEmpty && gb != null) {
    XprsKeepFor.instance.allow(s('call'), (gb * 1000000000).round());
  }
  if (mb != null || s('on').isNotEmpty) shelf.hostAll();
  return (code: 0, value: {
    'on': p.xprsHosting,
    'mb': p.torrentHostMb,
    'used': [for (final d in shelf.downloads.all) if (d.hosted) d.have].fold<int>(0, (n, x) => n + x),
    'kept': [
      for (final r in shelf.list())
        if (r.keptFor.isNotEmpty) {'id': r.id, 'name': r.name, 'for': r.keptFor, 'bytes': r.hosted}
    ],
    'allowed': [
      for (final e in XprsKeepFor.instance.allowed.entries) {'call': e.key, 'bytes': e.value}
    ],
  });
}

/// The requests of a terminal (TorrentDesk); null: one that every host has.
({int code, Object? value})? _atDesk(TorrentDesk desk, String Function(String k) s) {
  final shelf = XprsCollectionShelf.instance;
  final id = s('id'), path = s('path');
  // An answer that takes its time: said as every answer is (`result`).
  ({int code, Object? value}) later(Future<Object?> Function() work) {
    unawaited(shelf.answerLater(s('req'), work));
    return (code: 0, value: null);
  }

  switch (s('op')) {
    // What is wanted here and how far it is, at once.
    case 'rows':
      return (code: 0, value: desk.rows());
    // A level as 'browse' answers it, with what is here of each folder.
    case 'level':
      return later(() async {
        final l = await shelf.answerTo((q) => shelf.browse(q, id, path));
        desk.weigh(id, path, l);
        return l;
      });
    // An address ('ref'), looked into: {id, path, name}.
    case 'look':
      return later(() => desk.lookInto(s('ref')));
    // A torrent that is here, asked for news: {fresh}.
    case 'news':
      return later(() async => {'fresh': await desk.look(id)});
    // Download 'path' of it, into the folder 'to' when one is named.
    case 'fetch':
      return later(() => desk.fetch(id, path, to: s('to').isEmpty ? '' : desk.pathOf(s('to'))));
    // All of 'path' stopped ('on') or let go on: how many files, at once.
    case 'hold':
      return (code: 0, value: {'files': desk.hold(id, path, on: s('on') == 'true')});
    case 'drop':
      return later(() => desk.drop(id, files: s('files') == 'true'));
    // A whole copy here ('on'), or only what was fetched.
    case 'whole':
      return later(() async {
        await desk.whole(id, s('on') == 'true');
        return const <String, Object?>{};
      });
    // A folder of this computer.
    case 'give':
      return later(() => desk.give(s('folder'), private: s('private') == 'true'));
    // A file or a folder of this computer, into a torrent of one's own.
    case 'add':
      return later(() => desk.add(id, s('from'), at: s('at')));
    // The torrent as one file of this computer.
    case 'save_as_one':
      return later(() => shelf.saveAsOne(id, desk.pathOf(s('to'))));
    case 'open_one':
      return later(() => shelf.openOne(desk.pathOf(s('from'))));
    // A file of this computer, offered to a torrent of somebody else.
    case 'send':
      return later(() => desk.offer(id, s('from'), at: s('at'), note: s('note')));
    // Lets somebody into a private torrent of one's own: {call, note?}.
    case 'invite':
      return later(() => desk.invite(id, s('who'), under: s('under')));
    // What was sent, with what became of it meanwhile.
    case 'sent_now':
      return later(() async {
        for (final x6 in {for (final r in shelf.sent(id)) if (r['state'] == 'waiting') '${r['x6']}'}) {
          await shelf.freshen(x6, again: const Duration(seconds: 15));
        }
        return {'rows': shelf.sent(id)};
      });
    // A file shown by a program at the terminal, a film also while it loads.
    case 'open':
      return later(() => desk.open(id, path));
    case 'play':
      return later(() => desk.play(id, path));
    // What this computer gives to others: every host's answer, and who it is.
    case 'sharing':
      final r = _sharing(s);
      shelf.downloads.takesForOthers = PreferencesService.instanceSync?.xprsHosting ?? false;
      return r.value is Map
          ? (code: 0, value: {...r.value as Map, 'me': XprsCollectionFollows.instance.self()})
          : r;
    // Where torrents are kept: {folder, suggested, move?, bytes?, from?}.
    case 'place':
      return later(() => desk.place(
          to: s('to').isEmpty ? '' : desk.pathOf(s('to')),
          move: s('move').isEmpty ? null : s('move') == 'true'));
    // Words, or a picture or a file of this computer.
    case 'find':
      return later(() => desk.find(s('q')));
  }
  return null;
}
