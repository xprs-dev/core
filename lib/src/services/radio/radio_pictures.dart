/*
 * radio_pictures -- a pass of a weather satellite, from its frames to its pictures.
 *
 * The worker that reads the radio gives the frames that came out whole, as of any other
 * carrier. What is in them is put together here on a thread of its own (the shape of
 * StoreWorker, without a store), so that the picture is there although the radio is
 * stopped in the middle of a pass, and neither the radio nor the screen waits for it.
 *
 * A pass ends when no frame came for [silent]. RadioService asks on the level of its
 * channels and when a radio stops: nothing here has a timer.
 */
import 'dart:typed_data';

import 'package:image/image.dart' as img;

import '../../storage/store_worker.dart';
import 'lrpt/lrpt_picture.dart';

/// What came of a pass, or of the part of it that is there.
class RadioPass {
  const RadioPass({required this.satellite, required this.lines, required this.channels, this.pictures = const [], this.preview});

  final String satellite;
  final int lines;
  final List<int> channels;

  /// Kind (`colour`, `heat`) and the picture as a JPEG.
  final List<(String, Uint8List)> pictures;
  final Uint8List? preview;
}

class RadioPictures {
  /// Nothing for this long: it has set.
  static const int silentMs = 90000;

  /// Less than this is a strip nobody can see anything on: about twelve seconds.
  static const int least = 80;

  Future<StoreWorker?>? _worker;
  int startMs = 0, lastMs = 0, frames = 0;
  double quality = 0;

  bool get on => startMs != 0;
  bool over(int now) => on && (now - lastMs).abs() > silentMs;

  void take(Uint8List frame, double quality, int now) {
    if (!on) startMs = now;
    lastMs = now;
    frames++;
    this.quality = quality;
    _worker ??= startStoreWorker('', null, _Pass.open, name: 'weather-picture');
    final w = _worker!;
    w.then((w) => w?.post('frame', frame));
  }

  /// How far it is, with a small picture of it.
  Future<RadioPass?> look() async => _read(await (await _worker)?.call('look', null));

  /// The pass is over: its pictures. Null when there is not enough of one.
  Future<RadioPass?> end() async {
    final w = _worker;
    _worker = null;
    startMs = frames = 0;
    final at = await w;
    final got = _read(await at?.call('end', null));
    at?.close();
    return got == null || got.pictures.isEmpty ? null : got;
  }

  static RadioPass? _read(Object? v) => v is! List
      ? null
      : RadioPass(
          satellite: v[0] as String,
          lines: v[1] as int,
          channels: (v[2] as List).cast<int>(),
          pictures: [for (final p in v[3] as List) ((p as List)[0] as String, p[1] as Uint8List)],
          preview: v[4] as Uint8List?);

  /// [jpg] upside down.
  static Uint8List turned(Uint8List jpg) => img.encodeJpg(img.copyRotate(img.decodeJpg(jpg)!, angle: 180), quality: 88);

  /// As the camera on board calls itself.
  static String nameOf(int satellite) => switch (satellite) { 3 => 'METEOR-M2 3', 4 => 'METEOR-M2 4', _ => 'METEOR-M' };
}

class _Pass implements StoreWorkerTarget {
  final LrptPicture picture = LrptPicture();
  late final LrptPackets packets = LrptPackets(picture.take);

  static StoreWorkerTarget? open(String path, String? secret) => _Pass();

  static Uint8List _jpg(LrptImage i, int quality) => img.encodeJpg(
      img.Image.fromBytes(width: i.width, height: i.height, bytes: i.rgb.buffer, numChannels: 3),
      quality: quality);

  List<Object?> _say(List<LrptImage> full, LrptImage? small) => [
        RadioPictures.nameOf(picture.satellite),
        picture.lines,
        picture.channels,
        [for (final i in full) [i.kind, _jpg(i, 88)]],
        small == null ? null : _jpg(small, 60),
      ];

  @override
  Object? handle(String op, Object? arg) {
    switch (op) {
      case 'frame':
        packets.take(arg as Uint8List);
        return null;
      case 'look':
        return _say(const [], lrptImages(picture, wide: 360).firstOrNull);
      case 'end':
        return _say(picture.lines < RadioPictures.least ? const [] : lrptImages(picture), null);
    }
    return null;
  }

  @override
  void close() {}
}
