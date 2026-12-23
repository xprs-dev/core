// A bot this station runs founds a closed group with its own key, states
// another identity of it, finds it again by that identity, and carries
// another network's words into it as a gateway (XPRS.md 3.3, 6.3.3, 9.11.5,
// 10.1).
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:reticulum/reticulum.dart' show MediaArchive;
import 'package:xprs_core/src/services/media/media_fetch.dart';
import 'package:xprs_core/src/services/people/xprs_people.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_bot_groups.dart';
import 'package:xprs_core/src/services/xprs/xprs_bots.dart';
import 'package:xprs_core/src/services/xprs/xprs_group_act.dart' show xprsGroupNickShown;
import 'package:xprs_core/src/services/xprs/xprs_group_ops.dart';
import 'package:xprs_core/src/services/xprs/xprs_groups.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_profiles.dart';

void main() {
  final bots = XprsBots.instance;
  late List<String> asIs;
  Map<String, dynamic>? stored;

  setUp(() {
    XprsGroups.instance.clear();
    bots.resetForTest();
    stored = null;
    asIs = [];
    bots
      ..read = (() async => stored)
      ..write = ((d) async => stored = jsonDecode(jsonEncode(d)))
      ..air = ((w) async {})
      ..airAsIs = ((w) async => asIs.add(w))
      ..owners = (() => const [])
      ..bind = null
      ..lx = null;
  });

  Map<String, dynamic> ask(String bot, Map<String, Object> req) =>
      jsonDecode(xprsBotGroup(bot, jsonEncode(req))) as Map<String, dynamic>;

  test('a bot founds a group, states what else it is and finds it by that',
      () async {
    final b = (await bots.create(nick: 'Bridge'))!;
    await bots.update(b.callsign, on: true);
    final f = ask(b.callsign, {'op': 'found', 'nick': 'Bridge test'});
    expect(f['ok'], isTrue, reason: '$f');
    final g = f['group'] as String;
    expect(g, startsWith('X5'));
    expect(ask(b.callsign, {'op': 'mine'})['groups'], [g]);
    final st = ask(b.callsign, {
      'op': 'state',
      'group': g,
      'idtype': 'telegram',
      'data': 'TG5234567890H',
    });
    expect(st['ok'], isTrue, reason: '$st');
    expect(XprsPeople.instance.valuesOf(g, 'telegram'), ['TG5234567890H']);
    expect(
        ask(b.callsign,
            {'op': 'stating', 'idtype': 'telegram', 'data': 'TG5234567890H'})[
            'group'],
        g);
    // Another network's words, carried in: unsigned, via: the bot.
    final r = bots.say(
        't:message f:TG512345678 d:$g zmid:5234567890-7 m:hello from there',
        gateway: b.callsign);
    expect(r, 0);
    final p = XprsPacket.parse(asIs.single)!;
    expect(p['via'], b.callsign);
    expect(p.has('sig'), isFalse);
    expect(p.has('ts'), isTrue);
    // And their name, as nothing more than a name.
    expect(bots.say('t:identity f:TG512345678 nick:Ana', gateway: b.callsign),
        0);
    expect(XprsPacket.parse(asIs.last)!['via'], b.callsign);
    expect(
        bots.say('t:identity f:TG512345678 nick:Ana k:npub1x',
            gateway: b.callsign),
        -3);
  });

  test('a bot that is not the admin cannot act, nor carry into a group that '
      'does not state the network', () async {
    final a = (await bots.create(nick: 'One'))!;
    final o = (await bots.create(nick: 'Two'))!;
    await bots.update(a.callsign, on: true);
    await bots.update(o.callsign, on: true);
    final g = ask(a.callsign, {'op': 'found', 'nick': 'Mine'})['group'];
    expect(
        ask(o.callsign, {
          'op': 'state',
          'group': g,
          'idtype': 'telegram',
          'data': 'TG6234567890H',
        })['ok'],
        isFalse);
    expect(
        bots.say('t:message f:TG512345678 d:$g m:hello', gateway: a.callsign),
        -5,
        reason: 'the group states no Telegram group');
    expect(asIs, isEmpty);
    expect(ask('X2NOPE', {'op': 'mine'})['ok'], isFalse);
  });

  test('a bot makes a folder for a topic, and a reply carried from Telegram '
      'names the copy held of the message it answers', () async {
    final dir = Directory.systemTemp.createTempSync('xprs-botfold');
    XprsArchive.instance.init('${dir.path}/archive.zx');
    addTearDown(() {
      XprsArchive.instance.close();
      dir.deleteSync(recursive: true);
    });
    // This station is the group's chosen archive, as the gateway's server
    // is: what it signs counts at once (10.6.1).
    final chosen = XprsGroupOps.chosenArchivers, ours = XprsGroups.instance.isOurs;
    XprsGroupOps.chosenArchivers = () => const ['X3TEST'];
    XprsGroups.instance.isOurs = (c) => c == 'X3TEST';
    addTearDown(() {
      XprsGroupOps.chosenArchivers = chosen;
      XprsGroups.instance.isOurs = ours;
    });
    final b = (await bots.create(nick: 'Bridge'))!;
    await bots.update(b.callsign, on: true);
    final g = ask(b.callsign, {'op': 'found', 'nick': 'Bridge test'})['group']
        as String;
    ask(b.callsign,
        {'op': 'state', 'group': g, 'idtype': 'telegram', 'data': 'TG5234567890H'});
    expect(ask(b.callsign, {'op': 'add', 'group': g, 'calls': 'X1AAAAAA'})['ok'],
        isTrue);
    final f = ask(b.callsign, {'op': 'folder', 'group': g, 'nick': 'Antennas'});
    expect(f['ok'], isTrue, reason: '$f');
    final folder = f['group'] as String;
    // Its name is the topic's as people wrote it (10.1), and the gateway
    // keeps it in step when the topic is renamed.
    final named = ask(b.callsign, {
      'op': 'folder',
      'group': g,
      'nick': 'Teoria da conspiração (Nem todas são verdade)'
    });
    expect(named['nick'], 'Teoria_da_conspiração_(Nem_todas_são_verdade)');
    expect(XprsGroups.instance.nickOf(named['group'] as String),
        'Teoria_da_conspiração_(Nem_todas_são_verdade)',
        reason: 'the whole name is held, not the founding cut');
    expect(
        ask(b.callsign, {'op': 'rename', 'group': folder, 'nick': 'News and happenings'})['ok'],
        isTrue);
    expect(XprsGroups.instance.nickOf(folder), 'News_and_happenings');
    // Kept in this station's archive as its own, so a start reads the new
    // name back (it was aired and kept nowhere: n5, 2026-12-22).
    await pumpEventQueue();
    XprsArchive.instance.flush();
    expect(
        [
          for (final r in XprsArchive.instance
              .query(types: const ['identity'], from: folder, limit: 8))
            XprsPacket.parse('${r['wire']}')!['nick'],
        ],
        contains('News_and_happenings'));
    // A folder replaced: out of its group's listing (a later second than
    // its listing, as acts are ordered by time).
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    expect(ask(b.callsign, {'op': 'remove', 'group': g, 'calls': named['group'] as String})['ok'],
        isTrue);
    expect(XprsGroups.instance.rosterOf(g).roles[named['group']], isNot(XprsRole.sub));
    // The folder keeps its messages where its group does.
    expect(XprsGroups.instance.holdOf(folder), XprsGroups.instance.holdOf(g));
    expect(folder, startsWith('X5'));
    expect(folder, isNot(g));
    expect(
        ask(b.callsign, {
          'op': 'state',
          'group': folder,
          'idtype': 'telegram',
          'data': 'TG5234567890H57'
        })['ok'],
        isTrue);
    expect(XprsGroups.instance.statingGroup('telegram', 'TG5234567890H57'),
        folder);
    // Words in the topic, then a reply to them.
    expect(
        bots.say('t:message f:TG512345678 d:$folder zmid:5234567890-70 m:first',
            gateway: b.callsign),
        0);
    final first = XprsPacket.parse(asIs.last)!;
    expect(
        bots.say(
            't:message f:TG512345679 d:$folder r:5234567890-70 zmid:5234567890-71 m:answer',
            gateway: b.callsign),
        0);
    final reply = XprsPacket.parse(asIs.last)!;
    expect(reply['r'], xprsIdentifier(first));
    // And back: what an answer on XPRS answers, by the copy held here.
    final held = ask(b.callsign,
        {'op': 'held', 'group': folder, 'id': xprsIdentifier(first)});
    expect(held['zmid'], '5234567890-70', reason: '$held');
    expect(ask('X2NOPE', {'op': 'held', 'group': folder, 'id': xprsIdentifier(first)})['ok'],
        isFalse);
    // A message nobody here holds: answered by nothing.
    expect(
        bots.say(
            't:message f:TG512345679 d:$folder r:5234567890-9 zmid:5234567890-72 m:lost',
            gateway: b.callsign),
        0);
    expect(XprsPacket.parse(asIs.last)!.has('r'), isFalse);
  });

  // Embaixada's folders wear the icons Telegram draws (2026-12-23). A long
  // name and a picture do not fit one packet beside the admin's key: the
  // name is never cut for it.
  test('a bot gives a folder its picture, and the name stays whole', () async {
    final tmp = Directory.systemTemp.createTempSync('grouppic');
    final media = MediaArchive.forDirectory(tmp.path);
    MediaFetch.instance.archive = () => media;
    addTearDown(() {
      MediaFetch.instance.archive = null;
      media.close();
      tmp.deleteSync(recursive: true);
    });
    final b = (await bots.create(nick: 'Bridge'))!;
    await bots.update(b.callsign, on: true);
    final g = ask(b.callsign, {'op': 'found', 'nick': 'Bridge test'})['group'] as String;
    const name = 'Teoria da conspiração (Nem todas são verdade)';
    final f = ask(b.callsign, {'op': 'folder', 'group': g, 'nick': 'Teoria'})['group'] as String;
    expect(ask(b.callsign, {'op': 'rename', 'group': f, 'nick': name})['ok'], isTrue);
    final profiles = XprsProfiles.instance;
    String shown() => xprsGroupNickShown(profiles.nickFor(f) ?? '');
    expect(shown(), name);

    // Drawn, as a topic with a colour and no emoji.
    expect(ask(b.callsign, {'op': 'picture', 'group': f, 'color': 0x6FB9F0, 'name': name})['ok'], isTrue);
    final drawn = profiles.pictureFor(f)!;
    expect(drawn.ext, 'png');
    expect(media.get(drawn.sha256), isNotNull);
    expect(shown(), name, reason: 'the name is whole beside the picture');
    // The same again says nothing.
    expect(ask(b.callsign, {'op': 'picture', 'group': f, 'color': 0x6FB9F0, 'name': name})['kept'], isTrue);

    // An image: kept as it came, and what a reader of the group is sent
    // names it (its founding, its name, its picture).
    final webp = [...'RIFF'.codeUnits, 0, 0, 0, 0, ...'WEBP'.codeUnits, 1, 2, 3];
    expect(ask(b.callsign, {'op': 'picture', 'group': f, 'data': base64.encode(webp)})['ok'], isTrue);
    expect(profiles.pictureFor(f)!.ext, 'webp');
    expect(XprsGroups.instance.namedBy(f), hasLength(greaterThanOrEqualTo(2)));
    // A rename keeps the picture.
    expect(ask(b.callsign, {'op': 'rename', 'group': f, 'nick': '$name!'})['ok'], isTrue);
    expect(profiles.pictureFor(f)!.ext, 'webp');
    expect(shown(), '$name!');

    // Not an image, not its admin, and taken back.
    expect(ask(b.callsign, {'op': 'picture', 'group': f, 'data': base64.encode([1, 2, 3])})['ok'], isFalse);
    final other = (await bots.create(nick: 'Other'))!;
    await bots.update(other.callsign, on: true);
    expect(ask(other.callsign, {'op': 'picture', 'group': f, 'color': 1, 'name': 'x'})['ok'], isFalse);
    expect(ask(b.callsign, {'op': 'picture', 'group': f})['ok'], isTrue);
    expect(profiles.pictureFor(f), isNull);
  });
}
