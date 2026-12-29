/// The people of the network in a terminal (app/docs/plan-users.md), and the
/// rooms of a person kept by every archive they declared (XPRS.md 10.10.1, 12.3).
/// Ben has a phone (X3BENP) and four archives; Anna reads him from a station
/// that is none of them, with her own proof. His phone is off for most of it.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:hex/hex.dart';
import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/platform/key_value_store.dart';
import 'package:xprs_core/src/services/people/xprs_person_archives.dart';
import 'package:xprs_core/src/services/people/xprs_person_copies.dart';
import 'package:xprs_core/src/services/people/xprs_person_space.dart';
import 'package:xprs_core/src/services/people/xprs_persons.dart';
import 'package:xprs_core/src/services/station/station_api.dart';
import 'package:xprs_core/src/services/station/station_room_keep.dart';
import 'package:xprs_core/src/services/terminal/term_shell.dart';
import 'package:xprs_core/src/services/terminal/xprs_home.dart';
import 'package:xprs_core/src/services/terminal/xprs_users.dart';
import 'package:xprs_core/src/services/web_chat_api.dart';
import 'package:xprs_core/src/services/xprs/xprs_archive.dart';
import 'package:xprs_core/src/services/xprs/xprs_folder.dart' show xprsFileRefOf;
import 'package:xprs_core/src/services/xprs/xprs_group_act.dart';
import 'package:xprs_core/src/services/xprs/xprs_groups.dart';
import 'package:xprs_core/src/services/xprs/xprs_id.dart';
import 'package:xprs_core/src/services/xprs/xprs_mailbox.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';
import 'package:xprs_core/src/services/xprs/xprs_sig.dart';
import 'package:xprs_core/src/services/xprs/xprs_vocab.dart';

final _keys = {
  'X1ANNA': BigInt.parse('1234567890abcdef1234567890abcdef', radix: 16),
  'X1BENN': BigInt.parse('fedcba0987654321fedcba0987654321', radix: 16),
  'X1EVEE': BigInt.parse('0badc0de0badc0de0badc0de0badc0de', radix: 16),
  'X3BENP': BigInt.parse('5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a', radix: 16),
};
final _pub = {for (final e in _keys.entries) e.key: XprsCrypto.publicKeyXOnly(e.value)};
String _signed(String wire, String who) =>
    xprsSign(XprsPacket.parse(wire)!, _keys[who]!).encode();

/// One station with a store of its own.
class Station {
  Station(this.call, this.holds, {this.owner = ''}) {
    api = WebChatApi(
      publicRows: ({sinceMs, untilMs, required types, from, visitor, room, required limit}) => [
        for (final r in rows)
          if (types.contains(r['type']) && r['to'] == '' && (from == null || r['from'] == from)) r
      ],
      held: (_) => 0,
      receive: file,
      mayAir: (_) => true,
      selfCallsign: () => call,
      stationOwners: () => [if (owner.isNotEmpty) owner],
      keyOf: (c) => _pub[c],
      appPath: () => null,
      holdersOf: holds,
      groups: XprsGroups.instance,
      signAsStation: (c) => xprsSign(XprsPacket.parse(c)!, _keys['X3BENP']!),
      publish: file,
      roomKeys: WebChatRoomKeys(
        found: (nick) => XprsGroupAct.found(
            npub: NostrCrypto.encodeNpub(HEX.encode(_pub['X3BENP']!)),
            scalar: _keys['X3BENP']!,
            nick: nick,
            hold: [call],
            nowMs: DateTime.now().millisecondsSinceEpoch),
        scalar: (c) => call == 'X3BENP' ? _keys['X3BENP'] : null,
        npub: () => NostrCrypto.encodeNpub(HEX.encode(_pub['X3BENP']!)),
      ),
      keep: file,
      roomRows: ({required room, sinceMs, untilMs, required types, required limit}) =>
          [for (final r in rows.reversed) if (r['to'] == room && types.contains(r['type'])) r],
    )..foundingWire = (room) => rows
        .where((r) => r['type'] == 'identity' && r['from'] == room)
        .firstOrNull?['wire'] as String?;
    api.onRoomSaid = (wires, keepers) => said.add((wires.single, keepers));
  }
  final String call, owner;
  final List<String> Function(String) holds;
  late final WebChatApi api;
  final List<Map<String, dynamic>> rows = [];
  final List<(String, List<String>)> said = [];
  bool away = false;

  /// The torrents it holds: files by their place; and those it only lists.
  final Map<String, (String, Map<String, List<int>>)> torrents = {}, lists = {};
  final List<String> asked = [];
  static String sha(List<int> b) => crypto.sha256.convert(b).toString();
  static String ref(String path, List<int> b) => xprsFileRefOf(sha(b), path.split('.').last);

  /// What it gives in place of the bytes it should.
  List<int>? forged;

  StationReply? _files(String path, Map<String, String> q) {
    final x6 = q['room'] ?? '';
    if (path == '/api/xprs/history' && x6.startsWith('X6')) {
      asked.add('$x6 ${q['kept'] ?? ''}');
      final t = torrents[x6] ?? (q['kept'] == '1' ? lists[x6] : null);
      if (t == null) return const StationReply(404, json: {'ok': false});
      return StationReply(200, json: {
        'ok': true,
        if (torrents[x6] == null) 'kept': true,
        'rows': [
          {'type': 'file', 'wire': 't:file file:${'A' * 43}.zx tag:collection m:${t.$1}'},
          for (final MapEntry(key: p, value: b) in t.$2.entries)
            {'type': 'file', 'wire': 't:file file:${ref(p, b)} size:${b.length} m:$p',
              if (p.endsWith('.jpg')) 'about': 't:file file:${ref(p, b)} m:Morning at the antenna'},
        ],
      });
    }
    if (!path.startsWith('/api/xprs/file/')) return null;
    asked.add(path);
    for (final t in torrents.values) {
      for (final MapEntry(key: p, value: b) in t.$2.entries) {
        if (path.endsWith(ref(p, b))) {
          return StationReply(200, bytes: Uint8List.fromList(forged ?? b));
        }
      }
    }
    return StationReply(404, json: {'ok': false, 'try': tries});
  }

  List<String> tries = const [];

  void file(String w) {
    final p = XprsPacket.parse(w)!, id = xprsIdentifier(p);
    if (rows.any((r) => r['id'] == id)) return;
    rows.add({
      'id': id, 'type': p.type, 'from': p['f'], 'to': p['d'] ?? '', 'sig': 'verified',
      'ts': (xprsParseTs(p['ts']) ?? 0) ~/ 1000, 'wire': w,
    });
  }

  StationVisit visit(StationVisitor who) => StationVisit(call,
      (method, path, query, body, {headers = const {}}) async {
        if (away) return null;
        final f = _files(path, query);
        if (f != null) return f;
        final r = await api.handle(method, path, query, body == null ? '' : utf8.decode(body),
            peer: 'rns:1');
        return StationReply(r.status, json: r.json);
      }, visitor: who);
}

void main() {
  late Map<String, List<String>> holds;
  late Map<String, Station> net;
  late Directory dir;
  late Station here;
  late XprsPerson anna;
  late XprsHome home;
  final out = StringBuffer();
  late List<(String, String)> copies;

  String ago(Duration d) =>
      xprsNowTs(DateTime.now().millisecondsSinceEpoch - d.inMilliseconds);
  StationVisitor visitor(String who) => StationVisitor(
      call: who, identityWire: () => null, sign: (w) => _signed(w, who));

  setUp(() {
    XprsPersonSpace.nextAfter = const Duration(milliseconds: 50);
    XprsPersonSpace.holderFirst = const Duration(milliseconds: 100);
    XprsPerson.debugForgetPace();
    XprsUsers.debugForget();
    XprsUsers.reachable = () => {for (final s in net.values) if (!s.away) s.call};
    final g = XprsGroups.instance..clear();
    g.keyResolver = (c) => _pub[c];
    final phone = HEX.encode(_pub['X3BENP']!);
    g.isOurs = (c) => c == 'X3BENP';
    g.isOurKey = (h) => h == phone;
    g.callForKey = (h) => h == phone ? 'X3BENP' : null;
    holds = {
      'X1BENN': ['X3BENP', 'X3ARC1', 'X3ARC2', 'X3ARC3', 'X3ARC4'],
      'X1ANNA': ['X3ARC9'],
    };
    List<String> of(String c) => holds[c] ?? const [];
    here = Station('X3HERE', of);
    net = {
      for (final s in [
        Station('X3BENP', of, owner: 'X1BENN'),
        for (var i = 1; i < 5; i++) Station('X3ARC$i', of),
        here,
      ])
        s.call: s
    };
    dir = Directory.systemTemp.createTempSync('users_');
    XprsArchive.instance
      ..init('${dir.path}/a.zx')
      ..keyResolver = (c) => _pub[c.toUpperCase()];
    copies = [];
    anna = XprsPerson('X1ANNA', _keys['X1ANNA']!,
        api: here.api,
        archives: XprsPersonArchives('X1ANNA', visitor('X1ANNA'),
            copies: XprsPersonCopies(
                hand: (a, w) async {
                  copies.add((a, w));
                  return true;
                },
                holdersOf: of,
                askWhere: (_) async {},
                isHere: (c) => c == 'X3HERE',
                store: MemoryKeyValueStore.new),
            ask: (_) async {},
            visit: (a, who) async => net[a] == null || net[a]!.away ? null : net[a]!.visit(who)));
    home = XprsHome(anna, (_) => const []);
    out.clear();
    home.sh = TermShell(
        user: 'x1anna', host: 'x3here', tree: home, out: out.write, exit: () {}, entered: home.entered)
      ..width = int.parse(Platform.environment['SHOW'] ?? '100');
    home.sh.line.start();
  });
  tearDown(() {
    home.close();
    XprsArchive.instance.close();
    dir.deleteSync(recursive: true);
  });

  Future<String> type(String l) async {
    out.clear();
    await home.sh.run(l);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    final t = '$out'.replaceAll(RegExp(r'\x1b\[[0-9;]*[A-Za-z]'), '').replaceAll('\r', '');
    if (Platform.environment['SHOW'] != null) print('> $l\n$t');
    return t;
  }

  /// What Ben wrote, at [s].
  void writes(Station s) {
    s.file(_signed('t:identity f:X1BENN ts:${ago(const Duration(days: 9))} nick:Benny m:I repair radios', 'X1BENN'));
    s.file(_signed('t:status f:X1BENN ts:${ago(const Duration(hours: 3))} m:The mast is up', 'X1BENN'));
    s.file(_signed('t:blog f:X1BENN ts:${ago(const Duration(days: 2))} title:my-mast m:It took two days.', 'X1BENN'));
    s.file(_signed('t:blog f:X1BENN ts:${ago(const Duration(days: 3))} title:home '
        'm:recommend: X1EVEE\u2028Welcome to my page', 'X1BENN'));
  }

  Future<String> room(String name, {String kind = 'chat'}) async {
    final phone = net['X3BENP']!;
    final v = phone.visit(visitor('X1BENN'));
    final s = await v.session();
    Future<StationReply?> post(String path, Map<String, Object?> b) => v.call(
        'POST', path, const {}, Uint8List.fromList(utf8.encode(jsonEncode({...b, 'session': s}))));
    await post('/api/admin', {'action': 'claim'});
    return '${(await post('/api/rooms', {'action': 'create', 'name': name, 'kind': kind}))!.json['room']}';
  }

  final marks = MemoryKeyValueStore();
  Future<int> keepRooms({int? nowMs}) async {
    final k = StationRoomKeep(
        api: net['X3BENP']!.api,
        holdersOf: (c) => holds[c] ?? const [],
        self: () => 'X3BENP',
        store: marks,
        nowMs: nowMs == null ? null : () => nowMs,
        visit: (a) async => net[a]!.away ? null : net[a]!.visit(visitor('X3BENP')));
    await k.pass();
    return k.handed;
  }

  test('a person is read from any one of their archives, their phone off', () async {
    net['X3BENP']!.away = true;
    for (final a in ['X3ARC1', 'X3ARC2', 'X3ARC3']) {
      net[a]!.away = true;
    }
    writes(net['X3ARC4']!);
    expect(await type('cd /users/x1benn'), isNot(contains('No such folder')));
    final l = await type('ls');
    expect(l, contains('I repair radios'));
    expect(l, contains('X3ARC4'));
    expect(l, matches(RegExp(r'status/ .*1 update')));
    expect(l, matches(RegExp(r'blog/ .*1 post')));
    expect(l, isNot(contains('chats')), reason: 'only what there is');
    expect(await type('cat about'), allOf(contains('Benny (X1BENN)'), contains('Welcome to my page'),
        contains('X3BENP X3ARC1 X3ARC2 X3ARC3 X3ARC4')));
    expect(await type('ls blog'), contains('my-mast'));
    expect(await type('cat blog/my-mast'), contains('It took two days.'));
    expect(await type('ls people'), allOf(contains('x1evee'), contains('recommends')));
    expect(await type('cd status'), contains('The mast is up'));
    final at = RegExp(r'(\d\d:\d\d:\d\d)  ').firstMatch(await type('ls'))![1]!;
    expect(await type('like $at'), contains('likes'));
    expect(net['X3ARC4']!.rows.where((r) => r['type'] == 'reaction'), hasLength(1),
        reason: 'his archive has it, with his phone off');
    expect(await type('reply $at Well done'), contains('published'));
    expect(net['X3ARC4']!.rows.where((r) => '${r['wire']}'.contains('Well done')), hasLength(1));
    expect(await type('The words of a reader'), contains('Unknown command'),
        reason: 'his page is not a room');
  });

  test('available and cached: whether an archive of theirs is in reach', () async {
    writes(net['X3ARC2']!);
    for (final w in [
      't:status f:X1BENN ts:${ago(const Duration(hours: 5))} m:old words',
    ]) {
      XprsArchive.instance.admit(XprsPacket.parse(_signed(w, 'X1BENN'))!, bearer: 'rns', tier: Tier.followed);
    }
    XprsArchive.instance.admit(
        XprsPacket.parse(_signed('t:status f:X1EVEE ts:${ago(const Duration(hours: 6))} m:nobody keeps this', 'X1EVEE'))!,
        bearer: 'rns', tier: Tier.followed);
    await XprsArchive.instance.flushNow();
    net['X3ARC1']!.away = net['X3BENP']!.away = true;
    expect(await type('ls /users/available'), allOf(contains('x1benn'), isNot(contains('x1evee'))));
    expect(await type('ls /users/cached'), allOf(contains('x1evee'), isNot(contains('x1benn'))));
    expect(await type('ls /users'), allOf(contains('available'), contains('cached'), contains('x1benn')));
    // Nobody in reach: what this station has is shown, and it says so.
    for (final s in net.values) {
      s.away = true;
    }
    await Future<void>.delayed(const Duration(milliseconds: 5100));
    XprsUsers.debugForget();
    await type('cd /users/cached/x1benn');
    expect(await type('ls'), allOf(contains('No archive of theirs answers now'), contains('status')));
    expect(await type('cd status'), contains('old words'));
  });

  test('a room is kept by every archive of its owner, and lives without the phone', () async {
    final phone = net['X3BENP']!;
    final x5 = await room('Garage');
    final forum = await room('Questions', kind: 'forum');
    net['X3ARC2']!.away = true;
    expect(await keepRooms(), 3, reason: 'every archive in reach, more than three of them');
    expect(await keepRooms(), 0, reason: 'nothing changed: nobody is asked');
    net['X3ARC2']!.away = false;
    expect(await keepRooms(), 1, reason: 'the one that was away');
    for (var i = 1; i < 5; i++) {
      expect(net['X3ARC$i']!.api.mirrorPairs().where((p) => p.group == x5).map((p) => p.peer).toSet(),
          {'X3BENP', for (var k = 1; k < 5; k++) if (k != i) 'X3ARC$k'},
          reason: 'the archives ask each other too');
      expect(net['X3ARC$i']!.api.roomServable(x5, 'X3ARC${i % 4 + 1}'), isTrue);
      expect(net['X3ARC$i']!.api.roomServable(x5, 'X3EVIL'), isFalse);
    }
    expect(phone.api.mirrorPairs().where((p) => p.group == x5), hasLength(4));

    phone.away = net['X3ARC1']!.away = true;
    expect(await type('cd /users/x1benn/chats'), isNot(contains('No such folder')));
    expect(await type('ls'), contains('Garage'));
    await type('cd garage');
    expect(home.sh.talk?.prompt, 'Garage');
    expect(await type('Is the garage open today?'), contains('Is the garage open today?'));
    final at = [for (var i = 1; i < 5; i++) net['X3ARC$i']!]
        .where((s) => s.rows.any((r) => '${r['wire']}'.contains('garage open'))).toList();
    expect(at, hasLength(1), reason: 'one of his archives has it; the others learn it from that one');
    expect(at.single.said.single.$2, contains('X3BENP'));
    expect(copies.map((c) => c.$1), contains('X3ARC9'), reason: 'and an archive of the writer');
    expect(await type('And tomorrow?'), contains('one message per minute'));
    expect(await type('ls'), contains('Is the garage open today?'));

    // The forum: a topic opened by Ben, answered by Anna.
    XprsPerson.debugForgetPace();
    final w = _signed('t:blog f:X1BENN d:$forum ts:${ago(const Duration(hours: 1))} title:which-antenna m:Ask here.', 'X1BENN');
    for (var i = 1; i < 5; i++) {
      net['X3ARC$i']!.file(w);
    }
    await type('cd /users/x1benn/forum/questions');
    expect(await type('ls'), contains('which-antenna'));
    expect(await type('cd which-antenna'), contains('Ask here.'));
    expect(await type('A long wire works.'), contains('A long wire works.'));
    expect(net.values.where((s) => s.rows.any((r) => '${r['wire']}'.contains('long wire'))), hasLength(1));
  });

  test('files: the folders of a person, their texts read, and the list without the device', () async {
    final phone = net['X3BENP']!;
    final text = utf8.encode('Solder the coil first.\nThen test it.');
    final all = {
      'Plans/coil.txt': text,
      'Plans/Old ones/mast.md': utf8.encode('# Mast'),
      'antenna.jpg': [1, 2, 3],
      'Long/a name that is much longer than a phone is wide.txt': [65],
      'odd.txt': [65, 0, 66],
    };
    phone.torrents['X6DOCS'] = ('Radio notes', all);
    net['X3ARC4']!.lists['X6DOCS'] = ('Radio notes', all);
    net['X3ARC4']!.file(_signed('t:identity f:X1BENN ts:${ago(const Duration(days: 9))} nick:Benny', 'X1BENN'));
    net['X3ARC4']!.file(_signed('t:blog f:X1BENN ts:${ago(const Duration(days: 3))} title:home '
        'm:documents: X6DOCS\u2028photos: X6GONE\u2028Welcome', 'X1BENN'));
    for (final a in ['X3ARC1', 'X3ARC2', 'X3ARC3']) {
      net[a]!.away = true;
    }
    holds['X6DOCS'] = ['X3BENP'];
    await type('cd /users/x1benn');
    expect(await type('ls'), matches(RegExp(r'files/ .*photos, documents')));
    expect(await type('ls files'), allOf(contains('photos/'), contains('documents/'), isNot(contains('music'))));
    expect(await type('ls files/photos'), allOf(contains('x6gone'), contains('not in reach now')));
    expect(await type('ls files/documents'), allOf(contains('Radio notes'), contains('5 files')));
    await type("cd 'files/documents/radio notes'");
    final l = await type('ls');
    expect(l, matches(RegExp(r'Plans/ .*2 files')));
    expect(l, matches(RegExp(r'antenna.jpg +picture +3 B  Morning at the antenna')));
    expect(await type('ls plans'), allOf(contains('coil.txt'), contains("'Old ones'/")));
    expect(await type('cat plans/coil.txt'), contains('Solder the coil first.\nThen test it.'));
    expect(await type('ls long'), matches(RegExp(r"wide.txt'\n  +text  1 B")));
    expect(await type("cat 'plans/old ones/mast.md'"), contains('# Mast'));
    expect(await type('cat antenna.jpg'), allOf(contains('text only'), contains('https://xprs.dev/x6docs')));
    expect(await type('cat odd.txt'), contains('text only'));
    expect(await type('cat plans/nothing.txt'), contains('No such file'));
    phone.forged = utf8.encode('Something else');
    expect(await type('cat plans/coil.txt'), contains('Nobody who has this file'),
        reason: 'what does not match its hash is not shown');
    phone.forged = null;

    // The phone off: the list from an archive, the bytes from who kept a copy.
    phone.away = true;
    XprsUsers.debugForget();
    final late = XprsHome(anna, (_) => const []);
    late.sh = TermShell(user: 'x1anna', host: 'x3here', tree: late, out: out.write, exit: () {}, entered: late.entered)
      ..width = 100;
    home.close();
    home = late;
    expect(await type('ls /users/x1benn/files/documents'),
        allOf(contains('Radio notes'), contains('not in reach now')));
    const coil = "cat '/users/x1benn/files/documents/Radio notes/Plans/coil.txt'";
    expect(await type(coil), contains('Nobody who has this file'));
    net['X3ARC4']!.tries = ['X3KEEP'];
    net['X3KEEP'] = Station('X3KEEP', (_) => const [])..torrents['X6DOCS'] = ('Radio notes', all);
    expect(await type(coil), contains('Solder the coil first.'));
  });

  test('a torrent its device no longer shows this reader is not shown from an old list', () async {
    net['X3ARC4']!.lists['X6DOCS'] = ('Private now', {'a.txt': [65]});
    net['X3ARC4']!.file(_signed('t:blog f:X1BENN ts:${ago(const Duration(days: 3))} title:home m:documents: X6DOCS', 'X1BENN'));
    holds['X6DOCS'] = ['X3BENP'];
    expect(await type('ls /users/x1benn/files/documents'),
        allOf(contains('x6docs'), isNot(contains('Private now'))));
  });

  test('a closed room is let go, and nobody else hands rooms over', () async {
    final x5 = await room('Garage');
    await keepRooms();
    final a = net['X3ARC1']!;
    expect(a.api.roomReadable(x5, 'X1ANNA'), isTrue);
    // Eve declared nothing there, and Ben never named her station.
    final v = a.visit(visitor('X1EVEE'));
    final s = await v.session();
    final r = await v.call('POST', '/api/rooms', const {}, Uint8List.fromList(utf8.encode(jsonEncode({
      'action': 'keep', 'person': 'X1BENN', 'owner': 'X3BENP', 'rooms': const [], 'session': s}))));
    expect(r!.status, 403);
    expect(a.api.roomReadable(x5, 'X1ANNA'), isTrue);
    final b = net['X3BENP']!.visit(visitor('X1BENN'));
    final bs = await b.session();
    await b.call('POST', '/api/rooms', const {}, Uint8List.fromList(utf8.encode(jsonEncode(
        {'action': 'close', 'call': x5, 'session': bs}))));
    await keepRooms();
    expect(a.api.roomReadable(x5, 'X1ANNA'), isNull);
  });

  test('any number of archives: the list goes in as many packets as it needs', () async {
    final many = [for (var i = 0; i < 40; i++) 'X3Z${i.toString().padLeft(3, '0')}'];
    final cut = XprsMailbox.pieces(many, self: 'X1BENN', since: '2026-12-01_00:00:00');
    expect(cut.expand((l) => l), many);
    expect(cut.length, greaterThan(1));
    final a = XprsArchive.instance;
    void declare(List<List<String>> lists, String ts) {
      for (final l in lists) {
        final p = XprsPacket.parse(_signed('t:mailbox f:X1BENN ts:$ts hold:${l.join(',')} since:2026-12-01_00:00:00', 'X1BENN'))!;
        expect(p.fits, isTrue);
        a.recordMailboxDecl(p);
      }
    }

    declare([['X3OLD1']], '2026-12-20_10:00:00');
    declare(cut, '2026-12-21_10:00:00');
    expect(a.holdersFor('X1BENN').toSet(), many.toSet());
    declare([['X3NEW1', 'X3NEW2']], '2026-12-22_10:00:00');
    expect(a.holdersFor('X1BENN'), ['X3NEW1', 'X3NEW2'], reason: 'the newest list stands alone');
  });
}
