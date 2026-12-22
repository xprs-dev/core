import 'package:test/test.dart';
import 'package:xprs_core/src/services/bridges/email/xprs_email_sender.dart';

void main() {
  const a = 'SZgjMnwrP6NZqUrMNfLtSWgC7KNnLsCl0Spc67B2rt4';
  const b = 'AbCdEfGhIjKlMnOpQrStUvWxYz0123456789_-abcde';

  test('the picture the editor writes is a file of the mail', () {
    const text = 'Hi Dave, the plan is attached.\n\n![picture]($a.jpg)';
    expect(emailFilesIn(text).map((r) => '${r.sha256}.${r.ext}'), ['$a.jpg']);
    expect(emailNameFiles(text, {a: 'attachment1.jpg'}),
        'Hi Dave, the plan is attached.\n\n[attachment1.jpg]');
  });

  test('a file: token and a markdown link count too, each file once', () {
    final text = 'see file:$b.pdf and [menu](file:$b.pdf) and ![x]($a.png)';
    expect(emailFilesIn(text).map((r) => r.ext), ['pdf', 'png']);
    expect(emailNameFiles(text, {b: 'attachment1.pdf', a: 'attachment2.png'}),
        'see [attachment1.pdf] and [attachment1.pdf] and [attachment2.png]');
  });

  test('plain text and web links have no files', () {
    expect(emailFilesIn('a [link](https://x.org) and ![p](x.jpg)'), isEmpty);
  });
}
