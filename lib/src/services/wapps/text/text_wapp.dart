/*
 * A wapp running for a screen made of text. The engine is the host's (a
 * server runs WebAssembly its own way, the app another); the text screen
 * ([WappText]) only needs what passes between a wapp and any screen: its
 * declared screens, the messages it sends to them, the commands it takes back
 * (apps/wapps.md 5).
 */
import '../geoui/geoui_ast.dart';

abstract class TextWapp {
  /// The folder it is in: `chat`.
  String get name;
  String get title;

  /// Every screen block it declares.
  List<GeoUiBlock> get screens;

  /// The commands it has in a terminal (`$: command`), which it runs itself
  /// (apps/sdk/wapp_cli.h).
  List<GeoUiBlock> get commands;

  /// A label of its own (`@screen.chat`) in words.
  String words(String label);

  /// What it sends to its screen (`ui.*`, `notify`), as it sends it.
  void Function(Map<String, dynamic> msg)? onMessage;

  /// A command from the person; done when the wapp has acted on it. What it
  /// says while it does goes to [onMessage], where one is given.
  Future<void> send(Map<String, dynamic> command,
      {void Function(Map<String, dynamic> msg)? onMessage});

  /// It is gone without having been closed (its process hung or crashed): the
  /// host may open it again.
  void Function(String why)? onEnd;

  void close();
}

/// A wapp a host offers in its terminal, opened when somebody goes in.
class TextWappOffer {
  const TextWappOffer(this.name, this.info, this.open,
      {this.email = false, this.commands = const {}, this.enter = '', this.forms = const {}, this.short = const {}});
  final String name;
  final String info;

  /// It reads the e-mail of the person (the permission `email.read`).
  final bool email;
  final Future<TextWapp> Function() open;

  /// Its commands that need no room, with a line of help each. They work in
  /// its folder.
  final Map<String, String> commands;

  /// Other words for some of them (`"short"`), each with the command it is.
  final Map<String, String> short;

  /// What going in is for.
  final String enter;

  /// The commands of it that are never words, with the form that makes a line
  /// one (`"form"`): `msg` typed in another wapp's room is not said there; they
  /// are told where it works.
  final Map<String, RegExp> forms;
}

/// The wapps a station has, each loaded (people find it in the terminal) or
/// not. Its owners turn them on and off while it runs.
abstract class TextWappShelf {
  List<({String name, bool on, String info})> get all;

  /// Null when done, else why not.
  String? turn(String name, bool on);
}
