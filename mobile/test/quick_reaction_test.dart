import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lastochka/chat/quick_reaction.dart';

void main() {
  late int doubles, taps;
  Future<void> show(WidgetTester t) async {
    doubles = taps = 0;
    await t.pumpWidget(MaterialApp(
      home: Center(
        child: DoubleTapWatch(
          onDoubleTap: () => doubles++,
          child: GestureDetector(onTap: () => taps++, child: Container(width: 200, height: 200, color: Colors.blue)),
        ),
      ),
    ));
  }

  Future<void> tap(WidgetTester t, Offset at, int startMs, {int holdMs = 40, Offset move = Offset.zero}) async {
    final g = await t.createGesture();
    await g.down(at, timeStamp: Duration(milliseconds: startMs));
    if (move != Offset.zero) await g.moveBy(move, timeStamp: Duration(milliseconds: startMs + 10));
    await g.up(timeStamp: Duration(milliseconds: startMs + holdMs));
    await t.pump();
  }

  testWidgets('два быстрых нажатия — реакция, и обычные нажатия не задерживаются', (t) async {
    await show(t);
    final c = t.getCenter(find.byType(Container));
    await tap(t, c, 1000);
    expect((taps, doubles), (1, 0), reason: 'первое нажатие сработало сразу');
    await tap(t, c, 1150);
    expect(doubles, 1);
    await tap(t, c, 1300);
    expect(doubles, 1, reason: 'третье нажатие — не вторая реакция');
  });

  testWidgets('медленные нажатия, прокрутка и удержание — не реакция', (t) async {
    await show(t);
    final c = t.getCenter(find.byType(Container));
    await tap(t, c, 1000);
    await tap(t, c, 1800);
    expect(doubles, 0);
    await tap(t, c, 3000, move: const Offset(0, 40));
    await tap(t, c, 3100, move: const Offset(0, 40));
    expect(doubles, 0);
    await tap(t, c, 5000);
    await tap(t, c, 5100, holdMs: 700);
    expect(doubles, 0);
  });
}
