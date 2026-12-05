// Клиент Matrix: шифрование vodozemac (Rust) и база данных, зашифрованная SQLCipher
// (одна и та же на Android, iPhone, Windows и macOS).
// Ключ базы хранится в защищённом хранилище системы: Android Keystore, iOS/macOS Keychain,
// Windows — шифрование учётной записи (DPAPI).
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_vodozemac/flutter_vodozemac.dart' as vod;
import 'package:matrix/encryption/utils/key_verification.dart';
import 'package:matrix/matrix.dart';
// CachedStreamController модуль Matrix не экспортирует, а заменить поток событий звонков нужно его же классом
// ignore: implementation_imports
import 'package:matrix/src/utils/cached_stream_controller.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'system/device_guard.dart';
import 'system/pinning.dart';

const _secure = FlutterSecureStorage(
  // на macOS без платной подписи Apple «новая» связка ключей недоступна — используем обычную
  mOptions: MacOsOptions(usesDataProtectionKeychain: false),
  // iPhone: ключ базы — только на этом устройстве (не попадает в резервные копии iCloud/компьютера
  // и не переезжает на новый телефон) и доступен после первой разблокировки (звонок при погасшем экране)
  iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock_this_device),
);
const _dbKeyName = 'lastochka.db_key';
// iPhone: ключ «только на этом устройстве» хранится под новым именем — прежний (попадавший в копии)
// удаляется лишь после того, как новый записан и прочитан обратно
const _dbKeyNameIos = 'lastochka.db_key.device';
String get _keyName => Platform.isIOS ? _dbKeyNameIos : _dbKeyName;

/// iPhone: перенести ключ базы из прежней записи связки ключей в запись «только на этом устройстве».
Future<String?> _migrateIosKey() async {
  final old = await _secure.read(key: _dbKeyName);
  if (old == null || old.isEmpty) return null;
  await _secure.write(key: _dbKeyNameIos, value: old);
  if (await _secure.read(key: _dbKeyNameIos) != old) {
    Logs().w('[Ласточка] ключ базы не перенесён в хранилище «только на этом устройстве» — попробуем при следующем запуске');
    return old;
  }
  await _secure.delete(key: _dbKeyName);
  return old;
}
const clientName = 'lastochka';

/// Секрет устройства (ключ базы) — из него выводится ключ для черновиков и отложенных сообщений.
String? deviceSecret;

Future<Directory> _dataDir() async {
  final d = Platform.isMacOS || Platform.isIOS ? await getLibraryDirectory() : await getApplicationSupportDirectory();
  return d.create(recursive: true);
}

/// Ключ базы. Если системное хранилище недоступно (редко, например macOS без подписи),
/// ключ лежит в файле в папке приложения, доступной только этому пользователю.
/// Новый ключ создаётся, только если базы ещё нет — иначе можно потерять ключи шифрования.
Future<String> _databaseKey(bool dbExists) async {
  final fallback = File(p.join((await _dataDir()).path, '.$clientName.key'));
  String? key;
  Object? readError;
  for (var i = 0; i < 3 && key == null; i++) {
    try {
      key = await _secure.read(key: _keyName);
      if (key == null && Platform.isIOS) key = await _migrateIosKey();
      readError = null;
      break;
    } catch (e) {
      readError = e;
      await Future.delayed(const Duration(milliseconds: 400));
    }
  }
  if (key == null && await fallback.exists()) {
    key = (await fallback.readAsString()).trim();
    // ключ лежал в файле (защищённое хранилище было недоступно) — переносим туда и удаляем файл
    if (key.isNotEmpty) {
      var moved = false;
      try {
        await _secure.write(key: _keyName, value: key);
        if (await _secure.read(key: _keyName) == key) {
          await fallback.delete();
          moved = true;
        }
      } catch (_) {}
      if (!moved) {
        // перенести пока не удалось — не молча: запись в отчёт, файл доступен только владельцу, попытка при каждом запуске
        Logs().w('[Ласточка] ключ базы всё ещё в файле: защищённое хранилище системы недоступно');
        if (!Platform.isWindows) {
          try {
            await Process.run('chmod', ['600', fallback.path]);
          } catch (_) {}
        }
      }
    }
  }
  if (key != null && key.isNotEmpty) return key;
  if (dbExists && readError != null) {
    throw StateError('Нет доступа к ключу базы в защищённом хранилище системы. Разрешите Ласточке доступ к связке ключей и перезапустите её.');
  }
  // база есть, а ключа к ней нет (восстановление из копии, сброс хранилища системы, прерванное «Удалить данные»):
  // открыть её уже нечем. Раньше Ласточка останавливалась на экране ошибки при каждом запуске — теперь база
  // откладывается в сторону (файл не удаляется) и Ласточка начинает заново: после входа переписка загрузится с сервера
  if (dbExists) {
    await _setAside(p.join((await _dataDir()).path, '$clientName.sqlite'), 'lost');
  }
  final rnd = Random.secure();
  key = base64Url.encode(List<int>.generate(32, (_) => rnd.nextInt(256))).replaceAll('=', '');
  // новый ключ — только в защищённое хранилище системы (Keystore / Keychain / DPAPI), открытым файлом
  // он больше не сохраняется. Старые установки с файлом ключа читаются и переносятся выше.
  Object? writeError;
  for (var i = 0; i < 3; i++) {
    try {
      await _secure.write(key: _keyName, value: key);
      if (await _secure.read(key: _keyName) == key) return key;
    } catch (e) {
      writeError = e;
    }
    await Future.delayed(const Duration(milliseconds: 500));
  }
  throw StateError('Не удалось сохранить ключ базы в защищённом хранилище системы${writeError == null ? '' : ' ($writeError)'}. '
      'Перезапустите Ласточку; если не поможет — перезагрузите устройство.');
}

/// iPhone: база, её журналы, настройки и журнал диагностики — не в резервные копии iCloud/компьютера
/// (отметка ставится и на папки, чтобы её получали и файлы, созданные позже).
Future<void> _excludeFromBackups(String dbPath) async {
  final lib = (await _dataDir()).path;
  final support = (await getApplicationSupportDirectory()).path;
  await excludeFromBackup([
    lib,
    support,
    p.join(lib, 'Preferences'),
    for (final f in [dbPath, '$dbPath-wal', '$dbPath-shm', '$dbPath-journal', '$dbPath.v2']) f,
  ]);
}

/// Отложить базу (и её служебные файлы) под другим именем: единственную копию не удаляем.
/// Если файл занят (открыт другим окном Ласточки) — понятная ошибка вместо тупика.
Future<void> _setAside(String path, String why) async {
  final backup = '$path.$why-${DateTime.now().millisecondsSinceEpoch}';
  try {
    final db = File(path);
    if (await db.exists()) await db.rename(backup);
    for (final sfx in ['-wal', '-shm', '-journal']) {
      final f = File('$path$sfx');
      if (await f.exists()) await f.rename('$backup$sfx');
    }
    final marker = File('$path.v2');
    if (await marker.exists()) await marker.delete();
  } on FileSystemException catch (e) {
    throw StateError(_busyText(e));
  }
  Logs().w('[Ласточка] прежняя база сохранена как ${p.basename(backup)}');
}

String _busyText(FileSystemException e) =>
    'Файл базы занят — похоже, Ласточка уже запущена (окно или значок в ${Platform.isMacOS ? 'строке меню' : 'трее'}). '
    'Закройте все окна Ласточки и запустите её снова. (${e.osError?.message ?? e.message})';

Future<DatabaseApi> _openDatabase() async {
  final path = p.join((await _dataDir()).path, '$clientName.sqlite');
  final cache = await Directory(p.join((await getTemporaryDirectory()).path, '${clientName}_files')).create(recursive: true);
  final factory = createDatabaseFactoryFfi();
  databaseFactory = factory;
  final dbFile = File(path);
  final cipher = await _databaseKey(await dbFile.exists());
  deviceSecret = cipher;

  Future<Database> open() async {
    final helper = SQfLiteEncryptionHelper(factory: factory, path: path, cipher: cipher);
    await helper.ensureDatabaseFileEncrypted();
    return factory.openDatabase(
      path,
      options: OpenDatabaseOptions(version: 1, onConfigure: (db) => helper.applyPragmaKey(db)),
    );
  }

  Future<DatabaseApi> init() async {
    final database = await open();
    try {
      return await MatrixSdkDatabase.init(
        clientName,
        database: database,
        maxFileSize: 10 * 1000 * 1000,
        fileStorageLocation: cache.uri,
        deleteFilesAfterDuration: Duration(days: await fileKeepDays()),
      );
    } catch (_) {
      // не открылась — закрываем файл: иначе его не переименовать и не удалить («занят другим процессом»)
      try {
        await database.close();
      } catch (_) {}
      rethrow;
    }
  }

  // отметка «база создана этой версией»: только старую базу (Android до 0.4) можно пересоздать
  final marker = File('$path.v2');
  try {
    final db = await init();
    if (!await marker.exists()) await marker.writeAsString('1');
    if (Platform.isIOS) unawaited(_excludeFromBackups(path));
    return db;
  } catch (e) {
    if (await marker.exists()) rethrow; // своя база не открылась — не удаляем, чтобы не потерять ключи
    Logs().w('[Ласточка] база от старой версии не открылась, создаём новую', e);
    // единственную копию истории и ключей не удаляем: переименовываем в резервную (её можно восстановить)
    // служебные файлы журнала — вместе с ней, иначе новая база подхватила бы чужой журнал
    if (await dbFile.exists()) await _setAside(path, 'broken');
    final db = await init();
    await marker.writeAsString('1');
    return db;
  }
}

Timer? _cacheGuard;

/// Android может сам очистить кэш приложения (мало места, «Очистить кэш» в настройках) вместе с папкой
/// загруженных файлов — тогда библиотека Matrix каждые полминуты писала ошибку «папка не найдена»,
/// а новые картинки не сохранялись. Проверяем и создаём папку заново.
void _keepFileCacheDir() {
  _cacheGuard?.cancel();
  Future<void> check() async {
    try {
      final d = Directory(p.join((await getTemporaryDirectory()).path, '${clientName}_files'));
      if (!await d.exists()) await d.create(recursive: true);
    } catch (_) {}
  }

  _cacheGuard = Timer.periodic(const Duration(seconds: 20), (_) => check());
}

/// Сколько дней хранить загруженные файлы (настройка «Хранилище»).
Future<int> fileKeepDays() async => (await SharedPreferences.getInstance()).getInt('storage.days') ?? 30;

Future<int> _sizeOf(FileSystemEntity e) async {
  try {
    if (e is File) return await e.length();
    if (e is Directory && await e.exists()) {
      var n = 0;
      await for (final f in e.list(recursive: true, followLinks: false)) {
        if (f is File) n += await f.length().catchError((_) => 0);
      }
      return n;
    }
  } catch (_) {}
  return 0;
}

/// Сколько места занимает Ласточка: база (переписка и ключи), загруженные файлы, временные файлы.
Future<({int db, int files, int temp})> storageUsage() async {
  final dir = await _dataDir();
  final path = p.join(dir.path, '$clientName.sqlite');
  var db = 0;
  for (final f in [path, '$path-wal', '$path-shm']) {
    db += await _sizeOf(File(f));
  }
  final tmp = await getTemporaryDirectory();
  final files = await _sizeOf(Directory(p.join(tmp.path, '${clientName}_files')));
  final temp = await _sizeOf(Directory(p.join(tmp.path, 'lastochka-update')));
  return (db: db, files: files, temp: temp);
}

/// Очистить загруженные файлы (картинки, видео, голосовые): при необходимости они скачаются заново.
Future<void> clearFileCache() async {
  final tmp = await getTemporaryDirectory();
  for (final d in [Directory(p.join(tmp.path, '${clientName}_files')), Directory(p.join(tmp.path, 'lastochka-update'))]) {
    try {
      if (!await d.exists()) continue;
      await for (final f in d.list()) {
        try {
          await f.delete(recursive: true);
        } catch (_) {}
      }
    } catch (_) {}
  }
}

/// Стереть всё хранилище Ласточки на устройстве: базу (с журналами), ключ базы, кэш файлов.
/// Бросает StateError с понятным текстом, если файл базы занят (Ласточка открыта в другом окне):
/// тогда ключ НЕ удаляется — иначе база осталась бы без ключа и не открывалась бы при каждом запуске.
Future<void> wipeLocalStorage() async {
  final dir = await _dataDir();
  final path = p.join(dir.path, '$clientName.sqlite');
  try {
    if (await File(path).exists()) await File(path).delete();
  } on FileSystemException catch (e) {
    throw StateError(_busyText(e));
  }
  for (final f in ['$path-wal', '$path-shm', '$path-journal', '$path.v2', p.join(dir.path, '.$clientName.key')]) {
    try {
      final file = File(f);
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }
  for (final k in [_dbKeyName, _dbKeyNameIos]) {
    try {
      await _secure.delete(key: k);
    } catch (_) {}
  }
  try {
    final cache = Directory(p.join((await getTemporaryDirectory()).path, '${clientName}_files'));
    if (await cache.exists()) await cache.delete(recursive: true);
  } catch (_) {}
  deviceSecret = null;
}

/// Вызывается сразу после того, как модуль Matrix скачал ключи устройств (до отправки сообщений).
/// Сюда подключается проверка смены ключей собеседников (Trust.checkNow).
Future<void> Function()? afterDeviceKeysUpdate;

/// Что именно отправляется: тип и msgtype исходного (ещё не зашифрованного) события.
/// type == null — неизвестно (тогда считается обычным сообщением).
typedef RoomSendInfo = ({String? type, String? msgtype});

/// Последний рубеж перед отправкой любого сообщения в чат на сервер (Trust.guardRoomSend):
/// бросает исключение, если отправлять нельзя.
Future<void> Function(String roomId, RoomSendInfo what)? beforeRoomSend;

/// Отбор устройств, которым можно отправить зашифрованное личное сообщение (ключи сеансов,
/// события проверки и т. п.) — с учётом того, ЧТО отправляется (Trust.allowedDevices).
Future<List<DeviceKeys>> Function(List<DeviceKeys> devices, String eventType, Map<String, dynamic> message)? filterKeyRecipients;

/// Клиент Ласточки. Защита при смене ключа собеседника встроена в сам клиент, а не только в экраны:
/// • после каждой загрузки ключей устройств — немедленная проверка;
/// • любое сообщение в чат (текст, файл, реакция, опрос, звонок, повтор — каким бы путём оно ни шло)
///   проходит beforeRoomSend прямо перед запросом к серверу;
/// • ключи шифрования (сообщений, звонков, ответы на запросы ключей) уходят только устройствам,
///   прошедшим filterKeyRecipients. Проверка синхронная — гонки с обновлением ключей нет.
class LastochkaClient extends Client {
  LastochkaClient(
    super.clientName, {
    required super.database,
    super.verificationMethods,
    super.httpClient,
    super.importantStateEvents,
    super.supportedLoginTypes,
    super.nativeImplementations,
    super.logLevel,
    super.shareKeysWith,
  });

  /// События звонков из синхронизации — без СВОИХ приглашений, отправленных с другого устройства.
  /// Модуль Matrix отличает свои события только по номеру устройства, а у событий в чате его нет:
  /// звонок с телефона показывался как входящий на всех ваших компьютерах. Другие клиенты такие приглашения
  /// тоже не считает входящими. Ответ, отбой и прочие свои события модуль и так пропускает.
  @override
  late final CachedStreamController<List<BasicEventWithSender>> onCallEvents = _OwnInviteFilter(this);

  /// Исходные типы отправляемых событий по номеру отправки (txnId). Модуль Matrix сначала показывает
  /// неотправленное событие (через handleSync), потом шифрует его и вызывает sendMessage уже с типом
  /// m.room.encrypted — по этой записи рубеж знает, что на самом деле уходит.
  final Map<String, RoomSendInfo> _pendingSends = {};

  @override
  Future<void> handleSync(SyncUpdate sync, {Direction? direction}) {
    final join = sync.rooms?.join;
    if (join != null) {
      for (final r in join.values) {
        for (final e in r.timeline?.events ?? const <MatrixEvent>[]) {
          final tx = e.unsigned?['transaction_id'];
          // своё неотправленное событие: у него номер события = номер отправки
          if (tx is! String || e.eventId != tx || e.senderId != userID) continue;
          final mt = e.content['msgtype'];
          _pendingSends.remove(tx);
          _pendingSends[tx] = (type: e.type, msgtype: mt is String ? mt : null);
          while (_pendingSends.length > 500) {
            _pendingSends.remove(_pendingSends.keys.first);
          }
        }
      }
    }
    return super.handleSync(sync, direction: direction);
  }

  @override
  Future<void> updateUserDeviceKeys({Set<String>? additionalUsers}) async {
    await super.updateUserDeviceKeys(additionalUsers: additionalUsers);
    try {
      await afterDeviceKeysUpdate?.call();
    } catch (e, s) {
      // проверка сама переходит в запрет при ошибке (Trust.checkFailed); здесь — только запись в журнал
      Logs().e('[Ласточка] Проверка после загрузки ключей', e, s);
    }
  }

  /// Пока защита не подключена (запуск) — ключи только своим устройствам (fail-closed).
  Future<List<DeviceKeys>> _allowed(List<DeviceKeys> devices, String eventType, Map<String, dynamic> message) async {
    final f = filterKeyRecipients;
    if (f == null) return devices.where((d) => d.userId == userID).toList();
    return f(devices, eventType, message);
  }

  @override
  Future<String> sendMessage(String roomId, String eventType, String txnId, Map<String, Object?> body) async {
    final mt = body['msgtype'];
    final RoomSendInfo what = eventType == EventTypes.Encrypted
        ? (_pendingSends[txnId] ?? (type: null, msgtype: null))
        : (type: eventType, msgtype: mt is String ? mt : null);
    final guard = beforeRoomSend;
    if (guard == null) {
      // защита ещё не подключена (идёт запуск) — в защищённые чаты не отправляем (fail-closed)
      if (getRoomById(roomId)?.encrypted ?? true) {
        throw MatrixException.fromJson({'errcode': 'M_FORBIDDEN', 'error': 'Ласточка: проверка ключей ещё не готова'});
      }
    } else {
      await beforeRoomSend?.call(roomId, what);
    }
    return super.sendMessage(roomId, eventType, txnId, body);
  }

  @override
  Future<void> sendToDeviceEncrypted(
    List<DeviceKeys> deviceKeys,
    String eventType,
    Map<String, dynamic> message, {
    String? messageId,
    bool onlyVerified = false,
  }) async {
    final allowed = await _allowed(deviceKeys, eventType, message);
    if (allowed.isEmpty) return;
    return super.sendToDeviceEncrypted(allowed, eventType, message, messageId: messageId, onlyVerified: onlyVerified);
  }

  @override
  Future<void> sendToDeviceEncryptedChunked(List<DeviceKeys> deviceKeys, String eventType, Map<String, dynamic> message) async {
    final allowed = await _allowed(deviceKeys, eventType, message);
    if (allowed.isEmpty) return;
    return super.sendToDeviceEncryptedChunked(allowed, eventType, message);
  }
}

Future<Client> createClient() async {
  await vod.init();
  final client = LastochkaClient(
    clientName,
    httpClient: CertPinning.instance.httpClient(),
    database: await _openDatabase(),
    verificationMethods: {KeyVerificationMethod.emoji, KeyVerificationMethod.numbers},
    importantStateEvents: {'im.ponies.room_emotes'},
    supportedLoginTypes: {AuthenticationTypes.password},
    // ключи сообщений получают только устройства, подтверждённые их владельцем (подписанные).
    // Вошедший по украденному паролю ключей не получит, пока не подтвердит вход: секретной фразой
    // или с другого устройства (там показывается, какое устройство просит, и предупреждение).
    // В Ласточке сброс ключей («Забыли фразу?») недоступен, пока у владельца есть активное подтверждённое
    // устройство; другие программы так не проверяют — там защита только паролем и тревогой на устройствах.
    shareKeysWith: ShareKeysWith.crossVerifiedIfEnabled,
    nativeImplementations: NativeImplementationsIsolate(compute, vodozemacInit: () => vod.init()),
    logLevel: kReleaseMode ? Level.warning : Level.info,
  );
  // «Показывать, когда я в сети» выключено — с первой же синхронизации сервер видит вас «не в сети»
  if ((await SharedPreferences.getInstance()).getBool('privacy.online') == false) client.syncPresence = PresenceType.offline;
  await client.init(waitForFirstSync: false);
  _keepFileCacheDir();
  return client;
}

/// Название устройства в списке сеансов.
String deviceLabel() {
  final os = Platform.isIOS
      ? 'iPhone'
      : Platform.isAndroid
          ? 'Android'
          : Platform.isMacOS
              ? 'Mac'
              : Platform.isWindows
                  ? 'Windows'
                  : 'Linux';
  return 'Ласточка ($os)';
}

class _OwnInviteFilter extends CachedStreamController<List<BasicEventWithSender>> {
  final Client client;
  _OwnInviteFilter(this.client);

  @override
  void add(List<BasicEventWithSender> value) {
    final me = client.userID;
    final kept = value.where((e) => !(e is Event && e.type == EventTypes.CallInvite && me != null && e.senderId == me)).toList();
    if (kept.isEmpty) return;
    super.add(kept);
  }
}
