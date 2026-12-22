import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lastochka/chat/photo_draw.dart';

Future<ui.Image> _photo(int w, int h) async {
  final rec = ui.PictureRecorder();
  final c = Canvas(rec);
  c.drawRect(Rect.fromLTWH(0, 0, w / 2, h.toDouble()), Paint()..color = const Color(0xFFFF0000));
  c.drawRect(Rect.fromLTWH(w / 2, 0, w / 2, h.toDouble()), Paint()..color = const Color(0xFF0000FF));
  return rec.endRecording().toImage(w, h);
}

Future<Color> _at(ui.Image im, int x, int y) async {
  final d = (await im.toByteData(format: ui.ImageByteFormat.rawRgba))!;
  final i = (y * im.width + x) * 4;
  return Color.fromARGB(d.getUint8(i + 3), d.getUint8(i), d.getUint8(i + 1), d.getUint8(i + 2));
}

void main() {
  test('рамка обрезки не выходит за фото и не схлопывается', () {
    expect(moveCrop(fullPhoto, -1, -1, const Offset(-0.5, -0.5)), fullPhoto);
    final c = moveCrop(fullPhoto, 1, 0, const Offset(-5, 0));
    expect(c.width, closeTo(minCrop, 1e-9));
    expect(c.height, 1);
    final m = moveCrop(const Rect.fromLTWH(0.2, 0.2, 0.5, 0.5), 0, 0, const Offset(9, -9));
    expect(m.right, closeTo(1, 1e-9));
    expect(m.top, closeTo(0, 1e-9));
    expect(m.width, closeTo(0.5, 1e-9));
  });

  testWidgets('отправляется обрезанное фото с линией на своём месте', (t) async {
    await t.runAsync(() async {
      final im = await _photo(200, 100);
      final line = PhotoStroke(const Color(0xFF00FF00), 0.1)..points.addAll(const [Offset(0.75, 0.2), Offset(0.75, 0.8)]);
      final out = await renderPhoto(im, [line], const Rect.fromLTRB(0.5, 0, 1, 1));
      expect((out.width, out.height), (100, 100));
      expect(await _at(out, 10, 50), const Color(0xFF0000FF), reason: 'осталась правая, синяя половина');
      expect(await _at(out, 50, 50), const Color(0xFF00FF00), reason: 'линия — там же, где её провели');
    });
  });

  testWidgets('надпись попадает на картинку', (t) async {
    await t.runAsync(() async {
      final im = await _photo(200, 100);
      final out = await renderPhoto(im, [PhotoText(const Color(0xFFFFFFFF), 'Тест', 0.4, const Offset(0.5, 0.5))], fullPhoto);
      final a = (await im.toByteData())!.buffer.asUint8List(), b = (await out.toByteData())!.buffer.asUint8List();
      var changed = 0;
      for (var i = 0; i < a.length; i++) {
        if (a[i] != b[i]) changed++;
      }
      expect(changed, greaterThan(500));
    });
  });
}
