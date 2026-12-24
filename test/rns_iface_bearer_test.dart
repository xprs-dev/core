// What a `via` label means to a person. rnsIfaceKind answers "is this local",
// which is one bit too coarse for a chip in front of a reader: it is why a
// message off the board on the bench used to say it came from Reticulum.
import 'package:test/test.dart';
import 'package:xprs_core/src/services/reticulum/rns_iface_kind.dart';

void main() {
  test('a local interface names its own bearer, not the lane', () {
    expect(rnsIfaceBearer('ble'), 'ble');
    expect(rnsIfaceBearer('ble5'), 'ble');
    expect(rnsIfaceBearer('lan'), 'lan');
    expect(rnsIfaceBearer('espnow'), 'espnow');
    expect(rnsIfaceBearer('lora0'), 'lora');
    expect(rnsIfaceBearer('wifi'), 'wifi');
    expect(rnsIfaceBearer('vhf'), 'vhf');
    expect(rnsIfaceBearer('kiss'), 'radio');
  });

  test('two devices on one LAN over TCP are on the LAN, not the internet', () {
    expect(rnsIfaceBearer('tcps#3:192.168.1.42:51234'), 'lan');
    expect(rnsIfaceBearer('tcp:10.0.0.7:4965'), 'lan');
    expect(rnsIfaceBearer('wfd:192.168.49.1:4242'), 'lan');
  });

  test('a client of our own hub is on the LAN only from a home address', () {
    expect(rnsIfaceBearer('lanhub#3:192.168.1.42:51234'), 'lan');
    expect(rnsIfaceBearer('lanhub#68:203.0.113.9:33735'), 'rns');
    expect(rnsIfaceBearer('lanhub#5:[2001:db8::7]:33735'), 'rns');
    // The web gateway on this machine: its visitors are anywhere.
    expect(rnsIfaceBearer('lanhub#46:127.0.0.1:39074'), 'rns');
    expect(rnsArrivedLocally('lanhub#68:203.0.113.9:33735', 0), isFalse);
  });

  test('only what genuinely crossed the internet is called rns', () {
    expect(rnsIfaceBearer('tcp:reticulum.example.org:4965'), 'rns');
    expect(rnsIfaceBearer('udp:203.0.113.9:4242'), 'rns');
    // No label at all: the honest answer is the lane it was handed over on.
    expect(rnsIfaceBearer(''), 'rns');
    expect(rnsIfaceBearer('   '), 'rns');
  });
}
