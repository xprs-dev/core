/// No radio on this platform.
library;

import 'dart:typed_data';

import 'radio_types.dart';

bool get radiosSupported => false;
Stream<void> radioChanges() => const Stream.empty();
List<RadioDevice> listRadios(String base) => const [];

class RadioCapture {
  static RadioCapture start(RadioDevice device, int hz, int gain, List<String> carriers,
          {required void Function(RadioCapture from, RadioEvent e) onEvent}) =>
      throw UnsupportedError('no radio here');
  void send(Uint8List frame, String carrier) {}
  void stop() {}
}
