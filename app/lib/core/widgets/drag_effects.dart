import 'package:material_ui/material_ui.dart';

import '../theme/app_colors.dart';

/// 内置 ReorderableListView 的拖动浮层：拿起时放大、轻微倾斜并抬高阴影。
Widget animatedReorderProxy(
  BuildContext context,
  Widget child,
  int index,
  Animation<double> animation, {
  double radius = 16,
}) {
  final c = context.colors;
  return AnimatedBuilder(
    animation: animation,
    child: child,
    builder: (context, child) {
      final t = Curves.easeOutCubic.transform(animation.value);
      return Transform.rotate(
        angle: -0.012 * t,
        child: Transform.scale(
          scale: 1 + 0.045 * t,
          child: Material(
            color: Colors.transparent,
            elevation: 9 * t,
            shadowColor: c.text.withValues(alpha: 0.28),
            borderRadius: BorderRadius.circular(radius),
            child: child,
          ),
        ),
      );
    },
  );
}

/// 自定义长按拖动的浮层：拖动开始时带一个弹起放大 + 抬高阴影的动画。
class DragLiftFeedback extends StatelessWidget {
  const DragLiftFeedback({
    super.key,
    required this.child,
    this.radius = 14,
    this.scale = 1.06,
  });

  final Widget child;
  final double radius;
  final double scale;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(begin: 0, end: 1),
      duration: const Duration(milliseconds: 160),
      curve: Curves.easeOutBack,
      builder: (context, t, child) {
        return Transform.rotate(
          angle: -0.015 * t,
          child: Transform.scale(
            scale: 1 + (scale - 1) * t,
            child: Material(
              color: Colors.transparent,
              elevation: 10 * t.clamp(0.0, 1.0),
              shadowColor: c.text.withValues(alpha: 0.3),
              borderRadius: BorderRadius.circular(radius),
              child: child,
            ),
          ),
        );
      },
      child: child,
    );
  }
}

/// 自定义拖拽目标的外壳：悬停可放置时放大 + 主色描边 + 光晕；
/// 其他选项在有人拖动时轻微缩小，让当前目标更明显。
class DragTargetShell extends StatelessWidget {
  const DragTargetShell({
    super.key,
    required this.child,
    required this.hovering,
    required this.anyDragging,
    this.rejected = false,
    this.radius = 14,
    this.padding = const EdgeInsets.all(1),
    this.hoverScale = 1.04,
  });

  final Widget child;
  final bool hovering;
  final bool rejected;
  final bool anyDragging;
  final double radius;
  final EdgeInsets padding;
  final double hoverScale;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final double scale;
    if (hovering) {
      scale = hoverScale;
    } else if (anyDragging) {
      scale = 0.97;
    } else {
      scale = 1;
    }
    final borderColor = hovering
        ? c.primary
        : (rejected ? c.danger : Colors.transparent);
    final bg = hovering
        ? c.primary.withValues(alpha: 0.14)
        : (rejected ? c.danger.withValues(alpha: 0.08) : Colors.transparent);
    return AnimatedScale(
      scale: scale,
      duration: const Duration(milliseconds: 150),
      curve: Curves.easeOut,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 150),
        curve: Curves.easeOut,
        padding: padding,
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(radius),
          border: Border.all(
            color: borderColor,
            width: hovering ? 1.8 : 1,
          ),
          boxShadow: hovering
              ? [
                  BoxShadow(
                    color: c.primary.withValues(alpha: 0.25),
                    blurRadius: 12,
                    spreadRadius: 1,
                  ),
                ]
              : null,
        ),
        child: child,
      ),
    );
  }
}
