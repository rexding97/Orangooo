import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../ai/photo_vision.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../data/database/app_database.dart';
import '../../data/providers.dart';
import '../image_viewer/fullscreen_image_viewer.dart';
import 'photo_sticker.dart';

/// 时光页的手账元素：方格纸、贴在纸角的照片、绕着照片排的文字、心情贴纸、小票的锯齿边和点线。
/// 只管长相，颜色全部取自当前主题，换主题和 AI 配色时跟着变。

/// 一页方格纸。内容可以稍微歪出边（贴纸、照片的角），所以不裁剪。
class PaperPage extends StatelessWidget {
  const PaperPage({super.key, required this.child, this.padding = const EdgeInsets.fromLTRB(16, 18, 16, 16)});

  final Widget child;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Stack(
      // 外面给多宽就占多宽，否则内容窄的时候上面这张纸会比垫着的那张小一截。
      fit: StackFit.passthrough,
      children: [
        // 底下垫着的另一张纸，露出一点边。
        Positioned.fill(
          child: Transform.rotate(
            angle: 0.011,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: c.c1Tint,
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: c.lineSoft),
              ),
            ),
          ),
        ),
        DecoratedBox(
          decoration: BoxDecoration(
            color: c.surface,
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: c.lineSoft),
            boxShadow: c.shadow1,
          ),
          child: CustomPaint(
            painter: _GridPainter(Color.lerp(c.surface, c.pLine, 0.42)!),
            child: Padding(padding: padding, child: child),
          ),
        ),
      ],
    );
  }
}

class _GridPainter extends CustomPainter {
  const _GridPainter(this.color);

  final Color color;
  static const _cell = 17.0;

  @override
  void paint(Canvas canvas, Size size) {
    // 画布在这次绘制结束后由框架还原，裁剪不会漏到外面。
    canvas.clipRRect(RRect.fromRectAndRadius(Offset.zero & size, const Radius.circular(20)));
    final paint = Paint()
      ..color = color
      ..strokeWidth = 0.6;
    for (var x = _cell; x < size.width; x += _cell) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint);
    }
    for (var y = _cell; y < size.height; y += _cell) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), paint);
    }
  }

  @override
  bool shouldRepaint(_GridPainter old) => old.color != color;
}

/// 贴在页角的日期：一小段写了字的胶带，歪着压在纸边上。
class DateTag extends StatelessWidget {
  const DateTag({super.key, required this.main, required this.sub, required this.color, this.angle = -0.04});

  final String main;
  final String sub;
  final Color color;
  final double angle;

  // 胶带总是浅色的，字用固定的深色，深色主题下也看得清。
  static const _ink = Color(0xFF4A3B36);

  @override
  Widget build(BuildContext context) {
    // 字调得很大时标签不能无限变高，否则会盖住纸上第一行字。
    return MediaQuery.withClampedTextScaling(
      maxScaleFactor: 1.3,
      child: Transform.rotate(
        angle: angle,
        child: CustomPaint(
          painter: _TapePainter(Color.lerp(Colors.white, color, 0.72)!, opacity: 0.94),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 5),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: [
                Text(main, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w900, color: _ink, height: 1.25)),
                const SizedBox(width: 6),
                Text(sub, style: TextStyle(
                  fontSize: 11.5, fontWeight: FontWeight.w700, color: _ink.withValues(alpha: 0.72), height: 1.25,
                )),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 一页里两条记录之间的停顿：三个小点，不画线。
class SoftBreak extends StatelessWidget {
  const SoftBreak({super.key, required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 16),
    child: Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        for (var i = 0; i < 3; i++)
          Container(
            width: 4, height: 4,
            margin: const EdgeInsets.symmetric(horizontal: 5),
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
      ],
    ),
  );
}

/// 一小段和纸胶带：半透明、带斜纹。
class WashiTape extends StatelessWidget {
  const WashiTape({super.key, required this.color, this.width = 74, this.angle = -0.07});

  final Color color;
  final double width;
  final double angle;

  @override
  Widget build(BuildContext context) {
    return Transform.rotate(
      angle: angle,
      child: SizedBox(
        width: width,
        height: 20,
        child: CustomPaint(painter: _TapePainter(color)),
      ),
    );
  }
}

class _TapePainter extends CustomPainter {
  const _TapePainter(this.color, {this.opacity = 0.78});

  final Color color;
  final double opacity;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    canvas.clipRect(rect);
    canvas.drawRect(rect, Paint()..color = color.withValues(alpha: opacity));
    final stripe = Paint()
      ..color = Colors.white.withValues(alpha: opacity > 0.9 ? 0.28 : 0.42)
      ..strokeWidth = 4;
    for (var x = -size.height; x < size.width + size.height; x += 11) {
      canvas.drawLine(Offset(x, size.height), Offset(x + size.height, 0), stripe);
    }
  }

  @override
  bool shouldRepaint(_TapePainter old) => old.color != color || old.opacity != opacity;
}

/// 贴在纸角上的一小叠照片：白边、歪着，最上面压一段胶带。点开看大图。
///
/// 不止一张时后面露出另外两张的边，右下角写着一共几张。
/// 第一张抠得出主体时换成贴纸，不要白框和胶带；大小不变，旁边的文字不用重排。
class PhotoPile extends ConsumerWidget {
  const PhotoPile({super.key, required this.images, required this.tapeColor, required this.width, this.leanRight = false});

  final List<Attachment> images;
  final Color tapeColor;
  final double width;

  /// 贴在右上角时往右歪，贴在左上角时往左歪。
  final bool leanRight;

  static const _top = 10.0;
  static const _spread = 7.0;

  /// 这一叠占多大地方，含胶带和歪出去的边。
  static Size sizeFor(double width, List<Attachment> images) {
    final first = images.first;
    final w = first.width, h = first.height;
    final aspect = w == null || h == null || w <= 0 || h <= 0 ? 1.0 : (w / h).clamp(0.8, 1.25);
    final frame = width - (images.length > 1 ? _spread : 0);
    return Size(width, _top + frame / aspect + (images.length > 1 ? _spread : 0) + 4);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final media = ref.watch(mediaStoreProvider);
    final size = sizeFor(width, images);
    final many = images.length > 1;
    final frameW = width - (many ? _spread : 0);
    final frameH = size.height - _top - (many ? _spread : 0) - 4;
    final lean = leanRight ? 1.0 : -1.0;
    final sha = images.first.sha256;
    final sticker = ref.watch(keepPhotoProvider).contains(sha) ? null : ref.watch(photoInsightProvider(sha)).value?.sticker;
    final count = Align(
      alignment: Alignment.bottomRight,
      child: Container(
        margin: const EdgeInsets.all(4),
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.5),
          borderRadius: BorderRadius.circular(999),
        ),
        child: Text('${images.length} 张', style: const TextStyle(
          color: Colors.white, fontSize: 11, fontWeight: FontWeight.w700, height: 1.2,
        )),
      ),
    );

    Widget frame(int index, {required double angle, Offset shift = Offset.zero, bool front = false}) {
      final a = images[index];
      return Positioned(
        left: (many ? _spread / 2 : 0) + shift.dx,
        top: _top + shift.dy,
        width: frameW,
        height: frameH,
        child: Transform.rotate(
          angle: angle,
          child: _Framed(
            child: Stack(
              fit: StackFit.expand,
              children: [
                ThumbImage(file: media.thumbFile(a.thumbPath), seed: a.sha256, radius: 3, alignment: Alignment.center),
                if (front && many) count,
              ],
            ),
          ),
        ),
      );
    }

    return Semantics(
      button: true,
      label: '查看照片，共${images.length}张',
      child: GestureDetector(
        key: ValueKey('moment-photo-${images.first.id}'),
        onTap: () => openImageViewer(context, attachments: images, mediaStore: media),
        child: SizedBox.fromSize(
          size: size,
          child: Stack(
            clipBehavior: Clip.none,
            children: sticker != null
                ? [
                    Positioned.fill(
                      child: Transform.rotate(angle: 0.035 * lean, child: PhotoSticker(file: sticker)),
                    ),
                    if (many) Positioned.fill(child: count),
                  ]
                : [
                    if (images.length > 2) frame(2, angle: -0.085 * lean, shift: Offset(-3 * lean, 6)),
                    if (many) frame(1, angle: 0.10 * lean, shift: Offset(4 * lean, 3)),
                    frame(0, angle: 0.035 * lean, front: true),
                    Positioned(
                      top: 0, left: 0, right: 0,
                      child: Center(child: IgnorePointer(child: WashiTape(color: tapeColor, width: width * 0.46))),
                    ),
                  ],
          ),
        ),
      ),
    );
  }
}

/// 文字绕着贴在角上的东西排：旁边放得下几行就放几行，剩下的接在下面铺满整行。
///
/// Flutter 没有现成的环绕排版，这里先量出旁边能放几行，再把正文从那一行的行尾切成两段。
class FloatAround extends StatelessWidget {
  const FloatAround({
    super.key,
    required this.float,
    required this.floatSize,
    required this.onRight,
    required this.title,
    required this.titleStyle,
    required this.body,
    required this.bodyStyle,
    this.maxLines = 8,
    this.gap = 14,
  });

  final Widget float;
  final Size floatSize;
  final bool onRight;
  final String title;
  final TextStyle titleStyle;
  final String body;
  final TextStyle bodyStyle;

  /// 正文一共最多显示几行，超出的省略。
  final int maxLines;
  final double gap;

  static const _titleGap = 6.0;

  /// 正文在 [width] 宽、[height] 高的空里放得下几行，以及这几行在第几个字结束。
  static (int lines, int end) fit(TextPainter laidOut, double height) {
    var lines = 0;
    var bottom = 0.0;
    for (final line in laidOut.computeLineMetrics()) {
      // 差一两个像素不算放不下，否则旁边会白白空出一行。
      if (bottom + line.height > height + 2) break;
      bottom += line.height;
      lines++;
    }
    if (lines == 0) return (0, 0);
    final end = laidOut.getLineBoundary(laidOut.getPositionForOffset(Offset(0, bottom - 1))).end;
    return (lines, end);
  }

  @override
  Widget build(BuildContext context) {
    final base = DefaultTextStyle.of(context).style;
    final scaler = MediaQuery.textScalerOf(context);
    final direction = Directionality.of(context);
    final tStyle = base.merge(titleStyle);
    final bStyle = base.merge(bodyStyle);
    return LayoutBuilder(
      builder: (context, box) {
        final side = box.maxWidth - floatSize.width - gap;
        // 字调得很大或屏幕很窄时，旁边剩不下几个字，硬挤会一行两三个字。改成照片在上、文字在下。
        if (side < scaler.scale(bStyle.fontSize ?? 15) * 7) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Align(alignment: onRight ? Alignment.centerRight : Alignment.centerLeft, child: float),
              if (title.isNotEmpty) Text(title, style: tStyle, textScaler: scaler),
              if (body.isNotEmpty)
                Text(body, style: bStyle, textScaler: scaler, maxLines: maxLines, overflow: TextOverflow.ellipsis),
            ],
          );
        }
        TextPainter measure(String text, TextStyle style) => TextPainter(
          text: TextSpan(text: text, style: style),
          textDirection: direction,
          textScaler: scaler,
        )..layout(maxWidth: side);

        var room = floatSize.height;
        if (title.isNotEmpty) {
          final painter = measure(title, tStyle);
          room -= painter.height + _titleGap;
          painter.dispose();
        }
        var beside = body;
        var below = '';
        var lines = 0;
        if (body.isNotEmpty) {
          final painter = measure(body, bStyle);
          final all = painter.computeLineMetrics().length;
          final int end;
          (lines, end) = fit(painter, room);
          painter.dispose();
          if (lines < all) {
            beside = body.substring(0, end).trimRight();
            below = body.substring(end).trimLeft();
          }
        }
        final column = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (title.isNotEmpty) Text(title, style: tStyle, textScaler: scaler),
            if (title.isNotEmpty && beside.isNotEmpty) const SizedBox(height: _titleGap),
            if (beside.isNotEmpty)
              Text(beside, style: bStyle, textScaler: scaler, maxLines: maxLines, overflow: TextOverflow.ellipsis),
          ],
        );
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: onRight
                  ? [Expanded(child: column), SizedBox(width: gap), float]
                  : [float, SizedBox(width: gap), Expanded(child: column)],
            ),
            if (below.isNotEmpty)
              Text(below, style: bStyle, textScaler: scaler,
                  maxLines: (maxLines - lines).clamp(2, maxLines), overflow: TextOverflow.ellipsis),
          ],
        );
      },
    );
  }
}

class _Framed extends StatelessWidget {
  const _Framed({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(5),
        boxShadow: [
          BoxShadow(color: c.text.withValues(alpha: 0.16), blurRadius: 9, offset: const Offset(0, 4)),
        ],
      ),
      child: Padding(padding: const EdgeInsets.all(5), child: child),
    );
  }
}

/// 心情贴纸：白边、带一点阴影，歪着贴在右上角。
class MoodSticker extends StatelessWidget {
  const MoodSticker(this.mood, {super.key});

  final String mood;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final (icon, color) = switch (mood) {
      '开心' => (Icons.sentiment_very_satisfied_rounded, c.candy1),
      '平静' => (Icons.spa_rounded, c.candy2),
      '期待' => (Icons.auto_awesome_rounded, c.primary),
      '疲惫' => (Icons.bedtime_rounded, c.candy4),
      '低落' => (Icons.water_drop_rounded, c.candy3),
      _ => (Icons.favorite_rounded, c.primary),
    };
    // 贴纸本身总是浅色的，字用固定的深色，深色主题下也看得清。
    final ink = Color.lerp(const Color(0xFF4A3B36), color, 0.30)!;
    return Transform.rotate(
      angle: 0.11,
      child: Container(
        padding: const EdgeInsets.all(3),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(18),
          boxShadow: [
            BoxShadow(color: c.text.withValues(alpha: 0.18), blurRadius: 6, offset: const Offset(0, 3)),
          ],
        ),
        child: Container(
          padding: const EdgeInsets.fromLTRB(8, 5, 10, 5),
          decoration: BoxDecoration(
            color: Color.lerp(Colors.white, color, 0.42),
            borderRadius: BorderRadius.circular(15),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 17, color: ink),
              const SizedBox(width: 4),
              Text(mood, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800, color: ink, height: 1.1)),
            ],
          ),
        ),
      ),
    );
  }
}

/// 小票纸：上边平、下边是撕下来的锯齿。
class ReceiptPaper extends StatelessWidget {
  const ReceiptPaper({super.key, required this.child, required this.color, this.elevation = 1});

  final Widget child;
  final Color color;
  final double elevation;

  @override
  Widget build(BuildContext context) {
    return PhysicalShape(
      clipper: const _ZigzagClipper(),
      color: color,
      elevation: elevation,
      shadowColor: context.colors.text.withValues(alpha: 0.30),
      child: Padding(padding: const EdgeInsets.fromLTRB(14, 12, 14, 17), child: child),
    );
  }
}

class _ZigzagClipper extends CustomClipper<Path> {
  const _ZigzagClipper();

  static const _tooth = 9.0;
  static const _depth = 5.0;

  @override
  Path getClip(Size size) {
    final count = math.max(1, (size.width / _tooth).round());
    final step = size.width / count;
    final path = Path()
      ..moveTo(0, 6)
      ..quadraticBezierTo(0, 0, 6, 0)
      ..lineTo(size.width - 6, 0)
      ..quadraticBezierTo(size.width, 0, size.width, 6)
      ..lineTo(size.width, size.height - _depth);
    for (var i = count; i > 0; i--) {
      path
        ..lineTo((i - 0.5) * step, size.height)
        ..lineTo((i - 1) * step, size.height - _depth);
    }
    return path..close();
  }

  @override
  bool shouldReclip(_ZigzagClipper oldClipper) => false;
}

/// 小票上名称和金额之间的那排点。
class DotLeader extends StatelessWidget {
  const DotLeader({super.key, required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) => SizedBox(height: 14, child: CustomPaint(painter: _DotPainter(color)));
}

class _DotPainter extends CustomPainter {
  const _DotPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = color;
    for (var x = 5.0; x < size.width - 3; x += 6) {
      canvas.drawCircle(Offset(x, size.height - 4), 0.9, paint);
    }
  }

  @override
  bool shouldRepaint(_DotPainter old) => old.color != color;
}

/// 一页里两条记录之间的虚线。
class DashedRule extends StatelessWidget {
  const DashedRule({super.key, required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) =>
      SizedBox(height: 1, width: double.infinity, child: CustomPaint(painter: _DashPainter(color)));
}

class _DashPainter extends CustomPainter {
  const _DashPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1.2
      ..strokeCap = StrokeCap.round;
    for (var x = 0.0; x < size.width; x += 9) {
      canvas.drawLine(Offset(x, 0), Offset(math.min(x + 4, size.width), 0), paint);
    }
  }

  @override
  bool shouldRepaint(_DashPainter old) => old.color != color;
}
