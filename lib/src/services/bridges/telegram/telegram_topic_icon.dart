/*
 * The icon Telegram draws for a topic that has no custom emoji: a disc in
 * the topic's colour with the first letter of its title. Small and drawn
 * once per colour and letter, on a worker (it is a PNG encode).
 */
import 'dart:typed_data';

import 'package:image/image.dart' as img;

/// A 96 px PNG: a disc of [color] (0xRRGGBB) with [letter] in white on it,
/// or the disc alone when [letter] is not one the built-in font draws.
Uint8List telegramTopicIcon((int, String) arg) {
  final (color, letter) = arg;
  const size = 96;
  final im = img.Image(width: size, height: size, numChannels: 4);
  img.fill(im, color: img.ColorRgba8(0, 0, 0, 0));
  final c = img.ColorRgba8((color >> 16) & 0xff, (color >> 8) & 0xff,
      color & 0xff, 255);
  img.fillCircle(im, x: size ~/ 2, y: size ~/ 2, radius: size ~/ 2 - 2,
      color: c, antialias: true);
  if (RegExp(r'^[A-Z0-9]$').hasMatch(letter)) {
    final font = img.arial48;
    final w = font.characters[letter.codeUnitAt(0)]?.xAdvance ?? 24;
    img.drawString(im, letter,
        font: font,
        x: (size - w) ~/ 2,
        y: (size - font.lineHeight) ~/ 2,
        color: img.ColorRgba8(255, 255, 255, 255));
  }
  return Uint8List.fromList(img.encodePng(im));
}
