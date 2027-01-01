/// No radio on this platform.
library;

import 'dart:typed_data';

import 'radio_types.dart';

bool get radiosSupported => false;
String radioAirAt(String base) => '';
Stream<void> radioChanges(String base) => const Stream.empty();
List<RadioDevice> listRadios(String base) => const [];

class RadioCapture {
  static RadioCapture start(RadioDevice device, List<RadioTuning> on, int gain,
          {required void Function(RadioCapture from, RadioEvent e) onEvent}) =>
      throw UnsupportedError('no radio here');
  void send(Uint8List frame, String carrier, int hz) {}
  void go(int hz) {}
  void stop() {}
}
