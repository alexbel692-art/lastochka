// «Поделиться → Ласточка» из других приложений (Android, iPhone): фото, видео, файлы, ссылки и текст.
// Системная часть кладёт копии файлов в свою папку и сообщает о них сюда; человек выбирает чат, чат
// открывается, и дальше всё как при обычной отправке: окно с подписью, удаление места съёмки из фото,
// проверка ключа собеседника. Текст и ссылки попадают в поле ввода — сами не отправляются.
//
// Пока Ласточка заперта код-паролем или вход не подтверждён, присланное ждёт. Копии файлов удаляются
// после отправки или отмены, а забытые — при следующем запуске.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:matrix/matrix.dart';
import 'package:path/path.dart' as p;

import '../main.dart';
import '../system/diag.dart';
import '../system/lock.dart';
import '../system/media_clean.dart' show maxPhotoSide;
import '../system/notify.dart' show openRoom, visibility;
import 'forward.dart' show pickRoom;

const _guard = MethodChannel('lastochka/device_guard');

class SharedIn {
  final String text;
  final List<String> files;
  const SharedIn({this.text = '', this.files = const []});
  bool get isEmpty => text.trim().isEmpty && files.isEmpty;

  /// Разобрать присланное системной частью. Непонятное пропускается, а не роняет Ласточку.
  static SharedIn parse(Object? v) {
    if (v is! Map) return const SharedIn();
    final f = v['files'];
    return SharedIn(
      text: '${v['text'] ?? ''}'.trim(),
      files: [if (f is List) for (final x in f) if (x is String && x.isNotEmpty) x],
    );
  }

  Future<void> discard() async {
    for (final f in files) {
      try {
        await File(f).delete();
      } catch (_) {}
    }
  }
}

final _photoName = RegExp(r'\.(jpe?g|png|webp|heic|heif|gif)$', caseSensitive: false);
final _videoName = RegExp(r'\.(mp4|mov|m4v|3gp)$', caseSensitive: false);
bool sharedIsPhoto(String path) => _photoName.hasMatch(p.basename(path));
bool sharedIsVideo(String path) => _videoName.hasMatch(p.basename(path));

/// Фото из «Поделиться». HEIC (обычный формат iPhone) очистка от места съёмки разобрать не умеет —
/// переводим системными средствами в PNG, дальше оно уйдёт обычным JPEG.
Future<Uint8List> readSharedPhoto(String path) async {
  final bytes = await File(path).readAsBytes();
  if (!RegExp(r'\.hei[cf]$', caseSensitive: false).hasMatch(path)) return bytes;
  final buf = await ui.ImmutableBuffer.fromUint8List(bytes);
  final codec = await ui.instantiateImageCodecWithSize(buf, getTargetSize: (w, h) {
    if (w <= maxPhotoSide && h <= maxPhotoSide) return ui.TargetImageSize(width: w, height: h);
    return w >= h ? const ui.TargetImageSize(width: maxPhotoSide) : const ui.TargetImageSize(height: maxPhotoSide);
  });
  final im = (await codec.getNextFrame()).image;
  try {
    return (await im.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
  } finally {
    im.dispose();
    codec.dispose();
  }
}

final _waiting = <SharedIn>[];
bool _showing = false;

/// Пришло «Поделиться» (Android — из канала lastochka/system).
void onSharedIn(Object? raw) {
  final s = SharedIn.parse(raw);
  if (s.isEmpty) return;
  _waiting.add(s);
  unawaited(_next());
}

void initShareIn() {
  if (!Platform.isAndroid && !Platform.isIOS) return;
  AppLock.instance.locked.addListener(_next);
  visibility.addListener(() {
    if (visibility.value) unawaited(_pull());
  });
  unawaited(_pull());
}

/// iPhone: забрать то, что расширение «Поделиться» положило в общую папку.
Future<void> _pull() async {
  if (Platform.isIOS) {
    try {
      final list = await _guard.invokeListMethod<String>('takeShared') ?? const [];
      for (final j in list) {
        onSharedIn(jsonDecode(j));
      }
    } catch (e) {
      Diag.err('Поделиться: получение', e);
    }
  }
  await _next();
}

Future<void> _next() async {
  if (_showing || _waiting.isEmpty) return;
  if (!client.isLogged() || AppLock.instance.locked.value || !visibility.value) return;
  if (client.isUnknownSession && client.encryption?.crossSigning.enabled == true) return;
  final ctx = navKey.currentContext;
  if (ctx == null) {
    // Ласточка ещё запускается
    Future.delayed(const Duration(milliseconds: 500), _next);
    return;
  }
  _showing = true;
  final s = _waiting.removeAt(0);
  try {
    final Room? room = await pickRoom(ctx, title: 'Отправить в…');
    if (room == null) {
      await s.discard();
    } else {
      openRoom(room, share: s);
    }
  } catch (e) {
    Diag.err('Поделиться', e);
    await s.discard();
  } finally {
    _showing = false;
  }
  if (_waiting.isNotEmpty) unawaited(_next());
}
