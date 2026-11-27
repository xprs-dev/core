// MediaFetch.noteBytes: a lane saying "bytes moved" becomes one `fetching`
// event per file per coalescing gap, so a progress bar redraws on arrival
// without a timer of its own, and a burst of chunks is not a burst of redraws.
import 'dart:async';

import 'package:test/test.dart';
import 'package:xprs_core/src/services/media/media_fetch.dart';

void main() {
  test('a burst of chunks is one event, in base64url, and a later one another',
      () async {
    final sha = 'A' * 43;
    final hex = '00' * 32; // the same 32 bytes, as a lane keyed by hex says it
    final got = <MediaEvent>[];
    final sub = MediaFetch.instance.events.listen(got.add);
    addTearDown(sub.cancel);

    for (var i = 0; i < 20; i++) {
      MediaFetch.instance.noteBytes(i.isEven ? sha : hex);
    }
    MediaFetch.instance.noteBytes('file:$sha.jpg');
    expect(got, isEmpty, reason: 'coalesced, not one per chunk');

    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(got.map((e) => (e.sha, e.state)), [(sha, MediaState.fetching)]);

    MediaFetch.instance.noteBytes(sha);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(got, hasLength(2));
  });

  test('a file already here says nothing more', () async {
    final sha = 'B' * 43;
    final got = <MediaEvent>[];
    final sub = MediaFetch.instance.events.listen(got.add);
    addTearDown(sub.cancel);

    MediaFetch.instance.noteBytes(sha);
    MediaFetch.instance.notePut(sha, 10, 'jpg'); // arrives before the gap ends
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(got.map((e) => e.state), [MediaState.ready]);
  });
}
