/// What the radio service and the code that reads a radio say to each other.
/// Plain values, so that the web build can have them too.
library;

import 'dart:typed_data';

/// A receiver plugged into this machine.
class RadioDevice {
  const RadioDevice({
    required this.id,
    required this.path,
    required this.name,
    required this.permitted,
    this.simulated = false,
  });

  /// The same one again when it is plugged in tomorrow.
  final String id;
  final String path;
  final String name;

  /// This account may open it.
  final bool permitted;

  /// Not a radio but a stand-in on the simulated air: the only kind that can
  /// send. There is no code here that transmits on a real one.
  final bool simulated;
}

enum RadioEventKind { frame, level, error, ended }

class RadioEvent {
  const RadioEvent.frame(this.carrier, Uint8List this.bytes, this.level, this.offset)
      : kind = RadioEventKind.frame, floor = 0, nearly = 0, why = '';
  const RadioEvent.level(this.level, this.floor, this.nearly)
      : kind = RadioEventKind.level, bytes = null, carrier = '', offset = 0, why = '';
  const RadioEvent.error(this.why)
      : kind = RadioEventKind.error, bytes = null, carrier = '', level = 0, offset = 0, floor = 0, nearly = 0;
  const RadioEvent.ended()
      : kind = RadioEventKind.ended, bytes = null, carrier = '', level = 0, offset = 0, floor = 0, nearly = 0, why = '';

  final RadioEventKind kind;
  /// The carrier that heard it (radio_languages.dart).
  final String carrier;
  final Uint8List? bytes;

  /// The strongest the channel was, and its noise, in dB below full scale.
  final double level, floor;

  /// How far off the middle the sender was, in hertz.
  final double offset;

  /// Frames that were nearly heard, since the start.
  final int nearly;
  final String why;
}
