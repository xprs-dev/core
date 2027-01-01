/// What the radio service and the code that reads a radio say to each other.
/// Plain values, so that the web build can have them too.
library;

import 'dart:typed_data';

/// Why a radio stopped, when it is no longer there.
const String kRadioUnplugged = 'the radio was unplugged';

/// The radios this program can drive itself, by what they say they are: vendor and
/// product in one number.
const Map<int, String> kUsbRadioNames = {
  0x0bda2838: 'RTL-SDR',
  0x0bda2832: 'RTL-SDR',
  0x1d506089: 'HackRF One',
};

/// A receiver plugged into this machine.
class RadioDevice {
  const RadioDevice({
    required this.id,
    required this.path,
    required this.name,
    required this.permitted,
    this.simulated = false,
    this.air = '',
  });

  /// The same one again when it is plugged in tomorrow.
  final String id;
  final String path;
  final String name;

  /// This account may open it.
  final bool permitted;

  /// On the simulated air and not at an antenna: the only way anything is sent.
  /// There is no code here that transmits on a real one.
  final bool simulated;

  /// The folder of the simulated air, for a radio told to simulate.
  final String air;

  RadioDevice get simulation => simulated || air.isEmpty
      ? this
      : RadioDevice(id: id, path: air, name: name, permitted: true, simulated: true, air: air);
}

/// A frequency to listen on, and the carriers listened for there.
class RadioTuning {
  const RadioTuning(this.hz, this.carriers, {this.ears = const [0]});
  final int hz;
  final List<String> carriers;

  /// How far off, in hertz, it is listened for as well.
  final List<int> ears;
}

enum RadioEventKind { groups, frame, level, error, ended }

class RadioEvent {
  /// Which frequencies the radio hears at once: said once, as it starts.
  const RadioEvent.groups(this.together)
      : kind = RadioEventKind.groups, hz = 0, bytes = null, carrier = '', level = 0, offset = 0, floor = 0, nearly = 0, why = '';
  const RadioEvent.frame(this.hz, this.carrier, Uint8List this.bytes, this.level, this.offset)
      : kind = RadioEventKind.frame, together = const [], floor = 0, nearly = 0, why = '';
  const RadioEvent.level(this.hz, this.level, this.floor, this.nearly)
      : kind = RadioEventKind.level, together = const [], bytes = null, carrier = '', offset = 0, why = '';
  const RadioEvent.error(this.why)
      : kind = RadioEventKind.error, together = const [], hz = 0, bytes = null, carrier = '', level = 0, offset = 0, floor = 0, nearly = 0;
  const RadioEvent.ended()
      : kind = RadioEventKind.ended, together = const [], hz = 0, bytes = null, carrier = '', level = 0, offset = 0, floor = 0, nearly = 0, why = '';

  final RadioEventKind kind;
  final List<List<int>> together;

  /// The frequency it is about.
  final int hz;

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
