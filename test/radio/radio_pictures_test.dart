// From the frames of a weather satellite to the pictures on the page of the radio: kept
// on this device, told to nobody, turned, deleted.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:reticulum/reticulum.dart' show MediaArchive;
import 'package:test/test.dart';
import 'package:xprs_core/src/platform/core_host.dart';
import 'package:xprs_core/src/services/radio/radio_pictures.dart';
import 'package:xprs_core/src/services/radio/radio_service.dart';
import 'package:xprs_core/src/services/xprs/xprs_file_index.dart';

import 'lrpt_signal.dart';

void main() {
  late Directory dir;
  late MediaArchive media;
  final s = RadioService.instance;
  late String call;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('radio-pictures');
    media = MediaArchive.forDirectory(dir.path);
    CoreHost.mediaArchive = () => media;
    await s.history.open('${dir.path}/h.zx');
    call = s.debugAdd('sat');
    expect(s.set({'radio': call, 'add': '137.9'}), '');
  });
  tearDown(() {
    s
      ..debugRemove('sat')
      ..history.close();
    CoreHost.mediaArchive = () => null;
    dir.deleteSync(recursive: true);
  });

  Map<String, dynamic> radio() => ((jsonDecode(jsonEncode(s.stateJson())) as Map)['radios'] as List)
      .firstWhere((r) => r['call'] == call) as Map<String, dynamic>;
  void hear(Iterable<Uint8List> frames) {
    for (final f in frames) {
      s.hear('sat', f, hz: 137900000, carrier: 'lrpt', level: 11, offset: 2000);
    }
  }

  test('on its own frequency it is listened for, and on none that is typed', () {
    final t = (radio()['tuned'] as List).firstWhere((t) => t['freq'] == '137.900');
    List<String> on(Map t) => [for (final p in t['protocols'] as List) if (p['on'] == true) p['id'] as String];
    expect(on(t), ['weather']);
    expect(t['sky'], isTrue);
    s.set({'radio': call, 'add': '137.5'});
    expect(on((radio()['tuned'] as List).firstWhere((t) => t['freq'] == '137.500')), isNot(contains('weather')));
  });

  test('a pass becomes its pictures', () async {
    s.set({'radio': call, 'live': true});
    hear(lrptFrames(lrptPackets(4)));
    expect(radio()['picture']['quality'], 11);
    expect(radio()['traffic'], isEmpty, reason: 'a piece of a picture is no line');
    expect(radio()['frames'], 0);

    await s.debugEndPass('sat');
    expect(radio().containsKey('picture'), isFalse);
    expect(radio()['frames'], 1, reason: 'one picture');
    final line = (radio()['traffic'] as List).single as Map;
    expect((line['from'], line['kind'], line['freq'], line['words']),
        ('METEOR-M2 4', 'Weather pictures', '137.900', '1 minute, 160 lines'));
    final pictures = (line['pictures'] as List).cast<Map>();
    expect(pictures.last['kind'], 'heat');
    final token = '${pictures.last['token']}';
    final before = img.decodeJpg(media.get(token)!)!;
    expect(before.width, 2000);
    expect(XprsFileIndex.own, hasLength(pictures.length));

    // Upside down: another file in its place.
    final n = line['n'];
    expect(s.set({'radio': call, 'turn': n}), '');
    Map now() => (radio()['traffic'] as List).single as Map;
    while ('${(now()['pictures'] as List).last['token']}' == token) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    final turned = img.decodeJpg(media.get('${(now()['pictures'] as List).last['token']}')!)!;
    expect((turned.width, turned.height), (before.width, before.height));
    expect(turned.getPixel(10, 10).r, closeTo(before.getPixel(before.width - 11, before.height - 11).r, 24));
    expect(media.get(token), isNull);
    expect((await s.history.page(call)).lines.single['pictures'], now()['pictures'], reason: 'also after a restart');

    final last = '${(now()['pictures'] as List).last['token']}';
    expect(s.set({'radio': call, 'drop': n}), '');
    while ((radio()['traffic'] as List).isNotEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(media.get(last), isNull);
    expect((await s.history.page(call)).lines, isEmpty);
  });

  test('a few lines are no picture', () async {
    hear(lrptFrames(lrptPackets(1)));
    await s.debugEndPass('sat');
    expect(radio()['traffic'], isEmpty);
  });

  test('of old passes the pictures go too', () async {
    for (var k = 0; k < 3; k++) {
      hear(lrptFrames(lrptPackets(3)));
      await s.debugEndPass('sat');
    }
    final all = (await s.history.page(call)).lines;
    expect(all, hasLength(3));
    final gone = await s.history.beyond(call, 'Weather pictures', 2);
    expect(gone.single['n'], all.last['n']);
    expect((await s.history.page(call)).lines, hasLength(2));
  });

  test('how far it is, and the small picture', () async {
    final p = RadioPictures();
    for (final f in lrptFrames(lrptPackets(3))) {
      p.take(f, 9, 1000000);
    }
    final at = (await p.look())!;
    expect((at.satellite, at.lines), ('METEOR-M2 4', 120));
    expect(at.channels, [1, 2, 4]);
    expect(img.decodeJpg(at.preview!)!.width, 360);
    expect((p.over(1060000), p.over(1091000)), (false, true));
    expect((await p.end())!.pictures, isNotEmpty);
    expect(p.on, isFalse);
  });
}
