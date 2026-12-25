import 'dart:io';

import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';

import '../theme/app_colors.dart';
import '../theme/app_tints.dart';
import 'media_revision.dart';

/// 圆形白底图标按钮（返回、关闭、更多等）。
class CandyIconButton extends StatelessWidget {
  const CandyIconButton({
    super.key,
    required this.icon,
    this.onTap,
    this.tooltip,
    this.size = 36,
  });

  final IconData icon;
  final VoidCallback? onTap;
  final String? tooltip;
  final double size;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final button = Material(
      color: c.surface,
      shape: CircleBorder(side: BorderSide(color: c.border)),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        customBorder: const CircleBorder(),
        child: SizedBox(
          width: size,
          height: size,
          child: Icon(icon, size: size * 0.5, color: c.text),
        ),
      ),
    );
    // 视觉尺寸不变，触控区域至少 44dp（小按钮更好点）。
    final slop = size >= 44 ? 0.0 : (44 - size) / 2;
    final hitArea = slop == 0
        ? button
        : ExpandedHitArea(slop: slop, child: button);
    if (tooltip == null) return hitArea;
    return Tooltip(message: tooltip!, child: hitArea);
  }
}

/// 不改变布局大小，只把触控区域向四周扩大 [slop]。
/// 扩大区域里的点击会被当作点在子组件边缘上。
class ExpandedHitArea extends SingleChildRenderObjectWidget {
  const ExpandedHitArea({super.key, required this.slop, super.child});

  final double slop;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      RenderExpandedHitArea(slop);

  @override
  void updateRenderObject(
    BuildContext context,
    RenderExpandedHitArea renderObject,
  ) {
    renderObject.slop = slop;
  }
}

class RenderExpandedHitArea extends RenderProxyBox {
  RenderExpandedHitArea(this.slop);

  double slop;

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    final area = (Offset.zero & size).inflate(slop);
    if (!area.contains(position)) return false;
    final clamped = Offset(
      position.dx.clamp(0.0, size.width - 0.01),
      position.dy.clamp(0.0, size.height - 0.01),
    );
    final hit = hitTestChildren(result, position: clamped);
    if (hit) result.add(BoxHitTestEntry(this, position));
    return hit;
  }
}

/// 主色胶囊按钮。
class CandyPillButton extends StatelessWidget {
  const CandyPillButton({
    super.key,
    required this.label,
    this.onTap,
    this.icon,
    this.height = 32,
    this.padding = const EdgeInsets.symmetric(horizontal: 13),
    this.background,
    this.foreground,
  });

  final String label;
  final VoidCallback? onTap;
  final IconData? icon;
  final double height;
  final EdgeInsetsGeometry padding;
  final Color? background;
  final Color? foreground;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final bg = background ?? c.primary;
    final fg = foreground ?? c.onPrimary;
    return Material(
      color: bg,
      shape: const StadiumBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: SizedBox(
          height: height,
          child: Padding(
            padding: padding,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (icon != null) ...[
                  Icon(icon, size: height * 0.48, color: fg),
                  const SizedBox(width: 4),
                ],
                Text(
                  label,
                  style: TextStyle(
                    color: fg,
                    fontSize: 12,
                    fontWeight: FontWeight.w800,
                    height: 1.1,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 小标签胶囊。
class CandyTag extends StatelessWidget {
  const CandyTag(this.text, {super.key, this.background, this.foreground});

  final String text;
  final Color? background;
  final Color? foreground;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
      decoration: BoxDecoration(
        color: background ?? c.surface2,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w700,
          color: foreground ?? c.text,
          height: 1.2,
        ),
      ),
    );
  }
}

/// 成员小头像：圆形糖果色 + 名字首字。
class MiniAvatar extends StatelessWidget {
  const MiniAvatar({
    super.key,
    required this.name,
    required this.slot,
    this.size = 16,
  });

  final String name;
  final int slot;
  final double size;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final char = name.isEmpty ? '?' : name.substring(0, 1);
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: c.memberBg(slot),
        shape: BoxShape.circle,
      ),
      child: Text(
        char,
        style: TextStyle(
          fontSize: size * 0.52,
          fontWeight: FontWeight.w800,
          color: c.memberFg(slot),
          height: 1,
        ),
      ),
    );
  }
}

/// 可爱的自定义开关（用于“跟随系统深色模式”）。
class CandySwitch extends StatelessWidget {
  const CandySwitch({
    super.key,
    required this.value,
    this.onChanged,
    this.label,
  });

  final bool value;
  final ValueChanged<bool>? onChanged;
  final String? label;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Semantics(
      label: label,
      toggled: value,
      button: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onChanged == null ? null : () => onChanged!(!value),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          width: 44,
          height: 26,
          padding: const EdgeInsets.all(2),
          decoration: BoxDecoration(
            color: value ? c.primary : c.surface2,
            borderRadius: BorderRadius.circular(999),
            border: Border.all(color: value ? c.primary : c.border),
          ),
          child: AnimatedAlign(
            duration: const Duration(milliseconds: 160),
            alignment: value ? Alignment.centerRight : Alignment.centerLeft,
            child: Container(
              width: 20,
              height: 20,
              decoration: BoxDecoration(
                color: c.surface,
                shape: BoxShape.circle,
                boxShadow: [
                  BoxShadow(
                    color: c.text.withValues(alpha: 0.22),
                    blurRadius: 3,
                    offset: const Offset(0, 1),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 缩略图 / 图片展示：有文件时读文件（带 `cacheWidth`），否则画一个糖果色占位图。
///
/// 缩略图按 720px 宽、顶部裁剪生成；这里统一用 `BoxFit.cover` + 顶部对齐显示，
/// 解码宽度默认按「显示逻辑宽度 × devicePixelRatio」计算，不再写死像素。
class ThumbImage extends StatelessWidget {
  const ThumbImage({
    super.key,
    required this.file,
    required this.seed,
    this.width,
    this.height,
    this.radius = 12,
    this.cacheWidth,
    this.fit = BoxFit.cover,
    this.alignment = Alignment.topCenter,
    this.iconSize = 22,
  });

  final File? file;
  final String seed;
  final double? width;
  final double? height;
  final double radius;

  /// 解码宽度；不传时按 `显示逻辑宽度 × devicePixelRatio` 计算。
  final int? cacheWidth;
  final BoxFit fit;
  final Alignment alignment;
  final double iconSize;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: mediaRevision,
      builder: (context, _, _) => LayoutBuilder(
        builder: (context, constraints) {
          final logicalWidth =
              width ??
              (constraints.hasBoundedWidth ? constraints.maxWidth : 0.0);
          final decodeWidth = cacheWidth ?? _decodeWidth(context, logicalWidth);
          return _buildImage(context, decodeWidth);
        },
      ),
    );
  }

  int _decodeWidth(BuildContext context, double logicalWidth) {
    final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 1.0;
    final logical = logicalWidth > 0 ? logicalWidth : 360.0;
    return (logical * dpr).ceil().clamp(64, 1440);
  }

  Widget _buildImage(BuildContext context, int decodeWidth) {
    final f = file;
    final Widget child = (f != null && f.existsSync())
        ? Image.file(
            f,
            width: width,
            height: height,
            fit: fit,
            alignment: alignment,
            cacheWidth: decodeWidth,
            gaplessPlayback: true,
            frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
              if (wasSynchronouslyLoaded) return child;
              if (frame == null) {
                return _Placeholder(seed: seed, iconSize: iconSize);
              }
              return child;
            },
            errorBuilder: (_, _, _) =>
                _Placeholder(seed: seed, iconSize: iconSize),
          )
        : _Placeholder(seed: seed, iconSize: iconSize);
    return ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: SizedBox(width: width, height: height, child: child),
    );
  }
}

class _Placeholder extends StatelessWidget {
  const _Placeholder({required this.seed, required this.iconSize});

  final String seed;
  final double iconSize;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final candies = [c.candy1, c.candy2, c.candy3, c.candy4];
    final code = seed.isEmpty
        ? 0
        : seed.codeUnits.fold<int>(0, (a, b) => a + b) % candies.length;
    final base = candies[code];
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color.lerp(c.surface, base, 0.35)!, base],
        ),
      ),
      child: Center(
        child: Icon(
          Icons.receipt_long_rounded,
          size: iconSize,
          color: c.surface.withValues(alpha: 0.86),
        ),
      ),
    );
  }
}

/// 统一的底部弹层外观。
Future<T?> showCandySheet<T>(
  BuildContext context, {
  required WidgetBuilder builder,
}) {
  final c = context.colors;
  return showModalBottomSheet<T>(
    context: context,
    backgroundColor: c.surface,
    isScrollControlled: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
    ),
    builder: (ctx) => SafeArea(
      top: false,
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          16,
          12,
          16,
          16 + MediaQuery.of(ctx).viewInsets.bottom,
        ),
        child: builder(ctx),
      ),
    ),
  );
}

void showAppSnack(
  BuildContext context,
  String message, {
  String? actionLabel,
  VoidCallback? onAction,
}) {
  final c = context.colors;
  final text = Text(
    message,
    style: TextStyle(
      color: c.bg,
      fontSize: 12.5,
      fontWeight: FontWeight.w700,
    ),
  );
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        backgroundColor: c.text,
        elevation: 0,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        margin: const EdgeInsets.fromLTRB(20, 0, 20, 20),
        duration: Duration(seconds: onAction == null ? 4 : 6),
        content: onAction == null
            ? text
            : GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: onAction,
                child: text,
              ),
        // 带按钮的提示默认不会自己消失，会一直盖着底部。
        persist: false,
        action: onAction == null
            ? null
            : SnackBarAction(
                label: actionLabel ?? '查看',
                textColor: c.primary,
                onPressed: onAction,
              ),
      ),
    );
}
