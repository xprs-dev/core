/*
 * TerminalKeys -- the private keys of the people logged in from a terminal
 * right now (app/docs/plan-ssh.md).
 *
 * A person logs in with their nsec: it IS the identity, so there is nothing to
 * set up, nothing to look up and nothing here worth stealing afterwards. It is
 * in memory for as long as a session of that person is open and written
 * nowhere: no store, no log, no other station. [scalarFor] is the fourth
 * signer of the publisher, beside the person of the device, the device X3 and
 * the bots; the last session to close drops it.
 */
import 'package:reticulum/reticulum.dart';

import '../people/xprs_people.dart';

class TerminalKeys {
  TerminalKeys({String? Function(String callsign)? holderOf})
      : _holderOf = holderOf ?? _directory;
  static final TerminalKeys instance = TerminalKeys();

  /// The npub a callsign belongs to, as this station knows it; null: nobody.
  final String? Function(String callsign) _holderOf;

  static String? _directory(String c) {
    final l = XprsPeople.instance.leaseOf(c);
    if (l == null ||
        DateTime.now().millisecondsSinceEpoch - l.lastMs >
            XprsPeople.leaseFor.inMilliseconds) {
      return null;
    }
    return l.holder;
  }

  final Map<String, BigInt> _open = {};
  final Map<String, int> _sessions = {};

  static String norm(String c) =>
      NostrCrypto.bareCallsign(c).trim().toUpperCase();

  static final RegExp _x1 = RegExp(r'^X1[A-Z0-9]{2,5}$');

  /// Is [name] somebody: an `X1` callsign, or an issued one the directory
  /// knows? Anything else is what an SSH client sends by itself, the name of
  /// the account on that computer, and says nothing about who it is.
  bool isCallsign(String name) {
    final c = norm(name);
    return _x1.hasMatch(c) || (c.isNotEmpty && _holderOf(c) != null);
  }

  /// Log in with [nsec]: the callsign it is, open for one more session, or
  /// null when it is no private key. [user] is the name typed, kept when it is
  /// this key's (a longer label, an issued callsign), else the callsign the
  /// key derives.
  ///
  /// A callsign is short, so a key can be searched for that derives somebody
  /// else's: one that belongs to another key is refused.
  String? open(String nsec, String user) {
    try {
      final hex = NostrCrypto.decodeNsec(nsec.trim());
      final pub = NostrCrypto.derivePublicKey(hex);
      final npub = NostrCrypto.encodeNpub(pub);
      final u = norm(user);
      final mine = _x1.hasMatch(u)
          ? NostrCrypto.deriveCallsign(pub, length: u.length - 2) ==
              u.substring(2)
          : u.isNotEmpty && _holderOf(u) == npub;
      final c = mine ? u : 'X1${NostrCrypto.deriveCallsign(pub)}';
      final holder = _holderOf(c);
      final d = BigInt.parse(hex, radix: 16);
      if ((holder != null && holder != npub) || (_open[c] ?? d) != d) {
        return null;
      }
      _open[c] = d;
      _sessions[c] = (_sessions[c] ?? 0) + 1;
      return c;
    } catch (_) {
      return null;
    }
  }

  /// A session of [callsign] ended; the last one drops the key.
  void close(String callsign) {
    final c = norm(callsign);
    final n = (_sessions[c] ?? 0) - 1;
    if (n > 0) {
      _sessions[c] = n;
      return;
    }
    _sessions.remove(c);
    _open.remove(c);
  }

  bool isOpen(String callsign) => _open.containsKey(norm(callsign));

  /// The key a wire from [from] is signed with, while a session of that
  /// person is open here; null otherwise.
  BigInt? scalarFor(String from) => _open[norm(from)];
}
