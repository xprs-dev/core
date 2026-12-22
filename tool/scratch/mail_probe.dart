import 'dart:io';
import 'package:xprs_core/src/services/station/email/email_dns_io.dart';
import 'package:xprs_core/src/services/station/email/email_policy.dart';
import 'package:xprs_core/src/services/station/email/email_outbound_io.dart';
class P implements EmailPolicyDns {
  final d = EmailDns();
  @override Future<List<String>> txt(String n) => d.txt(n);
  @override Future<List<List<int>>> addresses(String n, {required bool v6}) async => [for (final a in await (v6 ? d.aaaa(n) : d.a(n))) a.rawAddress];
  @override Future<List<String>> mxHosts(String n) async => [for (final (_, h) in await d.mx(n)) h];
}
void main(List<String> a) async {
  final d = EmailDns();
  for (final n in ['gmail.com', 'verifier.port25.com', 'xprs.chat', 'example.com']) {
    print('$n mx ${await d.mx(n)}');
  }
  print('spf xprs.chat from n5: ${await emailSpf(P(), 'xprs.chat', [178, 202, 105, 29])}');
  print('spf xprs.chat other: ${await emailSpf(P(), 'xprs.chat', [8, 8, 8, 8])}');
  for (final n in ['gmail.com','outlook.com','paypal.com','gmx.net']) {
    print('$n dmarc=${await emailDmarcPolicy(P(), n)} spf(8.8.8.8)=${await emailSpf(P(), n, [8,8,8,8])}');
  }
  if (a.isEmpty) exit(0);
  final f = File('${Directory.systemTemp.path}/probe.eml');
  await f.writeAsString('From: x1v7l6@xprs.chat\r\nTo: ${a[0]}\r\nSubject: XPRS gateway check\r\nDate: ${HttpDate.format(DateTime.now()).replaceAll('GMT', '+0000')}\r\nMessage-ID: <probe${DateTime.now().millisecondsSinceEpoch}@xprs.chat>\r\nMIME-Version: 1.0\r\nContent-Type: text/plain; charset=utf-8\r\n\r\nA check of the XPRS e-mail gateway.\r\n');
  final o = EmailOutbound(dir: '${Directory.systemTemp.path}/probeq', hostname: 'mail.xprs.chat', failed: (_, _) async {});
  final r = await o.deliver('x1v7l6@xprs.chat', a[0], f.path);
  print('${r.state.name}: ${r.why}');
  exit(0);
}
