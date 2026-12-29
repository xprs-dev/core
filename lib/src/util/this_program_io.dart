/*
 * How this program is started once more, and the folder it lies in with what came
 * with it. One file on a desktop or a server. In Termux a runtime and what it runs:
 * there the process is not always the program (the newer Termux starts everything
 * through the linker of Android, an emulator through itself), so the runtime is
 * looked for beside the program that it runs (app/tool/build_termux.sh).
 */
import 'dart:io';

class ThisProgram {
  const ThisProgram(this.command, this.folder);

  /// The command and its first arguments.
  final List<String> command;
  final String folder;

  static final ThisProgram now = of(
      Platform.script.isScheme('file') ? Platform.script.toFilePath() : '', Platform.resolvedExecutable);

  /// [script]: what is run; [process]: the file of the process.
  static ThisProgram of(String script, String process) {
    if (script.endsWith('.dart')) return ThisProgram([process, script], File(process).parent.path);
    if (!script.endsWith('.aot')) return ThisProgram([process], File(process).parent.path);
    final here = File(script).absolute.parent.path;
    final runtime = '$here/runtime';
    return ThisProgram([File(runtime).existsSync() ? runtime : process, script], here);
  }
}
