// Words from any network into any other, by one set of rules. The networks here
// are made up on purpose: the router knows none by name.
import 'package:test/test.dart';
import 'package:xprs_core/src/services/bridges/xprs_network_xprs.dart';
import 'package:xprs_core/src/services/bridges/xprs_router.dart';
import 'package:xprs_core/src/services/people/xprs_index.dart';
import 'package:xprs_core/src/services/people/xprs_people.dart';
import 'package:xprs_core/src/services/xprs/xprs_origin.dart';
import 'package:xprs_core/src/services/xprs/xprs_packet.dart';

class _Net extends XprsNetwork {
  _Net(this.rules);
  @override
  final XprsNetworkRules rules;
  String why = '';
  final said = <String>[];
  @override
  String refuses(XprsWho who, String as, String to) => why;
  @override
  bool say(XprsCrossing c) {
    said.add('${c.as} > ${c.to}: ${c.words.text}');
    return true;
  }
}

const _npub = 'npub1qz3n7fu9j9uenmyva7ha6x9eqwymytv2847ccv4vxdmn45y50q7h7k5f';

void main() {
  var now = 1797700000000;
  late XprsRouter r;
  late XprsPeople people;
  late _Net pigeon, ham;
  late List<String> door;

  setUp(() {
    now = 1797700000000;
    people = XprsPeople.debugFresh()..nowMs = () => now;
    final index = XprsIndex(
        people: people, nowMs: () => now, askClaims: (_, _) async => false, askKeys: (_) async => false);
    r = XprsRouter(index: index, nowMs: () => now);
    door = [];
    pigeon = _Net(const XprsNetworkRules('pigeon', provesWriter: true, longest: 40));
    ham = _Net(const XprsNetworkRules('ham', licensed: true, longest: 60, hourly: 5, hourlyEach: 2));
    r
      ..join(pigeon)
      ..join(ham)
      ..join(XprsAsNetwork(station: () => 'X3DCK0', deliver: (w, _) => door.add(w)));
  });

  void link(String account, {String licence = 'CT1ABC'}) {
    people
      ..note(_npub, XprsIdType.callsign, 'X1QZ3N', evidence: XprsIdEvidence.derived)
      ..stated(_npub, 'pigeon', account, tsMs: 1)
      ..named('pigeon', account, _npub);
    if (licence.isNotEmpty) {
      people
        ..stated(_npub, XprsIdType.licence, licence, tsMs: 1)
        ..claimCallsign(_npub, licence);
    }
  }

  var k = 0;
  XprsWords words(String text, {String from = 'coop-7', String id = '', bool proven = true, bool sealed = false, int ago = 0}) =>
      XprsWords(network: 'pigeon', account: from, to: 'CT2XYZ-9', text: text, id: id.isEmpty ? '${k++}' : id,
          atMs: now - ago, proven: proven, sealed: sealed);

  test('a linked account with a licence speaks there under the callsign, and is answered', () async {
    link('coop-7');
    expect(await r.cross(words('on my way'), into: 'ham'), '');
    expect(ham.said, ['CT1ABC > CT2XYZ-9: on my way']);
    expect(r.expects('ham', 'CT1ABC-3'), isTrue);
    expect(r.expects('ham', 'CT3AAA'), isFalse);
    bool back(String to) => r.answer(XprsWords(network: 'ham', account: 'CT2XYZ-9', to: to, text: 'good', id: 'a', atMs: now));
    expect(back('CT1ABC'), isTrue);
    expect(back('CT3AAA'), isFalse);
    expect(pigeon.said, ['CT2XYZ-9 > coop-7: good']);
    now += XprsRouter.backFor.inMilliseconds + 1;
    expect(back('CT1ABC'), isFalse);
  });

  test('refused with the reason, whatever the network', () async {
    expect(await r.cross(words('hi'), into: 'ham'), contains('Add coop-7 to your XPRS profile'));
    link('coop-7', licence: '');
    expect(await r.cross(words('hi'), into: 'ham'), contains('no licensed callsign'));
    link('coop-7');
    expect(await r.cross(words('hi', proven: false), into: 'ham'), contains('does not prove'));
    expect(await r.cross(words('hi', sealed: true), into: 'ham'), contains('private'));
    expect(await r.cross(words('hi', ago: 3600000), into: 'ham'), contains('too old'));
    expect(await r.cross(words('x' * 61), into: 'ham'), contains('60 characters'));
    expect(await r.cross(words('hi'), into: 'pigeon'), contains('already'));
    expect(await r.cross(words('hi'), into: 'smoke'), contains('no way'));
    ham.why = 'The owner said no';
    expect(await r.cross(words('hi', id: 'same'), into: 'ham'), 'The owner said no');
    ham.why = '';
    expect(await r.cross(words('hi', id: 'same'), into: 'ham'), '', reason: 'refused is not said');
    expect(await r.cross(words('hi', id: 'same'), into: 'ham'), contains('already'));
    expect(ham.said, hasLength(1));
  });

  test('a hundred false claims change nothing for the owner', () async {
    for (var i = 0; i < 50; i++) {
      people.stated('npub1forger$i', 'pigeon', 'coop-7', tsMs: 1);
    }
    link('coop-7');
    for (var i = 50; i < 100; i++) {
      people.stated('npub1forger$i', 'pigeon', 'coop-7', tsMs: 1);
    }
    expect(await r.cross(words('hi'), into: 'ham'), '');
    expect(ham.said, ['CT1ABC > CT2XYZ-9: hi']);
  });

  test('nobody is believed before the account has spoken, not even one alone', () async {
    people
      ..note(_npub, XprsIdType.callsign, 'X1QZ3N', evidence: XprsIdEvidence.derived)
      ..stated('npub1forger', 'pigeon', 'coop-7', tsMs: 1);
    expect(await r.cross(words('hi'), into: 'ham'), contains('Put your X1 callsign in your name here'));
    // Names somebody who does not state it: nothing is linked.
    expect(await r.introduce(words('it is me'), 'CT1ABC'), isFalse);
    people
      ..stated(_npub, XprsIdType.licence, 'CT1ABC', tsMs: 1)
      ..claimCallsign(_npub, 'CT1ABC')
      ..stated(_npub, 'pigeon', 'coop-7', tsMs: 1);
    expect(await r.introduce(words('it is me', proven: false), 'CT1ABC'), isFalse,
        reason: 'a name somebody typed is not the account');
    expect(await r.introduce(words('it is me'), 'CT1ABC'), isTrue);
    expect(await r.cross(words('hi'), into: 'ham'), '');
    // Withdrawn by the holder: over, and no forger moves up.
    people.stated(_npub, 'pigeon', '-', tsMs: 2);
    expect(await r.cross(words('hi'), into: 'ham'), contains('Put your X1 callsign in your name here'));
  });

  test('an hour has room for so much, of one and of all', () async {
    link('coop-7');
    expect(await r.cross(words('1'), into: 'ham'), '');
    expect(await r.cross(words('2'), into: 'ham'), '');
    expect(await r.cross(words('3'), into: 'ham'), contains('this hour'));
    now += 3600000;
    expect(await r.cross(words('4'), into: 'ham'), '');
  });

  test('into XPRS it is the unsigned packet of a gateway, readable as such', () async {
    expect(await r.cross(words('hello', id: 'p-1'), into: kXprsNetwork), '');
    final p = XprsPacket.parse(door.single)!;
    expect((p['f'], p['m'], p['zmid'], p['via'], p['sig']), ('coop-7', 'hello', 'p-1', 'X3DCK0', null));
    expect(XprsOrigin.of(p).network, 'pigeon');
  });

  test('from XPRS, under the issued callsign they wrote under', () async {
    link('coop-7', licence: 'CT1ABC,CT7ME');
    people.claimCallsign(_npub, 'CT1ABC');
    people.claimCallsign(_npub, 'CT7ME');
    XprsWords w(String f) => XprsWords(network: kXprsNetwork, account: f, to: 'CT2XYZ-9', text: 'hi', id: '${k++}', atMs: now, proven: true);
    expect(await r.cross(w('CT7ME'), into: 'ham'), '');
    expect(ham.said.last, startsWith('CT7ME >'));
    expect(r.answer(XprsWords(network: 'ham', account: 'CT2XYZ-9', to: 'CT7ME', text: 'good', id: 'b', atMs: now)), isFalse,
        reason: 'they read it in the room');
  });
}
