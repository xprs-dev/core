/*
 * XprsAccount -- the account a person of this device has on another network, and
 * what the core may ask of it. One contract for all of them: whoever sends,
 * lists, opens or names a conversation asks the account of its network
 * ([XprsRouter.accountOf]) and does not know which network it is.
 *
 * It is about the person's own conversations. Words of others from one network
 * into another are [XprsNetwork]'s.
 */
import '../xprs/xprs_packet.dart';

abstract class XprsAccount {
  /// The word of its network (xprs_networks.dart).
  String get network;

  /// [p], said by the person here to somebody there, whose identifier is [id]:
  /// [text] its words as they typed them, [replyTo] what they answer. False when
  /// it cannot go.
  bool send(XprsPacket p, String id, {required String text, String replyTo = ''});

  /// Does the network itself seal what is between two people?
  bool get seals => false;

  /// The person likes message [parent] of [to], or takes it back. Null where a
  /// like is a packet like any other ([send]); false when it cannot be said.
  bool? react(String to, String parent, bool undo) => null;

  /// Conversation [call] was opened: bring its recent messages. Null when its
  /// history is kept by the archives, as everybody else's.
  bool? history(String call) => null;

  /// What is known of [call]; [heard] is what this station heard of it.
  Map<String, dynamic>? station(String call, Map<String, dynamic>? Function() heard) => heard();

  /// Conversations whose name or address holds [query], as rows of XprsNames.
  List<Map<String, Object>> find(String query, int limit) => const [];

  /// The conversation [call] is a folder of, or null.
  String? folderOf(String call) => null;
}
