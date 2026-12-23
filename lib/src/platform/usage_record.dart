/// See usage_record_io.dart. Nothing to measure in a browser.
library;

export 'usage_record_web.dart' if (dart.library.io) 'usage_record_io.dart';
