// Уведомления о сообщениях и звонках на всех платформах.
// Android: приложение держит связь с сервером через фоновую службу (как другие клиенты Matrix без Google),
// поэтому уведомления и звонки приходят, даже когда Ласточка закрыта.
// Windows/macOS: при закрытии окна Ласточка остаётся в трее/строке меню.
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/timezone.dart' as tz;

import '../main.dart';
import '../calls/voip.dart' show callActive;
import '../pages/chat.dart';
import '../chat/share_in.dart' show SharedIn, onSharedIn;
import 'attention.dart';
import 'desktop.dart';
import 'diag.dart';
import 'push.dart';

final _fln = FlutterLocalNotificationsPlugin();
const _portName = 'lastochka_notification_actions';
bool _ready = false;

/// Открытый сейчас чат и видно ли окно — чтобы не уведомлять о том, что и так на экране.
String? openRoomId;
final visibility = ValueNotifier<bool>(true);
bool get appVisible => visibility.value;
set appVisible(bool v) => visibility.value = v;

const _system = MethodChannel('lastochka/system');

/// Android: экран поверх блокировки разрешён только во время звонка.
Future<void> setCallMode(bool on) async {
  if (!Platform.isAndroid) return;
  try {
    await _system.invokeMethod('callMode', on);
  } catch (_) {}
}

/// Действия с уведомлением звонка (ответить/отклонить) передаются сюда.
void Function(String action, String? payload)? onCallAction;

@pragma('vm:entry-point')
void notificationBackgroundHandler(NotificationResponse r) {
  // кнопка уведомления нажата без открытия окна — передаём в основную часть приложения
  IsolateNameServer.lookupPortByName(_portName)?.send([r.actionId ?? '', r.payload ?? '']);
}

Future<void> initNotifications() async {
  if (_ready) return;
  _ready = true;
  final port = ReceivePort();
  IsolateNameServer.removePortNameMapping(_portName);
  IsolateNameServer.registerPortWithName(port.sendPort, _portName);
  port.listen((m) {
    if (m is List && m.length == 2) _handle(m[0] as String, m[1] as String);
  });
  try {
    await _fln.initialize(
      settings: InitializationSettings(
        android: const AndroidInitializationSettings('ic_notification'),
        iOS: const DarwinInitializationSettings(requestAlertPermission: false, requestBadgePermission: false, requestSoundPermission: false),
        macOS: const DarwinInitializationSettings(),
        windows: WindowsInitializationSettings(appName: 'Ласточка', appUserModelId: 'Lastochka.App', guid: 'b4d2c8f0-5e1a-4c3b-9a7d-6f2e1d0c9b8a'),
        linux: const LinuxInitializationSettings(defaultActionName: 'Открыть'),
      ),
      onDidReceiveNotificationResponse: (r) => _handle(r.actionId ?? '', r.payload ?? ''),
      onDidReceiveBackgroundNotificationResponse: notificationBackgroundHandler,
    );
    // уведомление, по которому приложение было запущено
    final launch = await _fln.getNotificationAppLaunchDetails();
    final r = launch?.notificationResponse;
    if (launch?.didNotificationLaunchApp == true && r != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _handle(r.actionId ?? '', r.payload ?? ''));
    }
  } catch (e) {
    Logs().w('[Ласточка] уведомления недоступны', e);
  }
  client.onNotification.stream.listen(_onEvent);
  if (Platform.isAndroid) {
    // нажатия на уведомления, когда окно Ласточки было закрыто, приходят отсюда
    _system.setMethodCallHandler((call) async {
      if (call.method == 'notificationTap' && call.arguments is Map) {
        final m = call.arguments as Map;
        _handle('${m['action'] ?? ''}', '${m['payload'] ?? ''}');
      } else if (call.method == 'shared') {
        onSharedIn(call.arguments);
      } else if (call.method == 'push') {
        await onPushWake();
      } else if (call.method == 'pushToken') {
        await registerPush(token: '${call.arguments ?? ''}');
      } else if (call.method == 'networkChanged') {
        onNetworkChanged?.call();
      } else if (call.method == 'installStatus') {
        onInstallStatus?.call('${call.arguments}');
      } else if (call.method == 'redraw') {
        // окно перестроилось (сменился режим «поверх блокировки» и т. п.) — рисуем кадр заново целиком,
        // чтобы на экране не оставалась недорисованная картинка
        WidgetsBinding.instance.scheduleForcedFrame();
      }
      return null;
    });
    try {
      await _system.invokeMethod('ready');
    } catch (_) {}
  }
}

/// Телефон переключился на другую сеть (Android) — задаёт модуль звонков.
void Function()? onNetworkChanged;

/// Самообновление на Android: «pending» (ждёт подтверждения), «success», «fail:…».
void Function(String status)? onInstallStatus;

/// Спросить разрешение на уведомления (Android 13+, iOS, macOS).
Future<void> requestNotificationPermission() async {
  try {
    if (Platform.isAndroid) {
      final a = _fln.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
      await a?.requestNotificationsPermission();
      // экран входящего звонка поверх блокировки (Android 14+): спрашиваем один раз
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool('notify.fullscreenAsked') != true) {
        await prefs.setBool('notify.fullscreenAsked', true);
        await a?.requestFullScreenIntentPermission();
      }
    } else if (Platform.isIOS) {
      await _fln.resolvePlatformSpecificImplementation<IOSFlutterLocalNotificationsPlugin>()?.requestPermissions(alert: true, badge: true, sound: true);
    } else if (Platform.isMacOS) {
      await _fln.resolvePlatformSpecificImplementation<MacOSFlutterLocalNotificationsPlugin>()?.requestPermissions(alert: true, badge: true, sound: true);
    }
  } catch (_) {}
}

/// Случайная метка в уведомлении звонка: «Ответить» принимается только из нашего уведомления.
/// Другое приложение на телефоне может прислать Ласточке поддельное «нажатие», но метку не знает.
final _callNonce = List.generate(16, (_) => Random.secure().nextInt(36).toRadixString(36)).join();

/// Телефон заблокирован (экран блокировки системы). Только Android; на остальных — false.
Future<bool> keyguardLocked() async {
  if (!Platform.isAndroid) return false;
  try {
    return await _system.invokeMethod<bool>('keyguardLocked') ?? false;
  } catch (_) {
    return false;
  }
}

String _lastTap = '';
DateTime _lastTapAt = DateTime(2000);

void _handle(String action, String payload) {
  // одно нажатие может прийти двумя путями — обрабатываем один раз
  final key = '$action|$payload';
  if (key == _lastTap && DateTime.now().difference(_lastTapAt).inSeconds < 3) return;
  _lastTap = key;
  _lastTapAt = DateTime.now();
  if (payload.startsWith('call:')) {
    final rest = payload.substring(5);
    final i = rest.lastIndexOf(':'); // id звонка задаёт собеседник и в нём может быть «:»
    // без верной метки — не наше уведомление: ничего не делаем со звонком
    if (i < 0 || rest.substring(i + 1) != _callNonce) return;
    onCallAction?.call(action.isEmpty ? 'open' : action, rest.substring(0, i));
    // ответ и отбой из окна на экране блокировки — без открытия Ласточки
    if (action != 'decline' && action != 'answer_locked' && action != 'hangup') showMainWindow();
    return;
  }
  if (payload.isEmpty) return;
  showMainWindow();
  // напоминание: открыть чат на том самом сообщении
  if (payload.startsWith('remind:')) {
    final rest = payload.substring(7);
    final i = rest.indexOf('|');
    final room = i < 0 ? null : client.getRoomById(rest.substring(0, i));
    if (room != null) openRoom(room, jumpTo: rest.substring(i + 1));
    return;
  }
  final room = client.getRoomById(payload);
  if (room == null) return;
  openRoom(room);
}

/// Открыть чат из уведомления.
void openRoom(Room room, {String? jumpTo, SharedIn? share}) {
  final nav = navKey.currentState;
  if (nav == null) return;
  if (openRoomId == room.id && jumpTo == null && share == null) return;
  // вход ещё не подтверждён — чаты откроются после подтверждения
  if (client.isUnknownSession && client.encryption?.crossSigning.enabled == true) return;
  // во время звонка экран звонка не закрываем (иначе звонок бы оборвался) — чат открывается поверх
  if (callActive.value) {
    nav.push(MaterialPageRoute(builder: (_) => ChatPage(room: room, jumpTo: jumpTo, share: share)));
    return;
  }
  nav.popUntil((r) => r.isFirst);
  nav.push(MaterialPageRoute(builder: (_) => ChatPage(room: room, jumpTo: jumpTo, share: share)));
}

int _idFor(String roomId) => roomId.hashCode & 0x7fffffff;

Future<void> _onEvent(Event e) async {
  final room = e.room;
  if (openRoomId == room.id && checkAttention()) return;
  final prefs = await SharedPreferences.getInstance();
  if (prefs.getBool('notify.enabled') == false) return;
  // при включённом код-пароле текст сообщений в уведомлениях не показываем
  final showText = (prefs.getBool('notify.text') ?? true) && (prefs.getString('lock.hash') ?? '').isEmpty;
  var ev = e;
  if (ev.type == EventTypes.Encrypted && client.encryption != null) {
    try {
      ev = await client.encryption!.decryptRoomEvent(ev);
    } catch (e) {
      Diag.err('Уведомление: расшифровка', e);
    }
  }
  // звонки показываются отдельно; метка «звоню» для iPhone (ring.dart) — служебная
  if (ev.type.startsWith('m.call.') || ev.type == 'app.lastochka.call.ring') return;
  final roomName = room.getLocalizedDisplayname();
  final sender = ev.senderFromMemoryOrFallback.calcDisplayname();
  String body;
  if (ev.type == EventTypes.RoomMember) {
    body = 'Приглашение в чат';
  } else if (!showText || ev.type == EventTypes.Encrypted) {
    body = 'Новое сообщение';
  } else {
    body = eventPreview(ev, null);
  }
  final title = room.isDirectChat ? sender : roomName;
  if (!room.isDirectChat && showText && ev.type != EventTypes.RoomMember) body = '$sender: $body';
  final unread = room.notificationCount;
  try {
    await _fln.show(
      id: _idFor(room.id),
      title: title,
      body: body,
      payload: room.id,
      notificationDetails: NotificationDetails(
        android: AndroidNotificationDetails(
          'messages',
          'Сообщения',
          channelDescription: 'Новые сообщения в чатах',
          importance: Importance.high,
          priority: Priority.high,
          category: AndroidNotificationCategory.message,
          number: unread,
          subText: unread > 1 ? '$unread новых' : null,
          groupKey: 'lastochka.messages',
          color: const Color(0xFF3390EC),
        ),
        iOS: DarwinNotificationDetails(threadIdentifier: room.id),
        macOS: DarwinNotificationDetails(threadIdentifier: room.id),
      ),
    );
  } catch (err) {
    Logs().w('[Ласточка] уведомление не показано', err);
  }
}

Future<void> clearRoomNotification(String roomId) async {
  try {
    await _fln.cancel(id: _idFor(roomId));
  } catch (_) {}
}

const _callId = 7777;

/// Входящий звонок: полноэкранное уведомление (поверх блокировки на Android) с кнопками.
Future<void> showCallNotification(CallSession call) async {
  final name = call.remoteUser?.calcDisplayname() ?? call.room.getLocalizedDisplayname();
  final video = call.type == CallType.kVideo;
  if (Platform.isAndroid) {
    // Android: своё уведомление и отдельное окно поверх блокировки (CallScreen.kt) — главное окно
    // Ласточки свои настройки не меняет, поэтому после звонка нечему «застывать»
    try {
      await _system.invokeMethod('showCall', {'callId': call.callId, 'name': name, 'video': video, 'payload': 'call:${call.callId}:$_callNonce'});
    } catch (e) {
      Logs().w('[Ласточка] уведомление о звонке не показано', e);
    }
    return;
  }
  try {
    await _fln.show(
      id: _callId,
      title: name,
      body: video ? 'Входящий видеозвонок' : 'Входящий звонок',
      payload: 'call:${call.callId}:$_callNonce',
      notificationDetails: NotificationDetails(
        android: AndroidNotificationDetails(
          'calls',
          'Звонки',
          channelDescription: 'Входящие звонки',
          importance: Importance.max,
          priority: Priority.max,
          category: AndroidNotificationCategory.call,
          fullScreenIntent: true,
          ongoing: true,
          autoCancel: false,
          playSound: false, // мелодию играет само приложение
          timeoutAfter: 60000,
          color: const Color(0xFF43A047),
          actions: const [
            AndroidNotificationAction('decline', 'Отклонить', cancelNotification: true),
            AndroidNotificationAction('answer', 'Ответить', showsUserInterface: true, cancelNotification: true),
          ],
        ),
        iOS: const DarwinNotificationDetails(interruptionLevel: InterruptionLevel.timeSensitive),
        macOS: const DarwinNotificationDetails(),
      ),
    );
  } catch (e) {
    Logs().w('[Ласточка] уведомление о звонке не показано', e);
  }
}

/// Убрать все уведомления Ласточки (выход, экстренное удаление).
Future<void> clearAllNotifications() async {
  try {
    await _fln.cancelAll();
  } catch (_) {}
}

Future<void> clearCallNotification() async {
  try {
    if (Platform.isAndroid) await _system.invokeMethod('cancelCall');
    await _fln.cancel(id: _callId);
  } catch (_) {}
}

/// Android: состояние звонка для окна поверх блокировки (active — соединились, ended — закончен).
Future<void> callScreenState(String callId, String state) async {
  if (!Platform.isAndroid) return;
  try {
    await _system.invokeMethod('callUi', {'callId': callId, 'state': state});
  } catch (_) {}
}

/// Важное уведомление безопасности (новый вход в аккаунт).
Future<void> showSecurityNotification(String title, String body) async {
  try {
    await _fln.show(
      id: 9001,
      title: title,
      body: body,
      notificationDetails: const NotificationDetails(
        android: AndroidNotificationDetails('security', 'Безопасность', channelDescription: 'Новые входы в аккаунт', importance: Importance.high, priority: Priority.high),
        iOS: DarwinNotificationDetails(),
        macOS: DarwinNotificationDetails(),
      ),
    );
  } catch (_) {}
}

// ---------- напоминания о сообщениях (lib/chat/reminders.dart) ----------

const _reminderDetails = NotificationDetails(
  android: AndroidNotificationDetails('reminders', 'Напоминания', channelDescription: 'Напоминания о сообщениях', importance: Importance.high, priority: Priority.high),
  iOS: DarwinNotificationDetails(),
  macOS: DarwinNotificationDetails(),
);

/// Заголовок и текст напоминания. Текст сообщения — только если в настройках он разрешён в уведомлениях
/// и не включён код-пароль (как у обычных уведомлений).
Future<(String, String)> reminderTexts(String roomName, String preview) async {
  final prefs = await SharedPreferences.getInstance();
  final showText = (prefs.getBool('notify.text') ?? true) && (prefs.getString('lock.hash') ?? '').isEmpty;
  return ('Напоминание · $roomName', showText && preview.isNotEmpty ? preview : 'Вы просили напомнить об этом сообщении');
}

Future<void> showReminderNotification(int id, String roomId, String eventId, String roomName, String preview) async {
  final (title, body) = await reminderTexts(roomName, preview);
  try {
    await _fln.show(id: id, title: title, body: body, payload: 'remind:$roomId|$eventId', notificationDetails: _reminderDetails);
  } catch (e) {
    Logs().w('[Ласточка] напоминание не показано', e);
  }
}

/// Телефон и Mac: напоминание ставит сама система — придёт, даже если Ласточка закрыта.
Future<bool> scheduleReminderNotification(int id, DateTime at, String roomId, String eventId, String roomName, String preview) async {
  final (title, body) = await reminderTexts(roomName, preview);
  try {
    await _fln.zonedSchedule(
      id: id,
      title: title,
      body: body,
      payload: 'remind:$roomId|$eventId',
      scheduledDate: tz.TZDateTime.from(at.toUtc(), tz.UTC),
      notificationDetails: _reminderDetails,
      androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
    );
    return true;
  } catch (e) {
    Logs().w('[Ласточка] напоминание не поставлено', e);
    return false;
  }
}

Future<void> cancelReminderNotification(int id) async {
  try {
    await _fln.cancel(id: id);
  } catch (_) {}
}
