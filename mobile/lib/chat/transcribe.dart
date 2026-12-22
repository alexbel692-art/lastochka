// Голосовое в текст (iPhone, Mac). Распознаёт само устройство: запись никуда не отправляется, а текст
// живёт только в памяти до закрытия Ласточки. Временная расшифрованная копия сразу удаляется.
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:matrix/matrix.dart';
import 'package:path/path.dart' as p;

import '../system/diag.dart';
import '../system/privacy.dart';

final bool canTranscribe = Platform.isIOS || Platform.isMacOS;

/// Что показать под голосовым, если текста нет.
String transcribeError(String code) => switch (code) {
      'denied' => 'Разрешите «Распознавание речи» для Ласточки в настройках устройства',
      'language' => 'На этом устройстве нет распознавания русского без интернета',
      'empty' => 'Речь не распознана',
      'unsupported' => 'На этом устройстве недоступно',
      _ => 'Не получилось распознать',
    };

class Transcripts extends ChangeNotifier {
  Transcripts._();
  static final instance = Transcripts._();
  static const _ch = MethodChannel('lastochka/device_guard');

  final _text = <String, String>{};
  final _error = <String, String>{};
  final _busy = <String>{};

  String? text(String id) => _text[id];
  String? error(String id) => _error[id];
  bool busy(String id) => _busy.contains(id);

  Future<void> run(Event e) async {
    final id = e.eventId;
    if (_busy.contains(id) || _text.containsKey(id)) return;
    _busy.add(id);
    _error.remove(id);
    notifyListeners();
    File? f;
    try {
      final info = e.content.tryGetMap<String, Object?>('info');
      if (((info?['size'] as num?)?.toInt() ?? 0) > 25 * 1024 * 1024) throw Exception('слишком большой файл');
      final data = await e.downloadAndDecryptAttachment();
      f = File(p.join((await privateTemp()).path, 'text_${tempKey(id)}.${audioExt(info?['mimetype']?.toString() ?? '')}'));
      await f.writeAsBytes(data.bytes, flush: true);
      final r = await _ch.invokeMapMethod<String, String>('transcribe', {'path': f.path, 'language': 'ru-RU'});
      final t = r?['text']?.trim() ?? '';
      t.isEmpty ? _error[id] = transcribeError(r?['error'] ?? '') : _text[id] = t;
    } catch (err) {
      Diag.err('Голосовое в текст', err);
      _error[id] = transcribeError('');
    } finally {
      try {
        await f?.delete();
      } catch (_) {}
      _busy.remove(id);
      notifyListeners();
    }
  }
}

/// Расширение файла по типу звука — по нему проигрыватель и распознавание узнают формат.
String audioExt(String mime) => mime.contains('ogg')
    ? 'ogg'
    : mime.contains('webm')
        ? 'webm'
        : mime.contains('mpeg')
            ? 'mp3'
            : mime.contains('wav')
                ? 'wav'
                : 'm4a';
