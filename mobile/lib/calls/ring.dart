// Входящие звонки на iPhone через CallKit — экран звонка как у обычного телефона, даже когда
// Ласточка закрыта.
//
// Звонки в Ласточке зашифрованы, и сервер не отличает приглашение в звонок от сообщения. Поэтому
// звонящий перед приглашением отправляет в чат незашифрованную метку [ringType]. В ней нет ничего,
// кроме «видео или голос»: ни ключей, ни данных соединения. Сервер Matrix по правилу уведомлений
// (его ставит iPhone собеседника, см. push.dart) передаёт метку на шлюз Ласточки, а шлюз — Apple
// как VoIP-уведомление с именем звонящего. iPhone сам показывает входящий звонок и будит Ласточку:
// она синхронизируется, получает зашифрованное приглашение и соединяет звонок, когда человек ответит.
//
// Звонок в CallKit привязан к чату (в личном чате звонок один), а не к номеру звонка: метка уходит
// раньше приглашения, номера звонка в ней ещё нет.
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:matrix/matrix.dart';

import '../main.dart' show client;
import '../system/diag.dart';
import '../system/notify.dart' show appVisible, onCallAction;
import '../system/push.dart' show wakeSync;
import '../system/trust.dart' show ensureCanSend;
import 'voip.dart';

/// Тип незашифрованной метки «звоню». Другие приложения Matrix её не показывают.
const ringType = 'app.lastochka.call.ring';

/// Отправить метку перед приглашением в звонок. Ошибка не мешает самому звонку.
Future<void> sendRing(Room room, {required bool video}) async {
  ensureCanSend(room); // смена ключа собеседника — звонок не начинается
  try {
    await client
        .sendMessage(room.id, ringType, client.generateUniqueTransactionId(), {'video': video, 'v': 1})
        .timeout(const Duration(seconds: 4));
  } catch (e) {
    Diag.err('Метка звонка', e);
  }
}

class _Ring {
  _Ring(this.video);
  final bool video;
  CallSession? session;
  bool answered = false; // ответили в CallKit
  bool declined = false; // отклонили в CallKit до того, как пришло приглашение
  Timer? giveUp;
}

/// Мост к CallKit (только iPhone): системная часть — packages/device_guard (LastochkaCalls).
class CallKit {
  static const _ch = MethodChannel('lastochka/callkit');
  static final _rings = <String, _Ring>{}; // чат → звонок в CallKit

  static bool get enabled => Platform.isIOS;

  /// Ключ устройства для VoIP-уведомлений Apple (base64) или null.
  static Future<String?> voipToken() async {
    if (!enabled) return null;
    try {
      return await _ch.invokeMethod<String>('voipToken').timeout(const Duration(seconds: 20));
    } catch (_) {
      return null;
    }
  }

  static Future<void> init() async {
    if (!enabled) return;
    _ch.setMethodCallHandler((c) async {
      final a = (c.arguments as Map?)?.cast<String, Object?>() ?? const {};
      final room = '${a['room'] ?? ''}';
      switch (c.method) {
        case 'incoming':
          _incoming(room, a['video'] == true);
        case 'answer':
          _answer(room);
        case 'end':
          _end(room);
        case 'mute':
          final s = _rings[room]?.session;
          if (s != null && !s.callHasEnded) unawaited(s.setMicrophoneMuted(a['muted'] == true).catchError((_) {}));
        case 'reset':
          for (final r in _rings.values) {
            r.giveUp?.cancel();
          }
          _rings.clear();
      }
      return null;
    });
    // события, пришедшие, пока Dart запускался (Ласточку разбудил звонок), — теперь
    try {
      await _ch.invokeMethod('ready');
    } catch (_) {}
  }

  static void _incoming(String room, bool video) {
    Diag.mark('CallKit: входящий звонок');
    _rings[room]?.giveUp?.cancel();
    final r = _rings[room] = _Ring(video);
    // приглашение уже пришло (Ласточка была открыта) — привязываем сразу
    final cur = ringing;
    if (cur != null && cur.room.id == room) attach(cur);
    // Ласточка открыта и звонит сама — второй (системный) экран не нужен
    if (appVisible && r.session != null) {
      end(room, 'elsewhere');
      return;
    }
    // забрать приглашение с сервера; если его так и нет — звонок уже отменили
    unawaited(wakeSync());
    r.giveUp = Timer(const Duration(seconds: 25), () {
      if (_rings[room] == r && r.session == null) {
        Diag.mark('CallKit: приглашение не пришло — звонок снят');
        end(room, 'failed');
      }
    });
  }

  /// Модуль звонков получил входящий звонок: связать его со звонком в CallKit, если он есть.
  /// true — звонок показан системой (своё уведомление о звонке не нужно).
  static bool attach(CallSession s) {
    if (!enabled) return false;
    final r = _rings[s.room.id];
    if (r == null || r.session == s) return r != null;
    r.session = s;
    r.giveUp?.cancel();
    s.onCallStateChanged.stream.listen((st) {
      if (st == CallState.kEnded) {
        end(s.room.id, r.answered ? 'local' : 'remote');
      } else if (st == CallState.kConnecting || st == CallState.kConnected) {
        // ответили в самой Ласточке, а не на системном экране — системный убираем
        if (!r.answered) end(s.room.id, 'elsewhere');
      }
    });
    if (r.declined) {
      onCallAction?.call('decline', s.callId);
    } else if (r.answered) {
      _answerSession(s);
    }
    return true;
  }

  static void _answer(String room) {
    final r = _rings[room];
    if (r == null) return;
    r.answered = true;
    final s = r.session;
    if (s != null) _answerSession(s);
  }

  static void _answerSession(CallSession s) {
    if (ringing != s) return;
    // ответ с экрана блокировки — только голосом: камера включится в самой Ласточке
    onCallAction?.call(appVisible ? 'answer' : 'answer_locked', s.callId);
  }

  static void _end(String room) {
    final r = _rings.remove(room);
    if (r == null) return;
    r.giveUp?.cancel();
    final s = r.session;
    if (s == null) {
      // приглашение ещё не пришло — отклоним, когда придёт
      r.declined = true;
      _rings[room] = r;
      r.giveUp = Timer(const Duration(seconds: 40), () => _rings.remove(room));
      return;
    }
    if (s.callHasEnded) return;
    if (ringing == s) {
      onCallAction?.call('decline', s.callId);
    } else {
      unawaited(hangupCall(s));
    }
  }

  /// Убрать звонок с системного экрана. reason: remote, local, elsewhere, failed.
  static void end(String room, String reason) {
    final r = _rings.remove(room);
    r?.giveUp?.cancel();
    if (r == null || !enabled) return;
    unawaited(_ch.invokeMethod('end', {'room': room, 'reason': reason}).catchError((_) {}));
  }
}
