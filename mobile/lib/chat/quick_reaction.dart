// Реакция двойным нажатием на сообщение (телефон): какой эмодзи ставить — выбирает человек.
// На компьютере двойной щелчок выделяет слово, поэтому там реакция — из меню сообщения.
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'stickers.dart' show emojiCats, pushRecentEmoji, recentEmoji;

const _key = 'chat.doubleTapEmoji';

/// Пусто — двойное нажатие выключено.
final doubleTapEmoji = ValueNotifier<String>('❤️');

Future<void> initQuickReaction() async => doubleTapEmoji.value = (await SharedPreferences.getInstance()).getString(_key) ?? '❤️';

Future<void> setDoubleTapEmoji(String e) async {
  doubleTapEmoji.value = e;
  await (await SharedPreferences.getInstance()).setString(_key, e);
}

/// Выбрать любой эмодзи. [offLabel] — кнопка «без эмодзи» (вернёт пустую строку). null — передумали.
Future<String?> pickAnyEmoji(BuildContext context, {String? offLabel}) async {
  final recent = await recentEmoji();
  if (!context.mounted) return null;
  final e = await showModalBottomSheet<String>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (c) => SafeArea(
      child: SizedBox(
        height: MediaQuery.sizeOf(c).height * 0.55,
        child: Column(children: [
          if (offLabel != null) TextButton(onPressed: () => Navigator.pop(c, ''), child: Text(offLabel)),
          Expanded(
            child: CustomScrollView(slivers: [
              for (final (_, title, list) in [if (recent.isNotEmpty) ('', 'Недавние', recent.join(' ')), ...emojiCats]) ...[
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(12, 10, 12, 4),
                    child: Text(title, style: TextStyle(color: Theme.of(c).hintColor, fontSize: 13)),
                  ),
                ),
                SliverGrid(
                  gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(maxCrossAxisExtent: 44),
                  delegate: SliverChildListDelegate([
                    for (final x in list.split(' ').where((x) => x.isNotEmpty))
                      InkWell(
                        borderRadius: BorderRadius.circular(8),
                        onTap: () => Navigator.pop(c, x),
                        child: Center(child: Text(x, style: const TextStyle(fontSize: 26))),
                      ),
                  ]),
                ),
              ],
            ]),
          ),
        ]),
      ),
    ),
  );
  if (e != null && e.isNotEmpty) await pushRecentEmoji(e);
  return e;
}

/// Двойное нажатие пальцем. Обычный onDoubleTap задерживал бы каждое нажатие (ссылки, кнопки) на треть
/// секунды, поэтому касания только наблюдаются и другим кнопкам не мешают.
class DoubleTapWatch extends StatefulWidget {
  final VoidCallback? onDoubleTap;
  final Widget child;
  const DoubleTapWatch({super.key, required this.onDoubleTap, required this.child});
  @override
  State<DoubleTapWatch> createState() => _DoubleTapWatchState();
}

class _DoubleTapWatchState extends State<DoubleTapWatch> {
  Offset? _down, _lastUp;
  Duration _downAt = Duration.zero, _lastUpAt = Duration.zero;

  @override
  Widget build(BuildContext context) {
    if (widget.onDoubleTap == null) return widget.child;
    return Listener(
      onPointerDown: (p) {
        _down = p.kind.name == 'touch' ? p.position : null;
        _downAt = p.timeStamp;
      },
      onPointerCancel: (_) => _down = _lastUp = null,
      onPointerUp: (p) {
        final d = _down;
        _down = null;
        // сдвинули палец или держали долго — это прокрутка, ответ смахиванием или меню, а не нажатие
        if (d == null || (p.position - d).distance > 14 || p.timeStamp - _downAt > const Duration(milliseconds: 250)) {
          _lastUp = null;
          return;
        }
        final prev = _lastUp;
        if (prev != null && (p.position - prev).distance < 40 && p.timeStamp - _lastUpAt < const Duration(milliseconds: 350)) {
          _lastUp = null;
          widget.onDoubleTap!();
          return;
        }
        _lastUp = p.position;
        _lastUpAt = p.timeStamp;
      },
      child: widget.child,
    );
  }
}
