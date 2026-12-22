import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/quick_reaction.dart';
import '../main.dart';
import '../system/desktop.dart';
import '../system/notify.dart';
import '../system/updater.dart';
import 'passcode.dart';
import 'appearance.dart';
import '../chat/drafts.dart';
import '../chat/forward.dart' show pickRooms;
import '../matrix_client.dart';
import 'package:image_picker/image_picker.dart';
import '../system/diag.dart';
import '../system/media_clean.dart';
import 'backup.dart';
import 'storage.dart';
import '../system/pinning.dart';
import '../system/clipboard.dart';
import 'sessions.dart';
import '../system/media_policy.dart';
import '../system/privacy.dart';
import '../system/trust.dart';
import '../widgets/avatar.dart';
import 'login.dart';
import '../chat/link_preview.dart' show linkPreviews, setLinkPreviews;
import '../calls/voip.dart' show micNoise, micGain, micNoisePref, micGainPref;
import '../system/push.dart' show playBuild;

/// Своё имя или фото изменились — экраны перечитывают профиль (раньше новое имя было видно только после перезапуска).
final ownProfileChanged = ValueNotifier<int>(0);

Future<void> _ownProfileUpdated() async {
  try {
    await client.database.markUserProfileAsOutdated(client.userID!);
  } catch (_) {}
  ownProfileChanged.value++;
}

Future<void> logout(BuildContext context) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (c) => AlertDialog(
      title: const Text('Выйти из аккаунта?'),
      content: const Text('Сообщения на этом устройстве будут удалены. Без секретной фразы старую переписку потом прочитать не получится.'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Отмена')),
        TextButton(onPressed: () => Navigator.pop(c, true), child: const Text('Выйти', style: TextStyle(color: Colors.redAccent))),
      ],
    ),
  );
  if (ok != true) return;
  await logoutNow();
}

/// Выйти без вопросов (после подтверждения).
Future<void> logoutNow() async {
  await clearAllNotifications();
  await Diag.wipeLocal();
  await purgeDecryptedFiles();
  await Trust.instance.resetOwnDevices();
  await Drafts.instance.clearAll().catchError((_) {});
  await Scheduler.instance.clearAll().catchError((_) {});
  try {
    await client.logout().timeout(const Duration(seconds: 10));
  } catch (_) {
    await client.clear();
  }
  // список собеседников и отметки о проверке ключей — не оставляем после выхода
  try {
    final prefs = await SharedPreferences.getInstance();
    for (final k in prefs.getKeys().where((k) => k.startsWith('trust.') || k.startsWith('lastochka.stk.')).toList()) {
      await prefs.remove(k);
    }
  } catch (_) {}
  navKey.currentState?.pushAndRemoveUntil(MaterialPageRoute(builder: (_) => const LoginPage()), (_) => false);
}

/// Экстренное удаление: всё, что Ласточка хранит на устройстве, стирается без вопросов.
/// Сначала — данные (экран блокировки остаётся, пока они не удалены), потом сеанс на сервере
/// завершается в фоне, и Ласточка закрывается: при следующем запуске — чистый экран входа.
Future<void> wipeDevice() async {
  final hs = client.homeserver, token = client.accessToken;
  try {
    await client.clear();
  } catch (_) {}
  try {
    await client.dispose(closeDatabase: true);
  } catch (_) {}
  await clearAllNotifications();
  await Diag.wipeLocal();
  await purgeDecryptedFiles();
  try {
    await wipeLocalStorage(); // база уже закрыта выше; если файл всё же занят — ключ остаётся, база откроется
  } catch (_) {}
  try {
    await (await SharedPreferences.getInstance()).clear(); // и код-пароль, и черновики, и отложенные
  } catch (_) {}
  if (hs != null && token != null) {
    try {
      await CertPinning.instance.httpClient().post(hs.resolve('/_matrix/client/v3/logout'), headers: {'authorization': 'Bearer $token', 'content-type': 'application/json'}, body: '{}').timeout(const Duration(seconds: 4));
    } catch (_) {}
  }
  exit(0);
}

class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key});
  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  Profile? _me;
  SharedPreferences? _p;
  bool _battery = true, _autostart = true, _openOnLogin = true;

  @override
  void initState() {
    super.initState();
    client.fetchOwnProfile().then((p) {
      if (mounted) setState(() => _me = p);
    });
    SharedPreferences.getInstance().then((p) => mounted ? setState(() => _p = p) : null);
    isIgnoringBatteryOptimizations().then((v) => mounted ? setState(() => _battery = v) : null);
    autostartEnabled().then((v) => mounted ? setState(() => _autostart = v) : null);
    openOnLogin().then((v) => mounted ? setState(() => _openOnLogin = v) : null);
  }

  bool _pref(String k, [bool def = true]) => _p?.getBool(k) ?? def;
  Future<void> _set(String k, bool v) async {
    await _p?.setBool(k, v);
    setState(() {});
  }

  Widget _switch(IconData icon, String title, String sub, bool value, ValueChanged<bool> onChanged) => SwitchListTile(
        secondary: Icon(icon, color: Theme.of(context).hintColor),
        title: Text(title),
        subtitle: Text(sub),
        value: value,
        onChanged: onChanged,
      );

  Future<void> _mediaPolicy() async {
    final v = await showDialog<String>(
      context: context,
      builder: (d) => SimpleDialog(
        title: const Text('Показ фото и видео'),
        children: [
          for (final (k, t, sub) in const [
            ('on', 'Сразу во всех чатах', ''),
            ('private', 'Только в закрытых чатах', 'В открытых группах — по нажатию'),
            ('off', 'Только по нажатию', 'Ничего не загружается само'),
          ])
            RadioListTile<String>(
              value: k,
              groupValue: MediaPolicy.previews,
              title: Text(t),
              subtitle: sub.isEmpty ? null : Text(sub),
              onChanged: (x) => Navigator.pop(d, x),
            ),
        ],
      ),
    );
    if (v == null) return;
    try {
      await MediaPolicy.set(previews: v);
    } catch (_) {}
    if (mounted) setState(() {});
  }

  Future<void> _giphyKeyDialog() async {
    final c = TextEditingController(text: _p?.getString('gif.giphyKey') ?? '');
    final r = await showDialog<String>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('Ключ GIPHY'),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('Создайте приложение на developers.giphy.com (тип «API») и вставьте его ключ. Пусто — ключ из сборки Ласточки, если он там задан.',
              style: TextStyle(fontSize: 13.5)),
          const SizedBox(height: 10),
          TextField(controller: c, autocorrect: false, enableIMEPersonalizedLearning: false, decoration: const InputDecoration(hintText: 'Ключ API')),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d), child: const Text('Отмена')),
          FilledButton(onPressed: () => Navigator.pop(d, c.text.trim()), child: const Text('Сохранить')),
        ],
      ),
    );
    c.dispose();
    if (r == null) return;
    await _p?.setString('gif.giphyKey', r);
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(r.isEmpty ? 'Ключ убран' : 'Ключ сохранён')));
  }

  void _hotkeys() {
    final mod = Platform.isMacOS ? '⌘' : 'Ctrl';
    final rows = [
      ('$mod+K', 'Найти и открыть чат'),
      ('Alt+↑ / Alt+↓', 'Предыдущий / следующий чат'),
      ('Ctrl+Tab, Ctrl+PgUp / PgDn', 'Соседний чат'),
      ('$mod+F', 'Поиск в открытом чате'),
      ('↑ в пустом поле', 'Изменить своё последнее сообщение'),
      ('Enter / Shift+Enter', 'Отправить / новая строка'),
      ('$mod+V', 'Вставить картинку или файл'),
      ('Esc', 'Отменить ответ, поиск, выделение; затем — закрыть чат'),
    ];
    showDialog<void>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('Горячие клавиши'),
        content: SizedBox(
          width: 420,
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            for (final (k, v) in rows)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 5),
                child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  SizedBox(width: 170, child: Text(k, style: const TextStyle(fontWeight: FontWeight.w600))),
                  Expanded(child: Text(v)),
                ]),
              ),
          ]),
        ),
        actions: [TextButton(onPressed: () => Navigator.pop(d), child: const Text('Закрыть'))],
      ),
    );
  }

  Future<void> _blocked() async {
    final busy = <String>{};
    await showDialog<void>(
      context: context,
      builder: (d) => StatefulBuilder(
        builder: (d, set) {
          final list = blockedUsers();
          return AlertDialog(
            title: const Text('Заблокированные'),
            content: SizedBox(
              width: 380,
              child: list.isEmpty
                  ? const Text('Никого не заблокировано. Заблокировать можно из меню сообщения.')
                  : ListView(shrinkWrap: true, children: [
                      for (final id in list)
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text(id),
                          trailing: busy.contains(id)
                              ? const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2))
                              : TextButton(
                                  onPressed: () async {
                                    set(() => busy.add(id));
                                    try {
                                      await unblockUser(id);
                                    } catch (e) {
                                      Diag.err('Разблокировка', e);
                                      if (d.mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Не удалось разблокировать — проверьте связь')));
                                    }
                                    if (d.mounted) set(() => busy.remove(id));
                                  },
                                  child: const Text('Разблокировать'),
                                ),
                        ),
                    ]),
            ),
            actions: [TextButton(onPressed: () => Navigator.pop(d), child: const Text('Готово'))],
          );
        },
      ),
    );
    if (mounted) setState(() {});
  }

  Widget _header(String t) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 18, 16, 4),
        child: Text(t, style: TextStyle(color: Theme.of(context).colorScheme.primary, fontWeight: FontWeight.w600)),
      );

  Widget _row(IconData icon, String title, {String? sub, VoidCallback? onTap, Color? color}) => ListTile(
        leading: Icon(icon, color: color ?? Theme.of(context).hintColor),
        title: Text(title, style: TextStyle(color: color)),
        subtitle: sub == null ? null : Text(sub),
        onTap: onTap,
      );

  void _toast(String s) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s)));

  Future<void> _changeName() async {
    final c = TextEditingController(text: _me?.displayName ?? '');
    final v = await showDialog<String>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('Ваше имя'),
        content: TextField(enableIMEPersonalizedLearning: false, controller: c, autofocus: true, maxLength: 64),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d), child: const Text('Отмена')),
          FilledButton(onPressed: () => Navigator.pop(d, c.text.trim()), child: const Text('Сохранить')),
        ],
      ),
    );
    if (v == null || v.isEmpty) return;
    try {
      await client.request(RequestType.PUT, '/client/v3/profile/${Uri.encodeComponent(client.userID!)}/displayname', data: {'displayname': v});
      // сервер уже обновил имя, а сохранённый профиль — ещё нет
      if (mounted) setState(() => _me = Profile(userId: client.userID!, displayName: v, avatarUrl: _me?.avatarUrl));
      unawaited(_ownProfileUpdated());
    } catch (_) {
      _toast('Не удалось сменить имя');
    }
  }

  Future<void> _changeAvatar() async {
    final x = await ImagePicker().pickImage(source: ImageSource.gallery, imageQuality: 95, maxWidth: 1024, requestFullMetadata: false);
    if (x == null) return;
    try {
      final clean = await cleanPhoto(await x.readAsBytes(), x.name);
      await client.setAvatar(MatrixFile(bytes: clean.bytes, name: clean.name));
      Uri? url;
      try {
        final r = await client.request(RequestType.GET, '/client/v3/profile/${Uri.encodeComponent(client.userID!)}');
        url = Uri.tryParse('${r['avatar_url'] ?? ''}');
      } catch (_) {}
      if (mounted) setState(() => _me = Profile(userId: client.userID!, displayName: _me?.displayName, avatarUrl: url ?? _me?.avatarUrl));
      unawaited(_ownProfileUpdated());
    } catch (_) {
      _toast('Не удалось сменить фото');
    }
  }

  /// Отчёт уходит файлом (целиком, а не скриншотом), в зашифрованном чате — зашифрованным.
  Future<void> _sendReport(String text) async {
    final rooms = await pickRooms(context, title: 'Отправить отчёт в…');
    if (rooms == null || rooms.isEmpty) return;
    final stamp = DateTime.now().toIso8601String().substring(0, 16).replaceAll(':', '-').replaceAll('T', '_');
    var ok = 0;
    for (final r in rooms) {
      try {
        ensureCanSend(r);
        await r.sendFileEvent(MatrixFile(bytes: Uint8List.fromList(utf8.encode(text)), name: 'Ласточка-отчёт-$stamp.txt', mimeType: 'text/plain'));
        ok++;
      } catch (e) {
        Diag.err('Отправка отчёта', e);
      }
    }
    _toast(ok == rooms.length ? 'Отчёт отправлен' : 'Отчёт отправлен не во все чаты — проверьте подключение');
  }

  Future<void> _diag() async {
    final text = await Diag.report();
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('Отчёт для диагностики'),
        content: SizedBox(width: 520, height: 420, child: SingleChildScrollView(child: SelectableText(text, style: const TextStyle(fontFamily: 'monospace', fontSize: 11.5)))),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d), child: const Text('Закрыть')),
          TextButton(
            onPressed: () async {
              await copySensitive(text, clearAfter: const Duration(minutes: 5));
              if (d.mounted) Navigator.pop(d);
              _toast('Отчёт скопирован — вставьте его в сообщение разработчику');
            },
            child: const Text('Скопировать'),
          ),
          FilledButton.icon(
            icon: const Icon(Icons.send_rounded, size: 18),
            onPressed: () async {
              Navigator.pop(d);
              await _sendReport(text);
            },
            label: const Text('Отправить в чат'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final name = _me?.displayName ?? client.userID?.localpart ?? '';
    final verified = !client.isUnknownSession;
    return Scaffold(
      appBar: AppBar(title: const Text('Настройки')),
      body: Center(child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 640), child: ListView(children: [
        const SizedBox(height: 16),
        Center(
          child: InkWell(
            customBorder: const CircleBorder(),
            onTap: _changeAvatar,
            child: Stack(children: [
              Avatar(mxc: _me?.avatarUrl, name: name, size: 96),
              Positioned(
                right: 0,
                bottom: 0,
                child: CircleAvatar(radius: 15, backgroundColor: Theme.of(context).colorScheme.primary, child: const Icon(Icons.photo_camera, size: 16, color: Colors.white)),
              ),
            ]),
          ),
        ),
        const SizedBox(height: 12),
        InkWell(
          onTap: _changeName,
          child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            Flexible(child: Text(name, textAlign: TextAlign.center, style: Theme.of(context).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w600))),
            const SizedBox(width: 6),
            Icon(Icons.edit_outlined, size: 18, color: Theme.of(context).hintColor),
          ]),
        ),
        Text(client.userID ?? '', textAlign: TextAlign.center, style: TextStyle(color: Theme.of(context).hintColor)),
        const SizedBox(height: 8),
        _row(verified ? Icons.verified_user_outlined : Icons.gpp_maybe_outlined, 'Это устройство',
            sub: verified ? 'Подтверждено, сообщения шифруются' : 'Не подтверждено'),
        _row(Icons.devices_outlined, 'Имя устройства', sub: client.deviceName ?? client.deviceID),
        _header('Конфиденциальность'),
        _row(Icons.lock_outline, 'Код-пароль', sub: _p?.getString('lock.hash')?.isNotEmpty == true ? 'Включён' : 'Выключен', onTap: () async {
          await Navigator.of(context).push(MaterialPageRoute(builder: (_) => const PasscodePage()));
          setState(() {});
        }),
        FutureBuilder<BackupState>(
          future: backupState(),
          builder: (_, s) => _row(
            Icons.cloud_sync_outlined,
            'Резервная копия ключей',
            sub: backupText(s.data ?? BackupState.unknown),
            color: s.data == BackupState.missing || s.data == BackupState.notConnected ? Colors.orange.shade800 : null,
            onTap: () async {
              await Navigator.of(context).push(MaterialPageRoute(builder: (_) => const BackupPage()));
              setState(() {});
            },
          ),
        ),
        _row(Icons.devices_other_outlined, 'Мои сеансы', sub: 'Где выполнен вход; завершить чужой вход', onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const SessionsPage()))),
        _switch(Icons.screenshot_monitor_outlined, 'Запретить снимки экрана',
            Platform.isIOS ? 'Скрывать переписку в переключателе приложений' : 'Переписку нельзя сфотографировать или записать с экрана', screenProtect.value, (v) async {
          await setScreenProtect(v);
          setState(() {});
        }),
        _row(Icons.image_outlined, 'Показ фото и видео',
            sub: switch (MediaPolicy.previews) { 'off' => 'Только по нажатию', 'private' => 'Сразу — в закрытых чатах, в открытых группах — по нажатию', _ => 'Сразу во всех чатах' },
            onTap: _mediaPolicy),
        _switch(Icons.face_retouching_off_outlined, 'Аватары в приглашениях', 'Показывать фото тех, кто вас приглашает (общая настройка для всех ваших приложений)', MediaPolicy.inviteAvatars, (v) async {
          await MediaPolicy.set(inviteAvatars: v);
          if (mounted) setState(() {});
        }),
        _switch(Icons.done_all_rounded, 'Отметки о прочтении', 'Собеседники видят, что вы прочитали сообщение (две галочки)', sendReadReceipts, (v) async {
          await setSendReadReceipts(v);
          if (mounted) setState(() {});
        }),
        _switch(Icons.visibility_outlined, 'Показывать, когда я в сети', '«В сети» и «был(а) 5 минут назад». Выключите — и вы тоже не увидите это у других', showOnline, (v) async {
          await setShowOnline(client, v);
          if (mounted) setState(() {});
        }),
        _switch(Icons.keyboard_outlined, '«Печатает…»', 'Собеседники видят, что вы набираете сообщение', sendTyping, (v) async {
          await setSendTyping(v);
          if (mounted) setState(() {});
        }),
        _switch(Icons.link_rounded, 'Превью ссылок', 'Заголовок и картинка сайта под сообщением. Страницу открывает ваш сервер — сайт вас не видит', linkPreviews.value, (v) async {
          await setLinkPreviews(v);
          if (mounted) setState(() {});
        }),
        _row(Icons.block, 'Заблокированные', sub: blockedUsers().isEmpty ? 'Никого' : '${blockedUsers().length}', onTap: _blocked),
        _switch(Icons.how_to_reg_outlined, 'Принимать личные чаты автоматически', 'От коллег с вашего сервера — без нажатия «Вступить»', _pref('invites.autoAccept'), (v) => _set('invites.autoAccept', v)),
        _row(Icons.data_usage, 'Хранилище', sub: 'Сколько места занято, очистка кэша', onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const StoragePage()))),
        _header('GIF'),
        _switch(Icons.gif_box_outlined, 'Поиск GIF', 'Через GIPHY: он видит запрос и адрес устройства. «Мои GIF» работают и без поиска', _pref('gif.search'), (v) => _set('gif.search', v)),
        _row(Icons.key_outlined, 'Ключ GIPHY', sub: 'Нужен для поиска; бесплатный — на developers.giphy.com', onTap: _giphyKeyDialog),
        _header('Звонки'),
        _switch(Icons.graphic_eq_rounded, 'Шумо- и эхоподавление', 'Убирает гул, стук клавиш и эхо из колонок. Выключите, если голос звучит «как из бочки»', micNoise, (v) async {
          micNoise = v;
          await _set(micNoisePref, v);
        }),
        _switch(Icons.mic_external_on_outlined, 'Автоусиление микрофона', 'Выравнивает громкость, если вас плохо слышно. Применится со следующего звонка', micGain, (v) async {
          micGain = v;
          await _set(micGainPref, v);
        }),
        _header('Оформление'),
        _row(Icons.palette_outlined, 'Оформление', sub: 'Тема, размер текста, обои чатов', onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const AppearancePage()))),
        if (Platform.isAndroid || Platform.isIOS)
          _row(Icons.add_reaction_outlined, 'Реакция двойным нажатием',
              sub: doubleTapEmoji.value.isEmpty ? 'Выключена' : 'Дважды нажмите на сообщение — ${doubleTapEmoji.value}', onTap: () async {
            final e = await pickAnyEmoji(context, offLabel: 'Выключить');
            if (e == null) return;
            await setDoubleTapEmoji(e);
            if (mounted) setState(() {});
          }),
        if (Platform.isWindows || Platform.isMacOS || Platform.isLinux)
          _row(Icons.keyboard_outlined, 'Горячие клавиши', sub: 'Ctrl+K — перейти к чату, Alt+↑/↓ — соседний чат', onTap: _hotkeys),
        _header('Уведомления'),
        _switch(Icons.notifications_outlined, 'Уведомления', 'О новых сообщениях и звонках', _pref('notify.enabled'), (v) => _set('notify.enabled', v)),
        _switch(Icons.short_text, 'Текст сообщения', 'Показывать текст в уведомлении (иначе — «Новое сообщение»)', _pref('notify.text'), (v) => _set('notify.text', v)),
        if (Platform.isAndroid) ...[
          if (!playBuild)
          _switch(Icons.sync, 'Работать в фоне', 'Сообщения и звонки приходят, даже когда Ласточка закрыта', _pref('bg.enabled'), (v) async {
            await _set('bg.enabled', v);
            v ? await startBackgroundService() : await stopBackgroundService();
          }),
          if (!_battery)
            _row(Icons.battery_alert_outlined, 'Разрешить работу без ограничений', sub: 'Иначе телефон может «усыплять» Ласточку и звонки будут опаздывать', color: Colors.orange, onTap: () async {
              await requestIgnoreBatteryOptimizations();
              await Future.delayed(const Duration(seconds: 2));
              final v = await isIgnoringBatteryOptimizations();
              if (mounted) setState(() => _battery = v);
            }),
          _row(Icons.notifications_active_outlined, 'Разрешения для уведомлений и звонков', sub: 'Если уведомления не приходят', onTap: requestNotificationPermission),
          _switch(Icons.auto_fix_high_outlined, 'Совместимая графика', 'Если после звонка экран застывает или темнеет. Включится после перезапуска Ласточки', _pref('gfx.gles', false), (v) async {
            await _set('gfx.gles', v);
            if (!mounted) return;
            ScaffoldMessenger.of(context).showSnackBar(SnackBar(
              content: const Text('Заработает после перезапуска Ласточки'),
              duration: const Duration(seconds: 8),
              action: SnackBarAction(label: 'Перезапустить', onPressed: () => const MethodChannel('lastochka/system').invokeMethod('restartApp').catchError((_) => null)),
            ));
          }),
        ],
        if (Platform.isWindows)
          _switch(Icons.power_settings_new, 'Запускать вместе с Windows', 'Ласточка запускается при входе в Windows и принимает звонки', _autostart, (v) async {
            await setAutostart(v);
            setState(() => _autostart = v);
          }),
        if (Platform.isWindows)
          _switch(Icons.open_in_new, 'Открывать окно при входе', 'При входе в Windows и подключении к удалённому рабочему столу окно открывается само. Выключено — Ласточка ждёт в трее', _openOnLogin, (v) async {
            await setOpenOnLogin(v);
            setState(() => _openOnLogin = v);
          }),
        if (isDesktopOS)
          _row(Icons.info_outline, 'Закрытие окна', sub: 'Крестик прячет Ласточку в ${Platform.isMacOS ? 'строку меню' : 'трей'} — сообщения и звонки продолжают приходить. Выйти полностью можно через меню значка.'),
        if (Platform.isIOS)
          _row(Icons.info_outline, 'Уведомления на iPhone', sub: 'Приходят, даже когда Ласточка закрыта. Через Apple текст не передаётся — в уведомлении «Новое сообщение». Входящий звонок показывается как обычный звонок телефона.'),
        _header('О программе'),
        _row(Icons.bug_report_outlined, 'Отчёт для диагностики', sub: 'Версия, устройство и ошибки — без переписки, имён и адресов', onTap: _diag),
        _row(Icons.info_outline, 'Ласточка $appVersion', sub: 'Защищённый мессенджер'),
        if (Updater.instance.supported)
          _switch(Icons.autorenew, 'Обновлять автоматически',
              Platform.isAndroid ? 'Скачивается в фоне и ставится, когда Ласточка свёрнута' : Platform.isMacOS ? 'Скачивается и проверяется само — останется перетащить в «Программы»' : 'Скачивается в фоне и ставится при запуске или когда окно свёрнуто',
              _p?.getBool('update.auto') ?? true, (v) async {
            await _p?.setBool('update.auto', v);
            setState(() {});
          }),
        if (Updater.instance.supported)
          _switch(Icons.science_outlined, 'Тестовые версии', 'Получать новые версии раньше всех — до того, как их получат остальные', _p?.getBool('update.beta') ?? false, (v) async {
            await _p?.setBool('update.beta', v);
            setState(() {});
            if (v) unawaited(Updater.instance.check());
          }),
        if (Updater.instance.supported)
          _row(Icons.system_update_alt, 'Проверить обновления', sub: 'Обновления подписаны ключом разработчика и проверяются перед установкой', onTap: () async {
            final has = await Updater.instance.check();
            if (!context.mounted) return;
            if (has) {
              Navigator.of(context).popUntil((r) => r.isFirst);
            } else {
              ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('У вас последняя версия')));
            }
          }),
        if (isDesktopOS) _row(Icons.close, 'Выйти из Ласточки', sub: 'Закрыть программу полностью', onTap: quitApp),
        const Divider(),
        _row(Icons.logout, 'Выйти', color: Colors.redAccent, onTap: () => logout(context)),
      ]))),
    );
  }
}

/// Только что разблокированные: сервер уже знает, а список с сервера придёт со следующей синхронизацией.
final _unblocked = <String>{};

/// Заблокированные — без тех, кого только что разблокировали.
List<String> blockedUsers() => client.ignoredUsers.where((u) => !_unblocked.contains(u)).toList();

/// Разблокировать. Не через unignoreUser библиотеки: та после этого стирает всю историю на устройстве
/// и загружает её заново — список чатов пропадал надолго, а в окне ничего не менялось.
/// Сообщения человека снова приходят сразу; прежние появятся при прокрутке истории.
Future<void> unblockUser(String id) async {
  final rest = blockedUsers()..remove(id);
  await client.setAccountData(client.userID!, 'm.ignored_user_list', {
    'ignored_users': {for (final u in rest) u: <String, Object?>{}},
  });
  _unblocked.add(id);
}
