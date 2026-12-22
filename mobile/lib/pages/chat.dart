import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' show PointerDeviceKind;

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:pasteboard/pasteboard.dart';
import 'package:flutter/gestures.dart' show kPrimaryButton;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:intl/intl.dart';
import 'package:matrix/matrix.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart' show getDownloadsDirectory;

import 'package:photo_manager/photo_manager.dart' show AssetEntity, AssetType, ThumbnailSize;

import '../widgets/wallpaper.dart';
import '../chat/save_media.dart';
import '../system/image_guard.dart';
import '../system/media_policy.dart';
import '../calls/voip.dart';
import '../chat/album.dart';
import '../chat/media_viewer.dart';
import '../chat/outbox.dart';
import '../chat/autodelete.dart';
import '../chat/gallery.dart';
import '../chat/drafts.dart';
import '../chat/emoji_only.dart';
import '../chat/gifs.dart';
import '../system/perf.dart' show remoteSession;
import '../chat/presence_text.dart';
import '../chat/reminders.dart';
import '../chat/formatting.dart';
import '../chat/forward.dart';
import '../chat/names.dart';
import '../chat/quick_reaction.dart';
import '../chat/receipts.dart';
import '../chat/share_in.dart';
import '../chat/polls.dart';
import '../chat/video.dart';
import '../system/attention.dart';
import '../system/clipboard.dart';
import '../system/diag.dart';
import '../system/file_safety.dart';
import '../system/media_clean.dart';
import '../chat/stickers.dart';
import '../chat/voice.dart';
import '../main.dart';
import '../system/notify.dart';
import '../system/lru.dart';
import '../system/privacy.dart';
import '../system/trust.dart';
import 'verify.dart';
import '../theme.dart';
import '../widgets/avatar.dart';
import '../widgets/bubble_shape.dart';
import '../widgets/adaptive.dart' show ScrollSheet;
import 'chats.dart';
import 'room_info.dart';
import 'thread.dart';

part 'chat_actions.dart';
part 'chat_bubble.dart';
part 'chat_compose.dart';
part 'chat_media.dart';
part 'chat_messages.dart';
part 'chat_search.dart';
part 'chat_unread.dart';
part 'chat_widgets.dart';

final bool isDesktop = Platform.isWindows || Platform.isMacOS || Platform.isLinux;
const quickReactions = ['👍', '❤️', '😂', '😮', '😢', '🙏', '🔥', '👏'];

class ChatPage extends StatefulWidget {
  final Room room;
  final bool embedded; // показан справа от списка чатов (планшет, компьютер)
  final String? jumpTo; // сразу перейти к этому сообщению (из поиска)
  final VoidCallback? onClose; // компьютер: Esc закрывает чат справа
  final SharedIn? share; // прислано из другого приложения («Поделиться»)
  const ChatPage({super.key, required this.room, this.embedded = false, this.jumpTo, this.onClose, this.share});
  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> {
  Room get room => widget.room;
  Timeline? _tl;
  final _text = TextEditingController();
  final _scroll = ScrollController();
  late final FocusNode _focus = FocusNode(onKeyEvent: _onKey);
  final Map<String, GlobalKey> _keys = {};
  StreamSubscription? _syncSub;
  Event? _replyTo, _editing;
  bool _loadingMore = false, _panel = false, _showDown = false;
  // высота области чата (без шапки и клавиатуры) — по ней размер панели эмодзи, чтобы поле ввода помещалось
  double _paneH = double.infinity;
  double _measure(BoxConstraints box) {
    _paneH = box.maxHeight;
    return box.maxWidth;
  }
  String? _flash;
  int _pinIdx = -1;
  // запись голосового
  final _rec = VoiceRecorder();
  Timer? _recTimer;
  bool get _recording => _rec.started != null;
  (File, int, List<int>)? _review; // записанное голосовое — прослушать перед отправкой
  DateTime _typingSent = DateTime(2000);
  Timer? _ttlTick, _floatHide;
  // поиск по чату
  bool _searching = false;
  final _searchCtl = TextEditingController();
  List<String> _hits = [];
  int _hitIdx = 0;
  bool _searchingMore = false;
  Timer? _deepTimer; // поиск по старой истории в фоне
  // плавающая дата при прокрутке
  final _listKey = GlobalKey();
  DateTime? _floatDate;
  Offset? _tapDown; // где коснулись ленты: нажатие без сдвига закрывает клавиатуру
  bool _floatShow = false;
  List<Event> _events = const [];
  /// Фото и видео загруженной части чата — по порядку (для листания в просмотре).
  List<Event> _mediaList() => [
        for (final e in _events.reversed)
          for (final m in (_albums[e.eventId] ?? [e]))
            if (isViewableMedia(m)) m,
      ];
  int _panelTab = 0;
  bool _info = false; // компьютер: открыт ли профиль чата справа // панель снизу: 0 — эмодзи, 1 — стикеры
  final _clipKey = GlobalKey(); // скрепка — у неё на компьютере всплывает меню вложений
  Map<String, List<Event>> _albums = const {}; // альбом: id первого показанного сообщения → все снимки
  // упоминания в сообщении: имя → @id
  final Map<String, String> _mentions = {};
  List<User> _mentionHits = [];
  // выбор нескольких сообщений
  Set<String>? _sel;
  // компьютер: выделение нескольких сообщений протягиванием мыши, как в Telegram Desktop
  String? _dragFrom; // сообщение, на котором нажали кнопку мыши
  List<Event> _dragList = const [];
  String? _dragCleared; // у этого сообщения сброшено выделение текста (начали выделять сообщения целиком)
  int _dragEpoch = 0;
  final _selFocus = FocusNode(debugLabel: 'выбор сообщений');
  // непрочитанное на момент открытия чата: разделитель «Новые сообщения» и упоминания
  String _readAnchor = '';
  int _unreadAtOpen = 0, _mentionsAtOpen = 0;
  String? _dividerBefore; // разделитель показывается над этим сообщением
  bool _unreadDone = false;
  List<String> _mentionIds = []; // непрочитанные упоминания меня, от старых к новым
  bool _sendOriginal = false; // фото «в оригинале» — выбрано в окне перед отправкой
  CachedPresence? _presence; // личный чат: собеседник в сети / был(а) …
  StreamSubscription? _presenceSub;
  Timer? _presenceTick;

  @override
  void initState() {
    super.initState();
    // запомнить, что было непрочитано, до того как чат отметится прочитанным
    _readAnchor = room.fullyRead;
    _unreadAtOpen = room.notificationCount;
    _mentionsAtOpen = room.highlightCount;
    openRoomId = room.id;
    clearRoomNotification(room.id);
    attended.addListener(_onVisible);
    Trust.instance.changed.addListener(_onTrust);
    Trust.instance.senderChecks.addListener(_onTrust);
    Reminders.instance.changed.addListener(_onTrust);
    _init();
    // исчезающие сообщения: раз в секунду обновляем таймеры и скрываем истёкшие
    // раз в секунду обновляются только таймеры 🔥, а весь чат — лишь когда сообщение исчезло
    _ttlTick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted || !_events.any((e) => expiryOf(e) > 0)) return;
      ttlTick.value++;
      if (_events.any(isExpired)) setState(() {});
    });
    _scroll.addListener(() {
      _updateFloatDate();
      if (_scroll.position.pixels > _scroll.position.maxScrollExtent - 600) _more();
      final down = _scroll.position.pixels > 400;
      if (down != _showDown) setState(() => _showDown = down);
    });
    final draft = Drafts.instance.of(room.id);
    if (draft != null) _text.text = draft;
    // текст и ссылка из «Поделиться» — в поле ввода, к уже набранному
    final shared = widget.share?.text ?? '';
    if (shared.isNotEmpty) {
      _text.text = _text.text.trim().isEmpty ? shared : '${_text.text}\n$shared';
      Drafts.instance.set(room.id, _text.text);
    }
    _watchPresence();
    _text.addListener(_onText);
    _syncSub = client.onSync.stream.where((s) => s.rooms?.join?.containsKey(room.id) == true).listen((_) {
      if (mounted) setState(() {});
    });
  }

  Future<void> _init() async {
    final tl = await room.getTimeline(onUpdate: () {
      if (mounted) setState(() {});
      _markRead();
    });
    if (!mounted) return tl.cancelSubscriptions();
    setState(() => _tl = tl);
    openTimelines.add(tl);
    if (tl.events.length < 30) await _more();
    await _findUnread(tl);
    _markRead();
    if (widget.share?.files.isNotEmpty == true) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _sendShared(widget.share!));
    }
    final j = widget.jumpTo;
    if (j != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _jumpTo(j));
    } else if (_dividerBefore != null) {
      // открыть на первом непрочитанном, как в Telegram
      final d = _dividerBefore!;
      WidgetsBinding.instance.addPostFrameCallback((_) => _jumpTo(d, align: 0.92, flash: false, quiet: true));
    }
  }

  void _onTrust() {
    if (mounted) setState(() {});
  }

  void _onVisible() {
    if (!attended.value) return;
    _markRead();
    clearRoomNotification(room.id);
  }

  Future<void> _more() async {
    final tl = _tl;
    if (tl == null || _loadingMore || !tl.canRequestHistory) return;
    _loadingMore = true;
    try {
      await tl.requestHistory();
    } catch (_) {}
    _loadingMore = false;
  }

  // отмечаем прочитанным, только когда чат на экране и человек рядом (attention.dart)
  void _markRead() {
    if (!checkAttention()) return;
    final last = _tl?.events.firstOrNull;
    if (last == null || room.notificationCount == 0 && room.fullyRead == last.eventId) return;
    // без отметок о прочтении для собеседников — только личная (видна лишь своим устройствам)
    room.setReadMarker(last.eventId, mRead: last.eventId, public: sendReadReceipts).catchError((_) {});
  }

  void _onText() {
    if (_editing == null) Drafts.instance.set(room.id, _text.text);
    _updateMentionHits();
    setState(() {});
    if (_text.text.isNotEmpty && DateTime.now().difference(_typingSent).inSeconds > 4) {
      _typingSent = DateTime.now();
      // «печатает…» тоже раздаёт ключ шифрования участникам — при смене ключа собеседника не шлём
      if (sendTyping && !Trust.instance.sendBlocked(room)) room.setTyping(true, timeout: 6000).catchError((_) {});
    }
  }

  // На компьютере Enter отправляет, Shift+Enter — новая строка
  KeyEventResult _onKey(FocusNode node, KeyEvent e) {
    if (!isDesktop || e is! KeyDownEvent) return KeyEventResult.ignored;
    final mod = HardwareKeyboard.instance.isControlPressed || HardwareKeyboard.instance.isMetaPressed;
    // Ctrl+V: картинка или файлы из буфера обмена (текст вставляется как обычно)
    if (mod && e.logicalKey == LogicalKeyboardKey.keyV) {
      unawaited(_pasteFromClipboard());
      return KeyEventResult.ignored;
    }
    // ↑ в пустом поле — изменить своё последнее сообщение, как в Telegram
    if (e.logicalKey == LogicalKeyboardKey.arrowUp && _text.text.isEmpty && _editing == null) {
      final tl = _tl;
      final last = tl == null
          ? null
          : _events.where((x) => x.senderId == client.userID && !x.redacted && x.type == EventTypes.Message && x.getDisplayEvent(tl).messageType == MessageTypes.Text).firstOrNull;
      if (last != null && tl != null) {
        setState(() {
          _replyTo = null;
          _editing = last;
          _text.text = last.getDisplayEvent(tl).body;
        });
        return KeyEventResult.handled;
      }
    }
    if ((e.logicalKey == LogicalKeyboardKey.enter || e.logicalKey == LogicalKeyboardKey.numpadEnter) && !HardwareKeyboard.instance.isShiftPressed) {
      _send();
      return KeyEventResult.handled;
    }
    if (e.logicalKey == LogicalKeyboardKey.escape && (_replyTo != null || _editing != null)) {
      _cancelBar();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  void dispose() {
    if (openRoomId == room.id) openRoomId = null;
    attended.removeListener(_onVisible);
    Trust.instance.changed.removeListener(_onTrust);
    Trust.instance.senderChecks.removeListener(_onTrust);
    Reminders.instance.changed.removeListener(_onTrust);
    openTimelines.remove(_tl);
    _tl?.cancelSubscriptions();
    _syncSub?.cancel();
    _presenceSub?.cancel();
    _presenceTick?.cancel();
    _ttlTick?.cancel();
    _floatHide?.cancel();
    _recTimer?.cancel();
    _rec.dispose();
    // неотправленное записанное голосовое не оставляем на диске
    final rv = _review;
    if (rv != null) rv.$1.delete().catchError((Object _) => rv.$1);
    _focus.dispose();
    _selFocus.dispose();
    super.dispose();
  }

  /// setState для частей экрана (они в отдельных файлах).
  void _set(VoidCallback f) => setState(f);

  void _toast(String s) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s), duration: const Duration(seconds: 2)));

  // ---------- файлы на компьютере: перетаскивание и вставка ----------
  bool _dragging = false;

  // Видимые события: сообщения, стикеры, вход/выход участников, звонки.
  bool _visible(Event e) {
    if (isExpired(e)) return false; // исчезнувшее сообщение
    if (ttlChangeText(e) != null) return true;
    if (e.relationshipType == RelationshipTypes.edit) return false;
    if (e.relationshipType == RelationshipTypes.thread) return false; // ответы в ветке — в отдельном экране
    if (e.type == EventTypes.Message || e.type == EventTypes.Sticker || e.type == EventTypes.Encrypted) return true;
    if (isPollStart(e)) return true;
    if (e.type == EventTypes.CallInvite) return true;
    return memberText(e) != null;
  }

  /// «В сети» / «был(а) …» собеседника — только в личном чате и если вы сами не скрыли своё время.
  void _watchPresence() {
    final other = room.isDirectChat ? room.directChatMatrixID : null;
    if (other == null || !showOnline) return;
    client.fetchCurrentPresence(other).then((p) {
      if (mounted) setState(() => _presence = p);
    }).catchError((Object _) {});
    _presenceSub = client.onPresenceChanged.stream.where((p) => p.userid == other).listen((p) {
      if (mounted) setState(() => _presence = p);
    });
    // «5 минут назад» само становится «6 минут назад»
    _presenceTick = Timer.periodic(const Duration(minutes: 1), (_) {
      if (mounted && _presence != null) setState(() {});
    });
  }

  String _subtitle() {
    final typing = room.typingUsers.where((u) => u.id != client.userID).toList();
    if (typing.isNotEmpty) {
      return room.isDirectChat ? 'печатает…' : '${typing.map((u) => u.calcDisplayname()).take(2).join(', ')} ${typing.length > 1 ? 'печатают' : 'печатает'}…';
    }
    if (room.isDirectChat) {
      final pr = _presence;
      final seenAny = pr == null || !showOnline
          ? null
          : presenceText(online: pr.presence == PresenceType.online, currentlyActive: pr.currentlyActive, lastActive: pr.lastActiveTimestamp);
      if (!room.encrypted) return seenAny ?? 'личный чат';
      // ключ собеседника запомнен при первой встрече, но подлинность не проверена сравнением эмодзи —
      // так и пишем, чтобы не путать с подтверждённым собеседником (проверить — в профиле чата)
      final other = room.directChatMatrixID;
      final verified = other != null && Trust.instance.userVerified(other);
      final seen = seenAny;
      // время в сети — первым, пометка о неподтверждённом собеседнике остаётся
      if (seen != null) return verified ? seen : '$seen · не подтверждён';
      return verified ? 'защищённый чат · собеседник подтверждён' : 'защищённый чат · собеседник не подтверждён';
    }
    final n = room.summary.mJoinedMemberCount ?? room.getParticipants([Membership.join]).length;
    return '$n ${_plural(n, 'участник', 'участника', 'участников')}';
  }

  @override
  Widget build(BuildContext context) {
    final name = room.getLocalizedDisplayname();
    final tl = _tl;
    final (events, albums) = groupAlbums(tl?.events.where(_visible).toList() ?? const <Event>[]);
    if (events.any((e) => e.status.isError)) outboxNote(room);
    _events = events;
    _albums = albums;
    final typing = room.typingUsers.any((u) => u.id != client.userID);
    final accent = Theme.of(context).colorScheme.primary;
    // фокус экрана чата: после выделения сообщений мышью Ctrl+C / ⌘C копирует их (а не текст поля ввода)
    final page = Focus(
      focusNode: _selFocus,
      onKeyEvent: (node, ev) {
        final k = HardwareKeyboard.instance;
        if (ev is KeyDownEvent && ev.logicalKey == LogicalKeyboardKey.keyC && (k.isControlPressed || k.isMetaPressed) && _sel != null) {
          _selCopy();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: PopScope(
      canPop: _sel == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _sel != null) setState(() => _sel = null);
      },
      child: CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.keyF, control: true): () => setState(() => _searching = true),
          const SingleActivator(LogicalKeyboardKey.keyF, meta: true): () => setState(() => _searching = true),
          // выбранные сообщения: Ctrl+C / ⌘C копирует их с именами и временем
          const SingleActivator(LogicalKeyboardKey.keyC, control: true): () {
            if (_sel != null) _selCopy();
          },
          const SingleActivator(LogicalKeyboardKey.keyC, meta: true): () {
            if (_sel != null) _selCopy();
          },
          const SingleActivator(LogicalKeyboardKey.escape): () {
            if (_sel != null) return setState(() => _sel = null);
            if (_searching) return _closeSearch();
            if (_replyTo != null || _editing != null) return _cancelBar();
            if (_info) return setState(() => _info = false);
            // отменять нечего — закрыть чат, как Esc в Telegram Desktop
            widget.onClose?.call();
          },
        },
        child: Scaffold(
      appBar: _sel != null ? _selBar(context) : AppBar(
        automaticallyImplyLeading: !widget.embedded,
        titleSpacing: widget.embedded ? 16 : 0,
        title: _searching
            ? TextField(enableIMEPersonalizedLearning: false, 
                controller: _searchCtl,
                autofocus: true,
                textInputAction: TextInputAction.search,
                onChanged: _runSearch,
                onSubmitted: (_) => _hitStep(1),
                decoration: const InputDecoration(hintText: 'Поиск в чате', filled: false, border: InputBorder.none),
              )
            : InkWell(
          onTap: () => widget.embedded ? setState(() => _info = !_info) : Navigator.of(context).push(MaterialPageRoute(builder: (_) => RoomInfoPage(room: room))),
          child: Row(children: [
          Avatar(mxc: room.avatar, name: name, size: 40),
          const SizedBox(width: 10),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Flexible(child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600))),
                if (room.isDirectChat && room.directChatMatrixID != null && Trust.instance.userVerified(room.directChatMatrixID!))
                  const Padding(padding: EdgeInsets.only(left: 4), child: Icon(Icons.verified_user, size: 16, color: Colors.green)),
                if (Trust.instance.changedIn(room).isNotEmpty)
                  const Padding(padding: EdgeInsets.only(left: 4), child: Icon(Icons.gpp_bad, size: 16, color: Colors.red)),
                if (room.pushRuleState != PushRuleState.notify)
                  Padding(padding: const EdgeInsets.only(left: 4), child: Icon(Icons.notifications_off_rounded, size: 16, color: Theme.of(context).hintColor)),
              ]),
              Text(_subtitle(), maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13, color: typing ? accent : Theme.of(context).hintColor)),
            ]),
          ),
        ])),
        actions: _searching
            ? [IconButton(tooltip: 'Закрыть поиск', icon: const Icon(Icons.close), onPressed: _closeSearch)]
            : [
          IconButton(tooltip: 'Поиск в чате', icon: const Icon(Icons.search), onPressed: () => setState(() => _searching = true)),
          if (canCall(room)) ...[
            IconButton(icon: const Icon(Icons.call_outlined), tooltip: 'Аудиозвонок', onPressed: () => startCall(context, room, video: false)),
            IconButton(icon: const Icon(Icons.videocam_outlined), tooltip: 'Видеозвонок', onPressed: () => startCall(context, room, video: true)),
          ],
        ],
      ),
      body: DropTarget(
        enable: isDesktop,
        onDragEntered: (_) => setState(() => _dragging = true),
        onDragExited: (_) => setState(() => _dragging = false),
        onDragDone: (d) {
          setState(() => _dragging = false);
          _sendPaths(d.files.map((f) => f.path).toList());
        },
        child: Stack(children: [
          LayoutBuilder(
        builder: (context, box) => _PaneWidth(
          width: _measure(box),
          child: ChatWallpaper(
            child: Column(children: [
              _pinBar(context),
              Expanded(
                // нажатие в ленту закрывает панель эмодзи/стикеров (как в Telegram), а на телефоне — и клавиатуру
                // (именно нажатие: при прокрутке клавиатура закрывается, только если тянуть вниз)
                child: Listener(
                  behavior: HitTestBehavior.translucent,
                  onPointerDown: (d) {
                    if (_panel) _set(() => _panel = false);
                    _tapDown = d.position;
                  },
                  onPointerUp: (d) {
                    final at = _tapDown;
                    _tapDown = null;
                    if (at == null || (d.position - at).distance > 12) return;
                    if (Platform.isIOS || Platform.isAndroid) FocusManager.instance.primaryFocus?.unfocus();
                  },
                  child: Stack(children: [
                  tl == null
                      ? const Center(child: CircularProgressIndicator())
                      : ListView.builder(
                          key: _listKey,
                          controller: _scroll,
                          reverse: true,
                          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
                          itemCount: events.length,
                          itemBuilder: (_, i) => _item(events, i, tl),
                        ),
                  // дата сверху при прокрутке, как в Telegram
                  if (_floatDate != null)
                    Positioned(
                      top: 0,
                      left: 0,
                      right: 0,
                      child: IgnorePointer(
                        child: AnimatedOpacity(
                          opacity: _floatShow ? 1 : 0,
                          duration: const Duration(milliseconds: 250),
                          child: _DayChip(_floatDate!),
                        ),
                      ),
                    ),
                  if (_searching) Positioned(left: 0, right: 0, bottom: 0, child: _searchBar(context)),
                  if (_mentionIds.isNotEmpty)
                    Positioned(right: 12, bottom: _showDown ? 64 : 12, child: _mentionButton(context)),
                  if (_showDown)
                    Positioned(
                      right: 12,
                      bottom: 12,
                      child: FloatingActionButton.small(
                        heroTag: null,
                        backgroundColor: Theme.of(context).scaffoldBackgroundColor,
                        foregroundColor: Theme.of(context).hintColor,
                        onPressed: _toBottom,
                        child: const Icon(Icons.keyboard_arrow_down),
                      ),
                    ),
                ]),
                ),
              ),
              // сжатие видео перед отправкой
              ValueListenableBuilder<double?>(
                valueListenable: compressProgress,
                builder: (_, v, __) => v == null
                    ? const SizedBox.shrink()
                    : Material(
                        color: Theme.of(context).scaffoldBackgroundColor,
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(14, 8, 14, 6),
                          child: Row(children: [
                            Icon(Icons.movie_filter_outlined, size: 18, color: accent),
                            const SizedBox(width: 8),
                            Text('Сжимаем видео… ${(v * 100).round()}%', style: const TextStyle(fontSize: 13.5)),
                            const SizedBox(width: 10),
                            Expanded(child: LinearProgressIndicator(value: v > 0 ? v : null, borderRadius: BorderRadius.circular(3))),
                          ]),
                        ),
                      ),
              ),
              _composer(context),
            ]),
          ),
        ),
      ),
          if (_dragging)
            Positioned.fill(
              child: IgnorePointer(
                child: Container(
                  margin: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.primary.withValues(alpha: 0.12),
                    border: Border.all(color: Theme.of(context).colorScheme.primary, width: 2),
                    borderRadius: BorderRadius.circular(16),
                  ),
                  alignment: Alignment.center,
                  child: Text('Отпустите, чтобы отправить', style: TextStyle(fontSize: 18, color: Theme.of(context).colorScheme.primary, fontWeight: FontWeight.w600)),
                ),
              ),
            ),
        ]),
      ),
    ),
    ),
    ));
    // компьютер: профиль чата — панелью справа, как в других клиентах Matrix (без нового окна)
    if (!widget.embedded || !_info) return page;
    return Row(children: [
      Expanded(child: page),
      VerticalDivider(width: 1, thickness: 1, color: Theme.of(context).dividerColor.withValues(alpha: 0.3)),
      SizedBox(
        width: 380,
        child: ClipRect(
          // свой навигатор: разделы профиля (медиа, файлы…) открываются внутри панели
          child: Navigator(
            key: ValueKey('info-${room.id}'),
            onGenerateRoute: (_) => MaterialPageRoute(builder: (_) => RoomInfoPage(room: room, onClose: () => setState(() => _info = false))),
          ),
        ),
      ),
    ]);
  }

}
