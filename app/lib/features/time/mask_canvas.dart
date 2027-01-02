import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';

/// 在蒙版上涂的一笔。点和粗细都按蒙版的像素算，缩放看图不影响结果。
class MaskStroke {
  MaskStroke({required this.erase, required this.width, required Offset start}) : points = [start];

  final bool erase;
  final double width;
  final List<Offset> points;
}

/// 按顺序把每一笔画到蒙版上：擦掉是抹成透明，补回是涂成白。
void paintMask(Canvas canvas, ui.Image mask, List<MaskStroke> strokes) {
  canvas.drawImage(mask, Offset.zero, Paint()..filterQuality = FilterQuality.medium);
  for (final s in strokes) {
    final paint = Paint()
      ..color = const Color(0xFFFFFFFF)
      ..blendMode = s.erase ? BlendMode.dstOut : BlendMode.srcOver
      ..strokeWidth = s.width
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..style = PaintingStyle.stroke;
    if (s.points.length == 1) {
      canvas.drawCircle(s.points.first, s.width / 2, paint..style = PaintingStyle.fill);
      continue;
    }
    final path = Path()..moveTo(s.points.first.dx, s.points.first.dy);
    for (final p in s.points.skip(1)) {
      path.lineTo(p.dx, p.dy);
    }
    canvas.drawPath(path, paint);
  }
}

Future<ui.Image> bakeMask(ui.Image mask, List<MaskStroke> strokes) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  // 擦掉只该擦蒙版，单独一层才不会受外面影响。
  canvas.saveLayer(null, Paint());
  paintMask(canvas, mask, strokes);
  canvas.restore();
  final picture = recorder.endRecording();
  try {
    return await picture.toImage(mask.width, mask.height);
  } finally {
    picture.dispose();
  }
}

/// 在照片上涂抹要保留的部分：留下的原样显示，去掉的变淡。一根手指涂，两根手指放大和移动。
class MaskCanvas extends StatefulWidget {
  const MaskCanvas({
    super.key,
    required this.photo,
    required this.mask,
    required this.strokes,
    required this.erase,
    required this.brush,
    required this.paper,
    required this.onStroke,
  });

  final ui.Image photo;
  final ui.Image mask;
  final List<MaskStroke> strokes;
  final bool erase;

  /// 笔刷在屏幕上的直径。放大以后同样的笔刷涂得更细。
  final double brush;
  final Color paper;
  final ValueChanged<MaskStroke> onStroke;

  @override
  State<MaskCanvas> createState() => _MaskCanvasState();
}

class _MaskCanvasState extends State<MaskCanvas> {
  final _view = TransformationController();
  final _fingers = <int>{};
  MaskStroke? _stroke;

  @override
  void dispose() {
    _view.dispose();
    super.dispose();
  }

  void _down(PointerDownEvent e, double scale) {
    _fingers.add(e.pointer);
    setState(() {
      // 第二根手指落下说明是要放大，第一根刚点的那下不算。
      _stroke = _fingers.length > 1
          ? null
          : MaskStroke(
              erase: widget.erase,
              width: widget.brush / _view.value.getMaxScaleOnAxis() * scale,
              start: e.localPosition * scale,
            );
    });
  }

  void _move(PointerMoveEvent e, double scale) {
    final stroke = _stroke;
    if (stroke == null || _fingers.length != 1) return;
    setState(() => stroke.points.add(e.localPosition * scale));
  }

  void _up(PointerEvent e, {required bool keep}) {
    _fingers.remove(e.pointer);
    final stroke = _stroke;
    if (stroke == null) return;
    setState(() => _stroke = null);
    if (keep) widget.onStroke(stroke);
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final photo = Size(widget.photo.width.toDouble(), widget.photo.height.toDouble());
      final shown = applyBoxFit(BoxFit.contain, photo, box.biggest).destination;
      final scale = widget.mask.width / shown.width;
      return ClipRect(
        child: InteractiveViewer(
          transformationController: _view,
          panEnabled: false,
          maxScale: 8,
          child: Center(
            child: SizedBox.fromSize(
              size: shown,
              child: Listener(
                  key: const ValueKey('mask-canvas'),
                  behavior: HitTestBehavior.opaque,
                  onPointerDown: (e) => _down(e, scale),
                  onPointerMove: (e) => _move(e, scale),
                  onPointerUp: (e) => _up(e, keep: true),
                  onPointerCancel: (e) => _up(e, keep: false),
                  child: RepaintBoundary(
                    child: CustomPaint(
                      size: shown,
                      painter: _MaskPainter(
                        photo: widget.photo,
                        mask: widget.mask,
                        strokes: [...widget.strokes, ?_stroke],
                        paper: widget.paper,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
      );
    },
  );
}

class _MaskPainter extends CustomPainter {
  _MaskPainter({required this.photo, required this.mask, required this.strokes, required this.paper});

  final ui.Image photo;
  final ui.Image mask;
  final List<MaskStroke> strokes;
  final Color paper;

  @override
  void paint(Canvas canvas, Size size) {
    final all = Offset.zero & size;
    final from = Rect.fromLTWH(0, 0, photo.width.toDouble(), photo.height.toDouble());
    final smooth = Paint()..filterQuality = FilterQuality.medium;
    canvas
      ..drawImageRect(photo, from, all, smooth)
      ..drawRect(all, Paint()..color = paper.withValues(alpha: 0.78))
      ..saveLayer(all, Paint())
      ..drawImageRect(photo, from, all, smooth)
      ..saveLayer(all, Paint()..blendMode = BlendMode.dstIn)
      ..scale(size.width / mask.width, size.height / mask.height);
    paintMask(canvas, mask, strokes);
    canvas
      ..restore()
      ..restore();
  }

  @override
  bool shouldRepaint(_MaskPainter old) => true;
}

/// 裁剪框：拖四角和四边改大小，拖中间移动。[ratio] 是画面上的宽高比，null 是随意。
class CropFrame extends StatefulWidget {
  const CropFrame({super.key, required this.crop, required this.ratio, required this.onChanged});

  /// 按整张图的比例算。
  final Rect crop;
  final double? ratio;
  final ValueChanged<Rect> onChanged;

  /// 图上最大的、居中的这个比例的框。
  static Rect largest(double? ratio, Size image) {
    if (ratio == null) return const Rect.fromLTWH(0, 0, 1, 1);
    final r = ratio / (image.width / image.height);
    final w = math.min(1.0, r), h = math.min(1.0, 1 / r);
    return Rect.fromLTWH((1 - w) / 2, (1 - h) / 2, w, h);
  }

  @override
  State<CropFrame> createState() => _CropFrameState();
}

class _CropFrameState extends State<CropFrame> {
  static const _least = 48.0;

  // 抓住的是哪边：-1 左或上，1 右或下，0 不是边。都是 0 就是在移动整个框。
  int _dx = 0, _dy = 0;
  Rect _from = Rect.zero;
  Offset _start = Offset.zero;

  void _grab(Offset at, Size size) {
    final box = _scaled(size);
    const reach = 28.0;
    int side(double v, double low, double high) {
      final a = (v - low).abs(), b = (v - high).abs();
      return math.min(a, b) > reach ? 0 : (a < b ? -1 : 1);
    }

    _dx = side(at.dx, box.left, box.right);
    _dy = side(at.dy, box.top, box.bottom);
    _from = box;
    _start = at;
  }

  Rect _scaled(Size s) => Rect.fromLTRB(
    widget.crop.left * s.width, widget.crop.top * s.height, widget.crop.right * s.width, widget.crop.bottom * s.height);

  void _drag(Offset at, Size s) {
    final d = at - _start;
    Rect r;
    if (_dx == 0 && _dy == 0) {
      r = _from.shift(Offset(
        d.dx.clamp(-_from.left, s.width - _from.right),
        d.dy.clamp(-_from.top, s.height - _from.bottom),
      ));
    } else {
      final minW = math.min(_least, _from.width), minH = math.min(_least, _from.height);
      var left = _from.left, top = _from.top, right = _from.right, bottom = _from.bottom;
      if (_dx < 0) left = (left + d.dx).clamp(0, right - minW);
      if (_dx > 0) right = (right + d.dx).clamp(left + minW, s.width);
      if (_dy < 0) top = (top + d.dy).clamp(0, bottom - minH);
      if (_dy > 0) bottom = (bottom + d.dy).clamp(top + minH, s.height);
      final ratio = widget.ratio;
      if (ratio != null) {
        // 没拖的那一边（或对角）钉住不动，另一个方向跟着算，超出图外就一起缩。
        final x0 = _dx < 0 ? right : left, y0 = _dy < 0 ? bottom : top;
        final roomW = _dx < 0 ? x0 : s.width - x0, roomH = _dy < 0 ? y0 : s.height - y0;
        var w = _dx == 0 ? (bottom - top) * ratio : right - left;
        w = math.min(w, math.min(roomW, roomH * ratio));
        final h = w / ratio;
        left = _dx < 0 ? x0 - w : x0;
        top = _dy < 0 ? y0 - h : y0;
        right = left + w;
        bottom = top + h;
      }
      r = Rect.fromLTRB(left, top, right, bottom);
    }
    widget.onChanged(Rect.fromLTRB(r.left / s.width, r.top / s.height, r.right / s.width, r.bottom / s.height));
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) => GestureDetector(
      key: const ValueKey('crop-frame'),
      behavior: HitTestBehavior.opaque,
      dragStartBehavior: DragStartBehavior.down,
      onPanStart: (d) => _grab(d.localPosition, box.biggest),
      onPanUpdate: (d) => _drag(d.localPosition, box.biggest),
      child: CustomPaint(size: box.biggest, painter: _CropPainter(widget.crop)),
    ),
  );
}

class _CropPainter extends CustomPainter {
  _CropPainter(this.crop);

  final Rect crop;

  @override
  void paint(Canvas canvas, Size size) {
    final r = Rect.fromLTRB(
      crop.left * size.width, crop.top * size.height, crop.right * size.width, crop.bottom * size.height);
    canvas.drawPath(
      Path()..fillType = PathFillType.evenOdd..addRect(Offset.zero & size)..addRect(r),
      Paint()..color = const Color(0x99000000),
    );
    final thin = Paint()..color = const Color(0x88FFFFFF)..strokeWidth = 1;
    for (final i in [1, 2]) {
      final x = r.left + r.width * i / 3, y = r.top + r.height * i / 3;
      canvas
        ..drawLine(Offset(x, r.top), Offset(x, r.bottom), thin)
        ..drawLine(Offset(r.left, y), Offset(r.right, y), thin);
    }
    final line = Paint()..color = const Color(0xFFFFFFFF)..strokeWidth = 1.5..style = PaintingStyle.stroke;
    canvas.drawRect(r, line);
    line.strokeWidth = 4;
    const arm = 18.0;
    for (final (corner, sx, sy) in [(r.topLeft, 1, 1), (r.topRight, -1, 1), (r.bottomLeft, 1, -1), (r.bottomRight, -1, -1)]) {
      canvas.drawPath(
        Path()
          ..moveTo(corner.dx + arm * sx, corner.dy)
          ..lineTo(corner.dx, corner.dy)
          ..lineTo(corner.dx, corner.dy + arm * sy),
        line,
      );
    }
  }

  @override
  bool shouldRepaint(_CropPainter old) => old.crop != crop;
}
