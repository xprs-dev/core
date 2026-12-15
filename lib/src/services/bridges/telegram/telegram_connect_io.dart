import 'package:mtproto/mtproto.dart';
import 'package:mtproto/io.dart';

/// TCP straight to the data centre's fixed address: no DNS, no web service.
Connector? telegramConnector() =>
    (dc) => TcpTransport.connect(dc.host, dc.port);
