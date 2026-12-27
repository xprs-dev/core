// The `xprs` command as a program of its own, for xprs_command_end_test.dart.
import 'dart:io';

import 'package:xprs_core/src/services/terminal/client/xprs_command_io.dart';

Future<void> main(List<String> args) async =>
    exit(await XprsCommand(dataDir: Directory.systemTemp.path).run(args));
