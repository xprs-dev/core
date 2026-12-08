// Reaching a holder by the Reticulum identity it stated (XPRS.md 6.3.3,
// `idtype:reticulum`): a station that never heard the device's announce
// computes the device's destinations from the hash alone and asks a path.
import 'package:reticulum/reticulum.dart';
import 'package:test/test.dart';
import 'package:xprs_core/src/services/reticulum/rns_service.dart';

void main() {
  test('a destination follows from the identity hash alone', () async {
    final id = await RnsIdentity.generate();
    for (final aspects in const [
      ['files'],
      ['wapp'],
    ]) {
      final want = RnsDestination.hash(id, 'xprs', aspects)
          .map((x) => x.toRadixString(16).padLeft(2, '0'))
          .join();
      expect(RnsService.destOfIdentityHash(id.hexHash, 'xprs', aspects), want);
      expect(
          RnsService.destOfIdentityHash(
              ' ${id.hexHash.toUpperCase()} ', 'xprs', aspects),
          want,
          reason: 'case and spaces do not matter');
    }
    expect(RnsService.destOfIdentityHash('abc', 'xprs', ['files']), isNull);
    expect(RnsService.destOfIdentityHash('zz' * 16, 'xprs', ['files']), isNull);
  });

}
