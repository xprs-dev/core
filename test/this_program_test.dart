// How a program finds itself to start once more (this_program_io.dart).
import 'dart:io';

import 'package:test/test.dart';
import 'package:xprs_core/src/util/this_program_io.dart';

void main() {
  test('one file is itself', () {
    final p = ThisProgram.of('/opt/xprs/lib/xprs-cli', '/opt/xprs/lib/xprs-cli');
    expect(p.command, ['/opt/xprs/lib/xprs-cli']);
    expect(p.folder, '/opt/xprs/lib');
  });

  test('in Termux the runtime beside it, whatever the process says it is', () {
    final dir = Directory.systemTemp.createTempSync('this_program_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final aot = '${dir.path}/xprs.aot';
    var p = ThisProgram.of(aot, '/system/bin/linker64');
    expect(p.command, ['/system/bin/linker64', aot], reason: 'no runtime there');
    File('${dir.path}/runtime').createSync();
    p = ThisProgram.of(aot, '/system/bin/linker64');
    expect(p.command, ['${dir.path}/runtime', aot]);
    expect(p.folder, dir.path);
  });
}
