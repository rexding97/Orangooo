import 'package:material_ui/material_ui.dart';

import '../icons/category_icon.dart' show buildThemedSvgAsset;

/// 渲染带 `var(--xxx)` 的品牌 SVG 资源，并替换成当前主题色。
class ThemedSvg extends StatelessWidget {
  const ThemedSvg(this.asset, {super.key, required this.size});

  final String asset;
  final double size;

  @override
  Widget build(BuildContext context) =>
      buildThemedSvgAsset(context, asset, size: size);
}

/// 橙团 Logo：圆滚滚的团子抱着橙子。
class ChengtuanLogo extends StatelessWidget {
  const ChengtuanLogo({super.key, this.size = 40});

  final double size;

  @override
  Widget build(BuildContext context) =>
      ThemedSvg('assets/brand/logo_chengtuan.svg', size: size);
}

/// 主页汇总卡里的金币罐插画。
class JarIllustration extends StatelessWidget {
  const JarIllustration({super.key, this.size = 86});

  final double size;

  @override
  Widget build(BuildContext context) =>
      ThemedSvg('assets/brand/illustration_jar.svg', size: size);
}

/// 「图记」图标：扒着账单的团子，账单右上角有颗橙子。
class TujiIcon extends StatelessWidget {
  const TujiIcon({super.key, required this.size});

  final double size;

  @override
  Widget build(BuildContext context) =>
      ThemedSvg('assets/brand/tuji.svg', size: size);
}
