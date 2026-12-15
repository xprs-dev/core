/*
 * The digest at the end of a chunked hash: `crypto.sha256` (or any hash)
 * fed piece by piece, so a file of any size is hashed with one piece in
 * memory. One copy for the core (docs/reusable.md).
 */
import 'package:crypto/crypto.dart' as crypto;

/// Catches the one [crypto.Digest] a chunked conversion produces:
///
/// ```dart
/// final sink = DigestSink();
/// final input = crypto.sha256.startChunkedConversion(sink);
/// input..add(a)..add(b)..close();
/// sink.value!.bytes;
/// ```
class DigestSink implements Sink<crypto.Digest> {
  crypto.Digest? value;
  @override
  void add(crypto.Digest data) => value = data;
  @override
  void close() {}
}
