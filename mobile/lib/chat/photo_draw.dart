// Рисование на присланном фото: обвести, подчеркнуть, написать от руки — и отправить в тот же чат
// ответом на исходное фото. Линии хранятся в долях от размеров фото, поэтому в отправленной картинке
// они там же, где их нарисовали, при любом размере экрана; толщина — тоже в долях.
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:matrix/matrix.dart';

import '../system/media_clean.dart';
import '../system/trust.dart';
import 'autodelete.dart' show ttlExtra;
import 'video.dart' show captionContent;

class _Stroke {
  final Color color;
  final double width; // доля от меньшей стороны фото
  final List<Offset> points = []; // доли от ширины и высоты
  _Stroke(this.color, this.width);
}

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
  final _strokes = <_Stroke>[];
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
      final rec = ui.PictureRecorder();
      final c = Canvas(rec);
      c.drawImage(im, Offset.zero, Paint());
      _paintStrokes(c, Size(im.width.toDouble(), im.height.toDouble()), _strokes);
      final out = await rec.endRecording().toImage(im.width, im.height);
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

  @override
  Widget build(BuildContext context) {
    final im = widget.image;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: const Text('Рисовать'),
        actions: [
          IconButton(
            tooltip: 'Отменить линию',
            icon: const Icon(Icons.undo_rounded),
            onPressed: _strokes.isEmpty ? null : () => setState(_strokes.removeLast),
          ),
          IconButton(
            tooltip: 'Стереть всё',
            icon: const Icon(Icons.delete_sweep_outlined),
            onPressed: _strokes.isEmpty ? null : () => setState(_strokes.clear),
          ),
          const SizedBox(width: 4),
        ],
      ),
      body: SafeArea(
        child: Column(children: [
          Expanded(
            child: Center(
              child: AspectRatio(
                aspectRatio: im.width / im.height,
                child: LayoutBuilder(builder: (_, box) {
                  final size = box.biggest;
                  return GestureDetector(
                    onPanStart: (d) => setState(() => _strokes.add(_Stroke(_color, _width)..points.add(_norm(d.localPosition, size)))),
                    onPanUpdate: (d) => setState(() => _strokes.last.points.add(_norm(d.localPosition, size))),
                    child: CustomPaint(
                      size: size,
                      painter: _Painter(im, _strokes, _strokes.fold(0, (n, s) => n + s.points.length)),
                    ),
                  );
                }),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
            child: Row(children: [
              for (final c in _colors)
                GestureDetector(
                  onTap: () => setState(() => _color = c),
                  child: Container(
                    margin: const EdgeInsets.only(right: 8),
                    width: 30,
                    height: 30,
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
                  tooltip: 'Толщина',
                  onPressed: () => setState(() => _width = w),
                  icon: Container(
                    width: 6 + w * 700,
                    height: 6 + w * 700,
                    decoration: BoxDecoration(color: w == _width ? Colors.white : Colors.white38, shape: BoxShape.circle),
                  ),
                ),
            ]),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
            child: SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: _strokes.isEmpty || _sending ? null : _send,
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

void _paintStrokes(Canvas c, Size size, List<_Stroke> strokes) {
  final side = size.shortestSide;
  for (final s in strokes) {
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
  final List<_Stroke> strokes;
  final int version; // число точек: меняется — перерисовать
  _Painter(this.image, this.strokes, this.version);

  @override
  void paint(Canvas c, Size size) {
    paintImage(canvas: c, rect: Offset.zero & size, image: image, fit: BoxFit.fill, filterQuality: FilterQuality.medium);
    _paintStrokes(c, size, strokes);
  }

  @override
  bool shouldRepaint(_Painter old) => old.version != version || old.strokes.length != strokes.length;
}
