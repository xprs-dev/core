// The `xprs` command as a program of its own, for xprs_command_end_test.dart.
import 'dart:io';

import 'package:xprs_core/src/services/terminal/client/xprs_command_io.dart';

Future<void> main(List<String> args) async =>
    exit(await XprsCommand(
            dataDir: Platform.environment['XPRS_TEST_DIR'] ??
                Directory.systemTemp.path,
            answerWithin: Duration(
                milliseconds: int.parse(
                    Platform.environment['XPRS_TEST_WITHIN'] ?? '60000')))
        .run(args));
