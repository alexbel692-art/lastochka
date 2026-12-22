// Пересылка сообщений в другие чаты (одного или сразу нескольких), с подписью «Переслано от …».
import 'package:flutter/material.dart';
import 'package:matrix/matrix.dart';

import '../main.dart';
import '../system/trust.dart';
import '../widgets/avatar.dart';
import 'autodelete.dart';
import 'saved.dart';

const forwardedKey = 'ru.lastochka.forwarded';

/// Имя того, от кого переслано (если сообщение пересланное) — только отображаемое имя, без адреса сервера.
/// Полный адрес показывает [forwardedAddress] (по нажатию на «Переслано от …»).
String? forwardedFrom(Event e) {
  final f = e.content[forwardedKey];
  if (f is! Map) return null;
  final from = f['from'];
  final stored = f['name'];
  final storedName = stored is String ? _clean(stored) : '';
  if (from is String && from.startsWith('@') && from.contains(':')) {
    // имя — из участников чата по адресу; если автора в этом чате нет, — то, что записал пересылающий
    final name = _clean(e.room.unsafeGetUserFromMemoryOrFallback(from).calcDisplayname());
    final local = from.localpart ?? from.substring(1, from.indexOf(':'));
    if (name.isNotEmpty && name != local && name != from) return name;
    return storedName.isNotEmpty ? storedName : local;
  }
  return storedName.isNotEmpty ? storedName : null;
}

/// Адрес автора пересланного сообщения (для подробностей по нажатию).
String? forwardedAddress(Event e) {
  final f = e.content[forwardedKey];
  final from = f is Map ? f['from'] : null;
  return from is String && from.startsWith('@') && from.contains(':') ? from : null;
}

String _clean(String s) => s
    .replaceAll(RegExp(r'[\u0000-\u001f\u007f\u200b-\u200f\u202a-\u202e\u2066-\u2069\ufeff]'), '')
    .trim()
    .characters
    .take(40)
    .toString();

bool canForward(Event e) => !e.redacted && (e.type == EventTypes.Message || e.type == EventTypes.Sticker);

Map<String, Object?> _forwardContent(Event e, Timeline? tl, Room target) {
  final d = tl == null ? e : e.getDisplayEvent(tl);
  final c = Map<String, Object?>.from(d.content)
    ..remove('m.relates_to')
    ..remove('m.new_content')
    ..remove(expiresKey);
  c['m.mentions'] = <String, Object?>{}; // пересылка никого не упоминает заново
  if (d.messageType == MessageTypes.Text || d.messageType == MessageTypes.Notice || d.messageType == MessageTypes.Emote) {
    c['body'] = d.calcUnlocalizedBody(hideReply: true);
    final f = c['formatted_body'];
    if (f is String) c['formatted_body'] = f.replaceAll(RegExp(r'<mx-reply>[\s\S]*?</mx-reply>'), '');
  }
  // уже пересланное — сохраняем исходного автора
  c[forwardedKey] = e.content[forwardedKey] is Map
      ? e.content[forwardedKey]
      : {'from': e.senderId, 'name': e.senderFromMemoryOrFallback.calcDisplayname()};
  c.addAll(ttlExtra(target));
  return c;
}

Future<void> forwardEvents(BuildContext context, List<Event> events, Timeline? tl) async {
  final list = events.where(canForward).toList()..sort((a, b) => a.originServerTs.compareTo(b.originServerTs));
  if (list.isEmpty) return;
  final targets = await showDialog<List<Room>>(context: context, builder: (_) => const _PickRooms());
  if (targets == null || targets.isEmpty) return;
  var failed = 0;
  var blocked = 0;
  for (final r in targets) {
    if (Trust.instance.sendBlocked(r)) {
      blocked++; // в чат со сменившимся ключом собеседника не пересылаем
      continue;
    }
    for (final e in list) {
      try {
        ensureCanSend(r);
        await r.sendEvent(_forwardContent(e, tl, r), type: e.type == EventTypes.Sticker ? EventTypes.Sticker : EventTypes.Message);
      } catch (_) {
        failed++;
      }
    }
  }
  if (context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(blocked > 0 ? 'В $blocked чат(а) не переслано: у собеседника сменился ключ — подтвердите его в чате' : failed > 0 ? 'Не всё переслано — проверьте подключение' : targets.length == 1 ? 'Переслано в «${targets.first.getLocalizedDisplayname()}»' : 'Переслано в ${targets.length} чата(ов)'),
    ));
  }
}

/// Выбрать чаты (например, куда отправить отчёт для диагностики).
Future<List<Room>?> pickRooms(BuildContext context, {String title = 'Переслать в…'}) =>
    showDialog<List<Room>>(context: context, builder: (_) => _PickRooms(title: title));

/// Выбрать один чат: нажатие сразу закрывает список.
Future<Room?> pickRoom(BuildContext context, {required String title}) async =>
    (await showDialog<List<Room>>(context: context, builder: (_) => _PickRooms(title: title, single: true)))?.firstOrNull;

class _PickRooms extends StatefulWidget {
  final String title;
  final bool single;
  const _PickRooms({this.title = 'Переслать в…', this.single = false});
  @override
  State<_PickRooms> createState() => _PickRoomsState();
}

class _PickRoomsState extends State<_PickRooms> {
  final _q = TextEditingController();
  final Set<String> _sel = {};

  @override
  Widget build(BuildContext context) {
    final q = _q.text.trim().toLowerCase();
    final all = client.rooms
        .where((r) => r.membership == Membership.join && r.canSendDefaultMessages)
        .where((r) => q.isEmpty || r.getLocalizedDisplayname().toLowerCase().contains(q))
        .toList();
    final rooms = [...all.where(isSaved), ...all.where((r) => !isSaved(r))];
    return AlertDialog(
      title: Text(widget.title),
      contentPadding: const EdgeInsets.fromLTRB(8, 12, 8, 0),
      content: SizedBox(
        width: 420,
        height: 460,
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: TextField(
              controller: _q,
              enableIMEPersonalizedLearning: false,
              decoration: const InputDecoration(hintText: 'Поиск', prefixIcon: Icon(Icons.search), isDense: true),
              onChanged: (_) => setState(() {}),
            ),
          ),
          const SizedBox(height: 6),
          Expanded(
            child: ListView.builder(
              itemCount: rooms.length,
              itemBuilder: (_, i) {
                final r = rooms[i];
                final name = r.getLocalizedDisplayname();
                final avatar = isSaved(r) ? const SavedAvatar(size: 40) : Avatar(mxc: r.avatar, name: name, size: 40);
                if (widget.single) {
                  return ListTile(
                    leading: avatar,
                    title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
                    onTap: () => Navigator.pop(context, [r]),
                  );
                }
                return CheckboxListTile(
                  value: _sel.contains(r.id),
                  onChanged: (v) => setState(() => v == true ? _sel.add(r.id) : _sel.remove(r.id)),
                  secondary: avatar,
                  title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
                );
              },
            ),
          ),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Отмена')),
        if (!widget.single) FilledButton(
          onPressed: _sel.isEmpty ? null : () => Navigator.pop(context, client.rooms.where((r) => _sel.contains(r.id)).toList()),
          child: Text(_sel.isEmpty ? 'Отправить' : 'Отправить (${_sel.length})'),
        ),
      ],
    );
  }
}
