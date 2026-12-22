/// Writing and sealing a mail going out, on a worker where there is one
/// (xprs_email_sender.dart). The web build sends no mail.
library;

export 'xprs_email_out_web.dart' if (dart.library.io) 'xprs_email_out_io.dart';
