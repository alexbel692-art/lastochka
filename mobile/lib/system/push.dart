// Уведомления через Google (FCM) — версия из Google Play; через Apple (APNs) — iPhone.
//
// Google Play: там нет постоянной фоновой службы (правила Play): сервер Matrix отправляет «толчок» через
// шлюз уведомлений (Sygnal) в Firebase, Firebase будит Ласточку, она синхронизируется и сама показывает
// уведомление о сообщении или звонке. Во «толчке» нет текста сообщений — только номер события
// (формат event_id_only), поэтому Google переписку не видит.
//
// iPhone: Ласточку в фоне система «замораживает» и будить ради синхронизации не даёт. Два канала:
// • сообщения — шлюз просит Apple показать «Новое сообщение» без текста и отправителя (сервер знает
//   только номер события);
// • звонки — VoIP-уведомление по метке «звоню» (calls/ring.dart) с именем звонящего: iPhone показывает
//   входящий звонок через CallKit и будит Ласточку.
// Оба идут через фильтр шлюза (server/ringgate): он отправляет в VoIP только метки звонков, а уведомления
// о сообщениях на время звонка в этом чате придерживает — чтобы поверх звонка не сыпались «Новое сообщение».
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../calls/ring.dart' show CallKit, ringType;
import '../calls/voip.dart' show ringing;
import '../main.dart' show client;

/// Сборка для Google Play (--dart-define=PLAY=true).
const bool playBuild = bool.fromEnvironment('PLAY');

/// Адрес шлюза уведомлений (секрет сборки PUSH_GATEWAY), например https://…/_matrix/push/v1/notify.
const String pushGateway = String.fromEnvironment('PUSH_GATEWAY');

/// Должен совпадать с именем приложения в настройках шлюза (sygnal.yaml).
String get pushAppId => Platform.isIOS ? 'app.lastochka.ios' : 'app.lastochka.android';
const _voipAppId = 'app.lastochka.ios.voip';

/// iPhone: фильтр шлюза (server/ringgate) рядом с Sygnal — тот же адрес с меткой ?ring=1 (Caddy отправляет
/// такие запросы в ringgate). Путь менять нельзя: Synapse принимает только …/_matrix/push/v1/notify.
String get _iosGateway => Uri.parse(pushGateway).replace(queryParameters: const {'ring': '1'}).toString();

const _guard = MethodChannel('lastochka/device_guard');

/// Что Apple показывает на экране: в «толчке» шлюза нет текста — только номер события.
const Map<String, Object?> _iosPayload = {
  'aps': {
    'alert': {'title': 'Ласточка', 'body': 'Новое сообщение'},
    'sound': 'default',
    'thread-id': 'lastochka',
  },
};

const _system = MethodChannel('lastochka/system');

bool get pushSupported => ((Platform.isAndroid && playBuild) || Platform.isIOS) && pushGateway.isNotEmpty;

/// Зарегистрировать телефон на сервере Matrix для уведомлений через Google (Android) или Apple (iPhone).
/// Повторный вызов с тем же ключом ничего не меняет на сервере.
Future<void> registerPush({String? token}) async {
  if (!pushSupported || !client.isLogged()) return;
  try {
    token ??= Platform.isIOS
        ? await _guard.invokeMethod<String>('apnsToken').timeout(const Duration(seconds: 30))
        : await _system.invokeMethod<String>('pushToken');
    if (token == null || token.isEmpty) {
      Logs().w('[Ласточка] уведомления: нет ключа устройства');
      return;
    }
    final prefs = await SharedPreferences.getInstance();
    if (Platform.isIOS) return await _registerIos(prefs, token);
    final mark = '${client.userID}|${client.deviceID}|$pushAppId|$token';
    if (prefs.getString('push.registered') == mark) return;
    await client.postPusher(
      Pusher(
        pushkey: token,
        kind: 'http',
        appId: pushAppId,
        appDisplayName: 'Ласточка',
        deviceDisplayName: client.deviceName ?? (Platform.isIOS ? 'iPhone' : 'Android'),
        lang: 'ru',
        data: PusherData(
          url: Uri.parse(pushGateway),
          format: 'event_id_only',
          additionalProperties: Platform.isIOS ? const {'default_payload': _iosPayload} : const {},
        ),
      ),
      append: true,
    );
    await prefs.setString('push.registered', mark);
    Logs().i('[Ласточка] уведомления через ${Platform.isIOS ? 'Apple' : 'Google'} включены');
  } catch (e, st) {
    Logs().w('[Ласточка] не удалось включить уведомления', e, st);
  }
}

/// iPhone: уведомления о сообщениях (APNs) и о звонках (VoIP + CallKit).
Future<void> _registerIos(SharedPreferences prefs, String token) async {
  final voip = await CallKit.voipToken();
  final mark = 'v2|${client.userID}|${client.deviceID}|$token|$voip';
  if (prefs.getString('push.registered') == mark) return;
  final name = client.deviceName ?? 'iPhone';
  await client.postPusher(
    Pusher(
      pushkey: token,
      kind: 'http',
      appId: pushAppId,
      appDisplayName: 'Ласточка',
      deviceDisplayName: name,
      lang: 'ru',
      data: PusherData(url: Uri.parse(_iosGateway), format: 'event_id_only', additionalProperties: const {'default_payload': _iosPayload}),
    ),
    append: true,
  );
  if (voip != null && voip.isNotEmpty) {
    // без format: фильтру шлюза нужен тип события (метка звонка) и имя звонящего
    await client.postPusher(
      Pusher(
        pushkey: voip,
        kind: 'http',
        appId: _voipAppId,
        appDisplayName: 'Ласточка — звонки',
        deviceDisplayName: name,
        lang: 'ru',
        data: PusherData(url: Uri.parse(_iosGateway)),
      ),
      append: true,
    );
    // правило уведомлений: метка «звоню» — повод для уведомления (по умолчанию сервер её пропускает)
    await client.setPushRule(PushRuleKind.override, ringType, ['notify'], conditions: [
      PushCondition(kind: 'event_match', key: 'type', pattern: ringType),
    ]);
  } else {
    Logs().w('[Ласточка] звонки через CallKit: нет VoIP-ключа устройства');
  }
  await prefs.setString('push.registered', mark);
  Logs().i('[Ласточка] уведомления через Apple включены${voip == null ? '' : ' (и звонки)'}');
}

/// Забрать новые события с сервера сразу (разбудило уведомление или звонок).
Future<void> wakeSync() async {
  if (!client.isLogged()) return;
  try {
    await client.abortSync();
    client.backgroundSync = true;
    await client.oneShotSync().timeout(const Duration(seconds: 15));
  } catch (e) {
    Logs().w('[Ласточка] синхронизация по уведомлению', e);
  }
}

/// Служба с микрофоном на время звонка (версия из Google Play).
Future<void> callService(bool on) async {
  if (!Platform.isAndroid || !playBuild) return;
  try {
    await _system.invokeMethod('callService', on);
  } catch (_) {}
}

/// Пришёл «толчок» от Google: сразу забрать новые сообщения и звонки.
Future<void> onPushWake() async {
  final started = DateTime.now();
  try {
    if (client.isLogged()) {
      // пока Ласточка спала, Android отключал ей сеть: незаконченный запрос синхронизации «повис»,
      // и oneShotSync ждал именно его (до таймаута). Бросаем его и сразу начинаем новый — он вернёт
      // новые события (сообщения, входящий звонок) за секунду-две
      await client.abortSync();
      client.backgroundSync = true;
      await client.oneShotSync().timeout(const Duration(seconds: 15));
    }
    // входящий звонок разбирается уже после синхронизации (расшифровка, уведомление о звонке) —
    // даём на это время, а пока звонок звонит, не отпускаем: иначе Android «заморозит» свёрнутую
    // Ласточку, и звонок покажется только когда её откроют
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    while (ringing != null && DateTime.now().difference(started) < const Duration(seconds: 25)) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
  } catch (e) {
    Logs().w('[Ласточка] синхронизация по уведомлению Google', e);
  } finally {
    // уведомления показаны — системе можно снова «усыпить» Ласточку
    try {
      await _system.invokeMethod('pushDone');
    } catch (_) {}
  }
}
