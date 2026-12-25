import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:material_ui/material_ui.dart';

import '../../data/providers.dart';
import '../theme/app_colors.dart';
import '../widgets/media_revision.dart';
import '../widgets/svg_asset_cache.dart';
import 'drawn_icon.dart';
import 'icon_catalog.dart';

final Map<String, String> _themedSvgCache = {};

String _paletteKey(AppColors c) => [
      c.primary, c.stroke, c.text, c.surface, c.candy1, c.candy2, c.candy3,
      c.candy4,
    ].map((x) => x.toARGB32().toRadixString(16)).join('-');

/// 把 SVG 里的 `var(--xxx, 兜底)` 和不带兜底的 `var(--xxx)` 替换成当前主题色。
/// 未知变量用兜底值；既未知又无兜底时用主题文字色，避免 flutter_svg 画成黑块。
String applyThemeToSvg(String svg, AppColors colors) {
  final pattern =
      RegExp(r'var\(\s*(--[a-zA-Z0-9-]+)\s*(?:,\s*([^)]+?))?\s*\)');
  return svg.replaceAllMapped(pattern, (match) {
    final name = match.group(1)!;
    final fallback = match.group(2)?.trim();
    final color = colors.byVariableName(name);
    if (color != null) return colors.hexOf(color);
    return fallback ?? colors.hexOf(colors.text);
  });
}

String _themed(String asset, String raw, AppColors colors, String variant, String Function(String)? prepare) {
  // 主题切换动画中每帧颜色都不同，限制缓存大小防止无限增长。
  if (_themedSvgCache.length > 300) _themedSvgCache.clear();
  return _themedSvgCache.putIfAbsent(
    '$asset#$variant#${_paletteKey(colors)}',
    () => applyThemeToSvg(prepare == null ? raw : prepare(raw), colors),
  );
}

/// 按当前主题渲染一个 SVG 资源。已预加载（见 [SvgAssetCache.preload]）时同步绘制，
/// 第一帧就有图；否则退回异步加载。
Widget buildThemedSvgAsset(
  BuildContext context,
  String asset, {
  required double size,
  String variant = '',
  String Function(String raw)? prepare,
}) {
  final colors = AppColors.of(context);
  // [prepare] 在换主题色之前先改一遍原图（比如换掉某个变量名）；改法不同要给不同的 [variant]。
  Widget draw(String raw) => SvgPicture.string(
        _themed(asset, raw, colors, variant, prepare),
        width: size,
        height: size,
        fit: BoxFit.contain,
      );
  final raw = SvgAssetCache.get(asset);
  if (raw != null) return draw(raw);
  return FutureBuilder<String>(
    future: SvgAssetCache.load(asset),
    builder: (context, snapshot) => snapshot.hasData
        ? draw(snapshot.data!)
        : SizedBox(width: size, height: size),
  );
}

/// 分类图标。
/// - `builtin`：按 [iconRef] 取 `assets/icons/*.svg`，同步渲染（已预加载时首帧可见），
///   并把 CSS 变量替换成当前主题的 `AppColors`，切换主题会自动重绘。
/// - `custom`：[iconRef] 是 `media/icons/<sha256>.png` 相对路径，用 `Image.file`
///   加载并设置 `cacheWidth`，裁成圆形；助手画的（[DrawnIcon]）按主题上色。
class CategoryIcon extends ConsumerWidget {
  const CategoryIcon({
    super.key,
    required this.iconRef,
    this.iconType = 'builtin',
    this.size = 40,
  });

  final String iconRef;
  final String iconType;
  final double size;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (iconType == 'custom') {
      return _CustomCategoryIcon(iconRef: iconRef, size: size);
    }
    return buildThemedSvgAsset(
      context,
      resolveBuiltinIcon(iconRef).asset,
      size: size,
    );
  }
}

class _CustomCategoryIcon extends ConsumerWidget {
  const _CustomCategoryIcon({required this.iconRef, required this.size});

  final String iconRef;
  final double size;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final mediaStore = ref.watch(mediaStoreProvider);
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final requested = (size * dpr).round();
    final cacheWidth = requested < 64 ? 64 : (requested > 512 ? 512 : requested);
    final fallback = buildThemedSvgAsset(
      context,
      resolveBuiltinIcon('other').asset,
      size: size,
    );
    return ValueListenableBuilder<int>(
      valueListenable: mediaRevision,
      builder: (context, _, _) => DrawnIcon.ofFile(mediaStore.iconFile(iconRef))?.widget(AppColors.of(context), size: size) ?? ClipOval(
        child: Image.file(
          mediaStore.iconFile(iconRef),
          width: size,
          height: size,
          fit: BoxFit.cover,
          cacheWidth: cacheWidth,
          gaplessPlayback: true,
          errorBuilder: (_, _, _) => fallback,
        ),
      ),
    );
  }
}
