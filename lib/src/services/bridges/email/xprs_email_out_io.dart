/// A mail going out, the heavy half (docs/plan-email.md "Send"): written as
/// an EML, then cut and sealed to the gateway by the same code that seals
/// mail coming in (email_split_io.dart), on a worker, once per mail.
/// Nothing here runs on the isolate that draws (architecture.md 2).
library;

import 'dart:io';

import '../../../platform/off_thread.dart';
import '../../station/email/email_gateway.dart';
import '../../station/email/email_split_io.dart';
import '../../station/email/email_writer.dart' show emailComposeFrames;
import '../../xprs/xprs_sig.dart' show xprsSign;

/// The mail of [job] written, sealed to the gateway and announced in one
/// signed packet; null when it could not be.
Future<EmailOutMade?> emailPrepareOut(EmailOutJob job) =>
    offThread(_prepare, job, debugLabel: 'email-out');

Future<EmailOutMade?> _prepare(EmailOutJob j) async {
  // Written to disk as it is composed: each attachment streamed in, as
  // base64 lines, between the frames (never whole in memory).
  final eml = '${j.workDir}/out.eml';
  final frames = emailComposeFrames(
    from: j.from,
    to: j.to,
    subject: j.subject,
    text: j.text,
    attachments: [for (final a in j.attachments) (a.$1, a.$2)],
    domain: j.domain,
    nowMs: j.nowMs,
    inReplyTo: j.inReplyTo,
  );
  final sink = File(eml).openWrite();
  try {
    sink.write(frames.first);
    for (var k = 0; k < j.attachments.length; k++) {
      await for (final line in emailBase64Lines(File(j.attachments[k].$3).openRead())) {
        sink.write(line);
      }
      sink.write(frames[k + 1]);
    }
  } finally {
    await sink.close();
  }
  final prep = await emailPrepareFile(
    path: eml,
    workDir: '${j.workDir}/cut',
    envelopeFrom: j.from,
    to: [EmailRecipient(j.to, j.gatewayPubHex)],
    gatewayScalar: j.writer,
    gatewayName: j.gateway,
    nowMs: j.nowMs,
    asFile: true,
    // The writer packet: from the person, naming the gateway that writes
    // it out (XPRS.md 9.11.5), signed. `relay:` before the sealed words.
    close: (p) {
      final x = p['x'];
      // No zmid: that names a mail two gateways received; this one is
      // named by its file.
      var q = p
          .without(const {'x', 'zmid'})
          .with_('f', j.self)
          .with_('relay', j.gateway);
      if (x != null) q = q.with_('x', x);
      final w = xprsSign(q, j.writer);
      return w.fits ? w.encode() : null;
    },
  );
  if (prep.refusal != null || prep.out.isEmpty || prep.out.first.wires.isEmpty) {
    return null;
  }
  final r = prep.out.first;
  return (
    wire: r.wires.first,
    files: [for (final f in r.files) (f.path, f.ext, f.token)],
  );
}

/// A folder in memory for a mail that is not of the person of this machine:
/// it is clear text until it is sealed, and must not lie on the disk of a
/// server. Null where there is none (then the ordinary work folder is used).
Future<String?> emailMemoryDir() async {
  if (!Platform.isLinux || !await Directory('/dev/shm').exists()) return null;
  final d = '/dev/shm/xprs-mail-$pid';
  try {
    if (!await Directory(d).exists()) {
      await Directory(d).create();
      final r = await Process.run('chmod', ['700', d]);
      if (r.exitCode != 0) return null;
    }
    return d;
  } catch (_) {
    return null;
  }
}
