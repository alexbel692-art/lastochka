// Правка присланного фото: рисовать, подписать текстом, обрезать — и отправить в тот же чат ответом на
// исходное фото. Линии и надписи хранятся в долях от размеров фото, поэтому в отправленной картинке
// они там же, где на экране, при любом его размере; толщина и размер букв — тоже в долях.
// Обрезка только запоминает рамку: само фото не меняется, и её можно поправить или отменить.
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:flutter/material.dart';
import 'package:matrix/matrix.dart';

import '../system/media_clean.dart';
import '../system/trust.dart';
import 'autodelete.dart' show ttlExtra;
import 'video.dart' show captionContent;

/// Что добавлено на фото — по порядку, чтобы «Отменить» убирало последнее.
sealed class PhotoMark {
  final Color color;
  PhotoMark(this.color);
}

class PhotoStroke extends PhotoMark {
  final double width; // доля от меньшей стороны фото
  final List<Offset> points = []; // доли от ширины и высоты
  PhotoStroke(super.color, this.width);
}

class PhotoText extends PhotoMark {
  final String text;
  final double size; // высота букв — доля от меньшей стороны фото
  Offset center; // доли от ширины и высоты
  PhotoText(super.color, this.text, this.size, this.center);
}

const fullPhoto = Rect.fromLTWH(0, 0, 1, 1);
const minCrop = 0.1; // меньше десятой части стороны не обрезаем

/// Сдвинуть край или угол рамки ([h], [v]: -1 — левый/верхний, 1 — правый/нижний, 0 — не трогать);
/// оба нуля — двигать рамку целиком. Рамка не выходит за фото и не становится меньше [minCrop].
Rect moveCrop(Rect c, int h, int v, Offset d) {
  if (h == 0 && v == 0) {
    return c.shift(Offset(d.dx.clamp(-c.left, 1 - c.right).toDouble(), d.dy.clamp(-c.top, 1 - c.bottom).toDouble()));
  }
  return Rect.fromLTRB(
    h < 0 ? (c.left + d.dx).clamp(0.0, c.right - minCrop) : c.left,
    v < 0 ? (c.top + d.dy).clamp(0.0, c.bottom - minCrop) : c.top,
    h > 0 ? (c.right + d.dx).clamp(c.left + minCrop, 1.0) : c.right,
    v > 0 ? (c.bottom + d.dy).clamp(c.top + minCrop, 1.0) : c.bottom,
  );
}

/// Готовая картинка: фото с пометками, обрезанное по рамке.
Future<ui.Image> renderPhoto(ui.Image im, List<PhotoMark> marks, Rect crop) {
  final full = Size(im.width.toDouble(), im.height.toDouble());
  final px = Rect.fromLTRB((crop.left * full.width).roundToDouble(), (crop.top * full.height).roundToDouble(),
      (crop.right * full.width).roundToDouble(), (crop.bottom * full.height).roundToDouble());
  final rec = ui.PictureRecorder();
  final c = Canvas(rec)..translate(-px.left, -px.top);
  c.drawImage(im, Offset.zero, Paint());
  _paintMarks(c, full, marks);
  final pic = rec.endRecording();
  return pic.toImage(max(1, px.width.toInt()), max(1, px.height.toInt())).whenComplete(pic.dispose);
}

enum _Tool { draw, text, crop }

const _colors = [Color(0xFFFF3B30), Color(0xFFFFCC00), Color(0xFF34C759), Color(0xFF0A84FF), Colors.white, Colors.black];
const _widths = [0.006, 0.012, 0.024];

/// Открыть рисование на фото [bytes] из сообщения [event].
Future<void> openPhotoDraw(BuildContext context, Event event, Uint8List bytes) async {
  final codec = await ui.instantiateImageCodec(bytes);
  final image = (await codec.getNextFrame()).image;
  if (!context.mounted) return;
  await Navigator.of(context, rootNavigator: true).push(MaterialPageRoute(builder: (_) => _PhotoDraw(event: event, image: image)));
}

class _PhotoDraw extends StatefulWidget {
  final Event event;
  final ui.Image image;
  const _PhotoDraw({required this.event, required this.image});
  @override
  State<_PhotoDraw> createState() => _PhotoDrawState();
}

class _PhotoDrawState extends State<_PhotoDraw> {
  final _marks = <PhotoMark>[];
  _Tool _tool = _Tool.draw;
  Rect _crop = fullPhoto;
  PhotoText? _held; // надпись, которую двигают
  (int, int)? _grip; // какой край рамки держат
  int _version = 0;
  bool get _changed => _marks.isNotEmpty || _crop != fullPhoto;
  Color _color = _colors.first;
  double _width = _widths[1];
  bool _sending = false;

  @override
  void dispose() {
    widget.image.dispose();
    super.dispose();
  }

  Offset _norm(Offset p, Size s) => Offset((p.dx / s.width).clamp(0, 1), (p.dy / s.height).clamp(0, 1));

  Future<void> _send() async {
    if (_sending) return;
    final room = widget.event.room;
    final caption = await _askCaption();
    if (caption == null || !mounted) return;
    setState(() => _sending = true);
    try {
      ensureCanSend(room);
      final im = widget.image;
      final out = await renderPhoto(im, _marks, _crop);
      final png = (await out.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
      out.dispose();
      final clean = await cleanPhoto(png, 'Фото.png'); // JPEG, без лишних сведений, не больше 2560 точек
      ensureCanSend(room); // пока готовилась картинка, ключ собеседника мог смениться
      await room.sendFileEvent(
        MatrixImageFile(bytes: clean.bytes, name: clean.name, width: clean.width, height: clean.height),
        inReplyTo: widget.event,
        extraContent: {...captionContent(caption, clean.name), ...ttlExtra(room)},
      );
      if (mounted) Navigator.pop(context);
    } catch (e) {
      if (!mounted) return;
      setState(() => _sending = false);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e is SendBlocked ? e.message : 'Не удалось отправить')));
    }
  }

  Future<String?> _askCaption() {
    final ctl = TextEditingController();
    return showDialog<String>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('Отправить в чат?'),
        content: TextField(
          controller: ctl,
          autofocus: true,
          decoration: const InputDecoration(hintText: 'Подпись (необязательно)'),
          onSubmitted: (_) => Navigator.pop(d, ctl.text),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d), child: const Text('Отмена')),
          FilledButton(onPressed: () => Navigator.pop(d, ctl.text), child: const Text('Отправить')),
        ],
      ),
    );
  }

  double get _textSize => 0.03 + _width * 3; // те же три кружка толщины: мелкие, средние, крупные буквы

  Future<void> _addText(Offset at) async {
    final ctl = TextEditingController();
    final t = await showDialog<String>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('Надпись'),
        content: TextField(controller: ctl, autofocus: true, minLines: 1, maxLines: 4, maxLength: 200, textCapitalization: TextCapitalization.sentences),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d), child: const Text('Отмена')),
          FilledButton(onPressed: () => Navigator.pop(d, ctl.text), child: const Text('Добавить')),
        ],
      ),
    );
    if (t == null || t.trim().isEmpty || !mounted) return;
    setState(() {
      _marks.add(PhotoText(_color, t.trim(), _textSize, at));
      _version++;
    });
  }

  /// Надпись под пальцем (верхняя), с небольшим запасом вокруг.
  PhotoText? _textAt(Offset p, Size s) {
    for (final m in _marks.reversed) {
      if (m is! PhotoText) continue;
      final tp = _layout(m, s);
      final r = Rect.fromCenter(center: Offset(m.center.dx * s.width, m.center.dy * s.height), width: tp.width, height: tp.height);
      tp.dispose();
      if (r.inflate(12).contains(p)) return m;
    }
    return null;
  }

  void _start(Offset p, Size s) {
    switch (_tool) {
      case _Tool.draw:
        _marks.add(PhotoStroke(_color, _width)..points.add(_norm(p, s)));
      case _Tool.text:
        _held = _textAt(p, s);
      case _Tool.crop:
        final r = Rect.fromLTRB(_crop.left * s.width, _crop.top * s.height, _crop.right * s.width, _crop.bottom * s.height);
        int side(double x, double a, double b) => (x - a).abs() <= 28 && (x - a).abs() <= (x - b).abs() ? -1 : (x - b).abs() <= 28 ? 1 : 0;
        _grip = r.inflate(28).contains(p) ? (side(p.dx, r.left, r.right), side(p.dy, r.top, r.bottom)) : null;
    }
    setState(() => _version++);
  }

  void _move(Offset p, Offset delta, Size s) {
    final d = Offset(delta.dx / s.width, delta.dy / s.height);
    switch (_tool) {
      case _Tool.draw:
        final m = _marks.lastOrNull;
        if (m is PhotoStroke) m.points.add(_norm(p, s));
      case _Tool.text:
        final h = _held;
        if (h == null) return;
        h.center = Offset((h.center.dx + d.dx).clamp(0.0, 1.0), (h.center.dy + d.dy).clamp(0.0, 1.0));
      case _Tool.crop:
        final g = _grip;
        if (g == null) return;
        _crop = moveCrop(_crop, g.$1, g.$2, d);
    }
    setState(() => _version++);
  }

  Widget _toolButton(_Tool t, IconData icon, String label) => TextButton.icon(
        style: TextButton.styleFrom(
          foregroundColor: _tool == t ? Colors.white : Colors.white60,
          backgroundColor: _tool == t ? Colors.white24 : Colors.transparent,
        ),
        onPressed: () => setState(() => _tool = t),
        icon: Icon(icon, size: 20),
        label: Text(label),
      );

  @override
  Widget build(BuildContext context) {
    final im = widget.image;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: const Text('Правка фото'),
        actions: [
          IconButton(
            tooltip: _tool == _Tool.crop ? 'Вернуть фото целиком' : 'Отменить последнее',
            icon: const Icon(Icons.undo_rounded),
            onPressed: _tool == _Tool.crop
                ? (_crop == fullPhoto ? null : () => setState(() => _crop = fullPhoto))
                : (_marks.isEmpty ? null : () => setState(() {
                      _marks.removeLast();
                      _version++;
                    })),
          ),
          IconButton(
            tooltip: 'Убрать всё',
            icon: const Icon(Icons.delete_sweep_outlined),
            onPressed: !_changed ? null : () => setState(() {
                  _marks.clear();
                  _crop = fullPhoto;
                  _version++;
                }),
          ),
          const SizedBox(width: 4),
        ],
      ),
      body: SafeArea(
        child: Column(children: [
          Expanded(
            child: Padding(
              // запас по краям — чтобы за рамку обрезки у самого края экрана можно было взяться
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Center(
                child: AspectRatio(
                  aspectRatio: im.width / im.height,
                  child: LayoutBuilder(builder: (_, box) {
                    final size = box.biggest;
                    return GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      dragStartBehavior: DragStartBehavior.down,
                      onTapUp: _tool == _Tool.text ? (d) => _addText(_norm(d.localPosition, size)) : null,
                      onPanStart: (d) => _start(d.localPosition, size),
                      onPanUpdate: (d) => _move(d.localPosition, d.delta, size),
                      onPanEnd: (_) {
                        _held = null;
                        _grip = null;
                      },
                      child: CustomPaint(size: size, painter: _Painter(im, _marks, _crop, _tool == _Tool.crop, _version)),
                    );
                  }),
                ),
              ),
            ),
          ),
          Wrap(spacing: 4, alignment: WrapAlignment.center, children: [
            _toolButton(_Tool.draw, Icons.edit_rounded, 'Рисовать'),
            _toolButton(_Tool.text, Icons.title_rounded, 'Текст'),
            _toolButton(_Tool.crop, Icons.crop_rounded, 'Обрезать'),
          ]),
          SizedBox(
            height: 56,
            child: _tool == _Tool.crop
                ? const Center(child: Text('Потяните за края или углы рамки', style: TextStyle(color: Colors.white70)))
                : Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: Row(children: [
                      for (final c in _colors)
                        GestureDetector(
                          onTap: () => setState(() => _color = c),
                          child: Container(
                            margin: const EdgeInsets.only(right: 8),
                            width: 28,
                            height: 28,
                            decoration: BoxDecoration(
                              color: c,
                              shape: BoxShape.circle,
                              border: Border.all(color: c == _color ? Colors.white : Colors.white24, width: c == _color ? 3 : 1),
                            ),
                          ),
                        ),
                      const Spacer(),
                      for (final w in _widths)
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          tooltip: _tool == _Tool.text ? 'Размер букв' : 'Толщина',
                          onPressed: () => setState(() => _width = w),
                          icon: Container(
                            width: 6 + w * 700,
                            height: 6 + w * 700,
                            decoration: BoxDecoration(color: w == _width ? Colors.white : Colors.white38, shape: BoxShape.circle),
                          ),
                        ),
                    ]),
                  ),
          ),
          if (_tool == _Tool.text)
            const Padding(
              padding: EdgeInsets.only(bottom: 6),
              child: Text('Нажмите на фото, чтобы добавить надпись; её можно двигать', style: TextStyle(color: Colors.white70, fontSize: 12.5)),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
            child: SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: !_changed || _sending ? null : _send,
                icon: _sending
                    ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.send_rounded),
                label: const Text('Отправить ответом на фото'),
              ),
            ),
          ),
        ]),
      ),
    );
  }
}

TextPainter _layout(PhotoText t, Size size) {
  final h = t.size * size.shortestSide;
  return TextPainter(
    text: TextSpan(
      text: t.text,
      style: TextStyle(
        fontFamily: 'Inter',
        color: t.color,
        fontSize: h,
        height: 1.2,
        fontWeight: FontWeight.w700,
        // тень — чтобы надпись читалась и на пёстром фоне
        shadows: [Shadow(color: t.color.computeLuminance() > 0.4 ? Colors.black87 : Colors.white70, blurRadius: h * 0.12)],
      ),
    ),
    textAlign: TextAlign.center,
    textDirection: TextDirection.ltr,
  )..layout(maxWidth: size.width * 0.95);
}

void _paintMarks(Canvas c, Size size, List<PhotoMark> marks) {
  final side = size.shortestSide;
  for (final s in marks) {
    if (s is PhotoText) {
      final tp = _layout(s, size);
      tp.paint(c, Offset(s.center.dx * size.width - tp.width / 2, s.center.dy * size.height - tp.height / 2));
      tp.dispose();
      continue;
    }
    if (s is! PhotoStroke) continue;
    final paint = Paint()
      ..color = s.color
      ..strokeWidth = s.width * side
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..style = PaintingStyle.stroke
      ..isAntiAlias = true;
    final pts = [for (final p in s.points) Offset(p.dx * size.width, p.dy * size.height)];
    if (pts.length == 1) {
      c.drawCircle(pts.first, paint.strokeWidth / 2, paint..style = PaintingStyle.fill);
      continue;
    }
    final path = Path()..moveTo(pts.first.dx, pts.first.dy);
    for (var i = 1; i < pts.length; i++) {
      path.lineTo(pts[i].dx, pts[i].dy);
    }
    c.drawPath(path, paint);
  }
}

class _Painter extends CustomPainter {
  final ui.Image image;
  final List<PhotoMark> marks;
  final Rect crop;
  final bool cropping;
  final int version; // меняется с каждой правкой — перерисовать
  _Painter(this.image, this.marks, this.crop, this.cropping, this.version);

  @override
  void paint(Canvas c, Size size) {
    final all = Offset.zero & size;
    c.save();
    c.clipRect(all);
    paintImage(canvas: c, rect: all, image: image, fit: BoxFit.fill, filterQuality: FilterQuality.medium);
    _paintMarks(c, size, marks);
    c.restore();
    if (!cropping && crop == fullPhoto) return;
    final r = Rect.fromLTRB(crop.left * size.width, crop.top * size.height, crop.right * size.width, crop.bottom * size.height);
    // отрезанное затемнено; вне режима обрезки — почти не видно, чтобы было ясно, что уйдёт
    c.drawPath(Path.combine(PathOperation.difference, Path()..addRect(all), Path()..addRect(r)),
        Paint()..color = Colors.black.withValues(alpha: cropping ? 0.55 : 0.88));
    if (!cropping) return;
    c.drawRect(r, Paint()
      ..color = Colors.white
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5);
    final knob = Paint()..color = Colors.white;
    for (final o in [r.topLeft, r.topRight, r.bottomLeft, r.bottomRight, r.topCenter, r.bottomCenter, r.centerLeft, r.centerRight]) {
      c.drawCircle(o, 6, knob);
    }
  }

  @override
  bool shouldRepaint(_Painter old) => old.version != version || old.crop != crop || old.cropping != cropping;
}
