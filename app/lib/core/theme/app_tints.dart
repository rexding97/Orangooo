import 'package:material_ui/material_ui.dart';

import 'app_colors.dart';

/// 由六套主题的 17 个基础色派生出来的 UI 色（与 design/screens.html 里的
/// color-mix 规则一一对应），保证页面里不再出现写死的颜色。
extension AppTints on AppColors {
  Color get pInk => Color.lerp(text, primary, 0.40)!;
  Color get pTint => Color.lerp(surface, primary, 0.12)!;
  Color get pTint2 => Color.lerp(surface, primary, 0.22)!;
  Color get pLine => Color.lerp(surface, primary, 0.42)!;

  Color get c1Tint => Color.lerp(surface, candy1, 0.24)!;
  Color get c2Tint => Color.lerp(surface, candy2, 0.24)!;
  Color get c3Tint => Color.lerp(surface, candy3, 0.24)!;
  Color get c4Tint => Color.lerp(surface, candy4, 0.24)!;

  Color get successInk => Color.lerp(text, success, 0.72)!;
  Color get warningInk => Color.lerp(text, warning, 0.72)!;
  Color get dangerInk => Color.lerp(text, danger, 0.72)!;
  Color get successTint => Color.lerp(surface, success, 0.14)!;
  Color get warningTint => Color.lerp(surface, warning, 0.14)!;
  Color get dangerTint => Color.lerp(surface, danger, 0.14)!;

  Color get glass => surface.withValues(alpha: 0.93);
  Color get glassStrong => surface.withValues(alpha: 0.96);
  Color get lineSoft => Color.lerp(surface, border, 0.72)!;
  Color get sheet => Color.lerp(surface, surface2, 0.60)!;

  /// 成员头像颜色：slot 0 = 主色（“我”），slot 1 = 薰衣草紫（“她”）。
  Color memberBg(int slot) => slot % 2 == 0 ? primary : candy4;
  Color memberFg(int slot) => slot % 2 == 0 ? onPrimary : stroke;

  Color tint(Color color, double amount) => Color.lerp(surface, color, amount)!;

  List<BoxShadow> get shadow1 => [
        BoxShadow(
          color: text.withValues(alpha: 0.09),
          blurRadius: 16,
          offset: const Offset(0, 6),
        ),
      ];
  List<BoxShadow> get shadow2 => [
        BoxShadow(
          color: text.withValues(alpha: 0.12),
          blurRadius: 18,
          offset: const Offset(0, 8),
        ),
      ];
  List<BoxShadow> get shadowPrimary => [
        BoxShadow(
          color: primary.withValues(alpha: 0.34),
          blurRadius: 14,
          offset: const Offset(0, 6),
        ),
      ];
}
