/// Radios on USB through the platform (Android), which alone may say what is
/// plugged in and open it. The core drives them itself (usb_radio_io.dart).
library;

class UsbRadioFound {
  const UsbRadioFound({required this.name, required this.vendor, required this.product, this.label = '', this.allowed = false});

  /// What the platform calls it, until it is pulled out.
  final String name;
  final int vendor, product;
  final String label;

  /// The person allowed it, since it was plugged in.
  final bool allowed;
}

abstract interface class UsbRadioHost {
  /// Of the devices plugged in, those of [kinds] (vendor * 65536 + product).
  Future<List<UsbRadioFound>> list(List<int> kinds);

  /// Asks the person, unless they said yes already.
  Future<bool> allow(String name);

  /// The number of its open file, or -1.
  Future<int> open(String name);
  Future<void> close(String name);

  /// Called when something was plugged in or pulled out.
  set onChanged(void Function()? f);
}
