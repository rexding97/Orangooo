import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../data/database/app_database.dart';
import '../../data/providers.dart';
import '../image_viewer/fullscreen_image_viewer.dart';

/// 时光页的手账元素：方格纸、胶带贴着的照片、心情贴纸、小票的锯齿边和点线。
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
    final clip = RRect.fromRectAndRadius(Offset.zero & size, const Radius.circular(20));
    canvas.save();
    canvas.clipRRect(clip);
    final paint = Paint()
      ..color = color
      ..strokeWidth = 0.6;
    for (var x = _cell; x < size.width; x += _cell) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint);
    }
    for (var y = _cell; y < size.height; y += _cell) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), paint);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_GridPainter old) => old.color != color;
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
  const _TapePainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    canvas.save();
    canvas.clipRect(rect);
    canvas.drawRect(rect, Paint()..color = color.withValues(alpha: 0.78));
    final stripe = Paint()
      ..color = Colors.white.withValues(alpha: 0.42)
      ..strokeWidth = 4;
    for (var x = -size.height; x < size.width + size.height; x += 11) {
      canvas.drawLine(Offset(x, size.height), Offset(x + size.height, 0), stripe);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_TapePainter old) => old.color != color;
}

/// 贴在纸上的照片：白边、微微歪着，第一张上面压一段胶带。点开看大图。
///
/// 1 张铺满一行；2 张并排各歪一点；3 张以上左边一张大的、右边两张小的，再多的在最后一张上写「+N」。
class TapedPhotos extends ConsumerWidget {
  const TapedPhotos({super.key, required this.images, required this.tapeColor, this.compact = false});

  final List<Attachment> images;
  final Color tapeColor;

  /// 首页图片设成「小图」时用矮一些的版式。
  final bool compact;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (images.isEmpty) return const SizedBox.shrink();
    final media = ref.watch(mediaStoreProvider);

    Widget photo(int index, double angle, {double aspect = 1, int more = 0}) {
      final a = images[index];
      return Transform.rotate(
        angle: angle,
        child: Semantics(
          button: true,
          label: '查看第${index + 1}张照片',
          child: GestureDetector(
            key: ValueKey('moment-photo-${a.id}'),
            onTap: () => openImageViewer(context, attachments: images, mediaStore: media, initialIndex: index),
            child: _Framed(
              child: AspectRatio(
                aspectRatio: aspect,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    ThumbImage(
                      file: media.thumbFile(a.thumbPath),
                      seed: a.sha256,
                      radius: 3,
                      alignment: Alignment.center,
                    ),
                    if (more > 0)
                      ColoredBox(
                        color: Colors.black.withValues(alpha: 0.42),
                        child: Center(
                          child: Text('+$more', style: const TextStyle(
                            color: Colors.white, fontSize: 20, fontWeight: FontWeight.w800,
                          )),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }

    final Widget layout;
    if (images.length == 1) {
      layout = photo(0, -0.018, aspect: compact ? 2.3 : 1.55);
    } else if (images.length == 2) {
      layout = Row(
        children: [
          Expanded(child: photo(0, -0.04, aspect: compact ? 1.5 : 1)),
          const SizedBox(width: 10),
          Expanded(child: Padding(
            padding: const EdgeInsets.only(top: 10),
            child: photo(1, 0.035, aspect: compact ? 1.5 : 1),
          )),
        ],
      );
    } else {
      layout = Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(flex: compact ? 5 : 13, child: photo(0, -0.03, aspect: compact ? 1.5 : 1)),
          const SizedBox(width: 10),
          Expanded(
            flex: compact ? 5 : 6,
            child: compact
                ? photo(1, 0.03, aspect: 1.5, more: images.length - 2)
                : Column(
                    children: [
                      photo(1, 0.045),
                      const SizedBox(height: 8),
                      photo(2, -0.03, more: images.length - 3),
                    ],
                  ),
          ),
        ],
      );
    }
    return Stack(
      clipBehavior: Clip.none,
      alignment: Alignment.topCenter,
      children: [
        Padding(padding: const EdgeInsets.only(top: 9), child: layout),
        Positioned(top: 0, child: IgnorePointer(child: WashiTape(color: tapeColor))),
      ],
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
