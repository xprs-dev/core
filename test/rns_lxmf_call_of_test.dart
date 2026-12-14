// The callsign inside an LXMF display name (RnsService.lxmfCallOf): today an
// XPRS install announces its bare callsign, later "nick CALLSIGN"; both must
// give the callsign to every reader that takes the name as one.
import 'package:test/test.dart';
import 'package:xprs_core/src/services/reticulum/rns_service.dart';

void main() {
  test('the bare callsign, as announced today', () {
    expect(RnsService.lxmfCallOf('X1ABCD'), 'X1ABCD');
    expect(RnsService.lxmfCallOf(' X3N5K5 '), 'X3N5K5');
  });

  test('"nick CALLSIGN": the callsign is the last word', () {
    expect(RnsService.lxmfCallOf('Max X1WATT'), 'X1WATT');
    expect(RnsService.lxmfCallOf('Café do Porto x1abcd'), 'X1ABCD');
    expect(RnsService.lxmfCallOf('Station CT1ABC-7'), 'CT1ABC-7');
  });

  test('a name without a callsign at the end is left whole', () {
    expect(RnsService.lxmfCallOf('John Smith'), 'John Smith');
    expect(RnsService.lxmfCallOf('FixedComp'), 'FixedComp');
    expect(RnsService.lxmfCallOf(''), '');
    expect(RnsService.lxmfCallOf(null), '');
  });
}
