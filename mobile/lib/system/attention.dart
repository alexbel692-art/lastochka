// Смотрит ли человек на Ласточку прямо сейчас. Окно «в фокусе» — ещё не значит, что за компьютером кто-то есть:
// с открытым чатом на Windows новые сообщения сразу отмечались прочитанными, даже если человек ушёл или
// заблокировал экран. Сервер после этого убирал число со значка iPhone, и пропущенное было не заметить.
//
// Поэтому «прочитано» ставится, только если окно открыто, экран не заблокирован (и сеанс RDP подключён),
// Ласточка не заперта код-паролем и за компьютером недавно трогали мышь или клавиатуру.
import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';

import 'lock.dart';
import 'notify.dart' show appVisible, visibility;
import 'perf.dart' show screenShown;

/// Без мыши и клавиатуры дольше этого — человек, скорее всего, отошёл.
const awayAfter = Duration(seconds: 60);

/// Чистая логика — для тестов. [idle] == null: узнать не удалось (или телефон) — не учитываем.
bool isAttending({required bool visible, required bool screen, required bool locked, Duration? idle}) =>
    visible && screen && !locked && (idle == null || idle < awayAfter);

/// Человек у экрана. Меняется — открытый чат отмечает прочитанным накопившееся.
final ValueNotifier<bool> attended = ValueNotifier(true);
Timer? _watch;
Duration? Function()? _idle;

/// Проверить сейчас, не дожидаясь таймера.
bool checkAttention() {
  Duration? idle;
  try {
    idle = _idle?.call();
  } catch (_) {}
  return attended.value = isAttending(
    visible: appVisible,
    screen: screenShown.value,
    locked: AppLock.instance.locked.value,
    idle: idle,
  );
}

void startAttention() {
  if (_watch != null) return;
  try {
    _idle = Platform.isWindows ? _windowsIdle() : Platform.isMacOS ? _macIdle() : null;
  } catch (_) {}
  for (final l in <Listenable>[visibility, screenShown, AppLock.instance.locked]) {
    l.addListener(checkAttention);
  }
  // на телефоне хватает событий выше; на компьютере следим и за бездействием
  _watch = Timer.periodic(Duration(seconds: _idle == null ? 60 : 2), (_) => checkAttention());
  checkAttention();
}

final class _LastInput extends Struct {
  @Uint32()
  external int size;
  @Uint32()
  external int time;
}

Duration? Function() _windowsIdle() {
  final last = DynamicLibrary.open('user32.dll')
      .lookupFunction<Int32 Function(Pointer<_LastInput>), int Function(Pointer<_LastInput>)>('GetLastInputInfo');
  final ticks = DynamicLibrary.open('kernel32.dll').lookupFunction<Uint32 Function(), int Function()>('GetTickCount');
  final info = calloc<_LastInput>(); // один на всё время работы
  return () {
    info.ref.size = sizeOf<_LastInput>();
    if (last(info) == 0) return null;
    // оба счётчика 32-битные и раз в 49 дней начинаются с нуля — разность по модулю верна и тогда
    return Duration(milliseconds: (ticks() - info.ref.time) & 0xFFFFFFFF);
  };
}

Duration? Function() _macIdle() {
  final f = DynamicLibrary.open('/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics')
      .lookupFunction<Double Function(Int32, Uint32), double Function(int, int)>('CGEventSourceSecondsSinceLastEventType');
  // 0 — весь сеанс пользователя, 0xFFFFFFFF — любое действие (мышь, клавиатура)
  return () {
    final s = f(0, 0xFFFFFFFF);
    return s.isFinite && s >= 0 ? Duration(milliseconds: (s * 1000).round()) : null;
  };
}
