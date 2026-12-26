import '../../station/email/email_gateway.dart';

/// No mail goes out from a browser build.
Future<EmailOutMade?> emailPrepareOut(EmailOutJob job) async => null;

Future<String?> emailMemoryDir() async => null;
