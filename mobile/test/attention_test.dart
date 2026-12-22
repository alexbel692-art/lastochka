import 'package:flutter_test/flutter_test.dart';
import 'package:lastochka/system/attention.dart';

void main() {
  bool at({bool visible = true, bool screen = true, bool locked = false, Duration? idle}) =>
      isAttending(visible: visible, screen: screen, locked: locked, idle: idle);

  test('прочитано — только когда человек у экрана', () {
    expect(at(), isTrue);
    expect(at(idle: const Duration(seconds: 5)), isTrue);
    expect(at(idle: awayAfter), isFalse, reason: 'отошёл от компьютера');
    expect(at(screen: false), isFalse, reason: 'экран заблокирован или RDP отключён');
    expect(at(locked: true), isFalse, reason: 'Ласточка заперта код-паролем');
    expect(at(visible: false), isFalse);
  });
}
