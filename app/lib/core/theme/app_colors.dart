import 'package:material_ui/material_ui.dart';

/// 与 `design/themes.css` 一一对应的主题颜色扩展。
/// 字段名 = CSS 变量去掉 `--` 并转小驼峰（如 `--surface-2` → `surface2`）。
class AppColors extends ThemeExtension<AppColors> {
  const AppColors({
    required this.bg,
    required this.surface,
    required this.surface2,
    required this.primary,
    required this.primarySoft,
    required this.onPrimary,
    required this.text,
    required this.text2,
    required this.stroke,
    required this.border,
    required this.candy1,
    required this.candy2,
    required this.candy3,
    required this.candy4,
    required this.success,
    required this.warning,
    required this.danger,
  });

  final Color bg;
  final Color surface;
  final Color surface2;
  final Color primary;
  final Color primarySoft;
  final Color onPrimary;
  final Color text;
  final Color text2;
  final Color stroke;
  final Color border;
  final Color candy1;
  final Color candy2;
  final Color candy3;
  final Color candy4;
  final Color success;
  final Color warning;
  final Color danger;

  /// 按 `--candy-1..4` 取糖果色，[slot] 0..3。
  Color candy(int slot) {
    switch (slot % 4) {
      case 0:
        return candy1;
      case 1:
        return candy2;
      case 2:
        return candy3;
      default:
        return candy4;
    }
  }

  /// 按 `--candy-N` 的名字取色（给图标 SVG 变量替换用）。
  Color? byVariableName(String name) {
    switch (name) {
      case '--bg':
        return bg;
      case '--surface':
        return surface;
      case '--surface-2':
        return surface2;
      case '--primary':
        return primary;
      case '--primary-soft':
        return primarySoft;
      case '--on-primary':
        return onPrimary;
      case '--text':
        return text;
      case '--text-2':
        return text2;
      case '--stroke':
        return stroke;
      case '--border':
        return border;
      case '--candy-1':
        return candy1;
      case '--candy-2':
        return candy2;
      case '--candy-3':
        return candy3;
      case '--candy-4':
        return candy4;
      case '--success':
        return success;
      case '--warning':
        return warning;
      case '--danger':
        return danger;
      default:
        return null;
    }
  }

  /// 给 SVG 里的 `var(--xxx, 兜底)` 用：输出 `#RRGGBB`。
  String hexOf(Color color) {
    final argb = color.toARGB32();
    final rgb = argb & 0xFFFFFF;
    return '#${rgb.toRadixString(16).padLeft(6, '0').toUpperCase()}';
  }

  static AppColors of(BuildContext context) {
    final colors = Theme.of(context).extension<AppColors>();
    assert(colors != null, 'AppColors 未注册到 ThemeData.extensions');
    return colors!;
  }

  @override
  AppColors copyWith({
    Color? bg,
    Color? surface,
    Color? surface2,
    Color? primary,
    Color? primarySoft,
    Color? onPrimary,
    Color? text,
    Color? text2,
    Color? stroke,
    Color? border,
    Color? candy1,
    Color? candy2,
    Color? candy3,
    Color? candy4,
    Color? success,
    Color? warning,
    Color? danger,
  }) {
    return AppColors(
      bg: bg ?? this.bg,
      surface: surface ?? this.surface,
      surface2: surface2 ?? this.surface2,
      primary: primary ?? this.primary,
      primarySoft: primarySoft ?? this.primarySoft,
      onPrimary: onPrimary ?? this.onPrimary,
      text: text ?? this.text,
      text2: text2 ?? this.text2,
      stroke: stroke ?? this.stroke,
      border: border ?? this.border,
      candy1: candy1 ?? this.candy1,
      candy2: candy2 ?? this.candy2,
      candy3: candy3 ?? this.candy3,
      candy4: candy4 ?? this.candy4,
      success: success ?? this.success,
      warning: warning ?? this.warning,
      danger: danger ?? this.danger,
    );
  }

  @override
  AppColors lerp(covariant ThemeExtension<AppColors>? other, double t) {
    if (other is! AppColors) return this;
    return AppColors(
      bg: Color.lerp(bg, other.bg, t)!,
      surface: Color.lerp(surface, other.surface, t)!,
      surface2: Color.lerp(surface2, other.surface2, t)!,
      primary: Color.lerp(primary, other.primary, t)!,
      primarySoft: Color.lerp(primarySoft, other.primarySoft, t)!,
      onPrimary: Color.lerp(onPrimary, other.onPrimary, t)!,
      text: Color.lerp(text, other.text, t)!,
      text2: Color.lerp(text2, other.text2, t)!,
      stroke: Color.lerp(stroke, other.stroke, t)!,
      border: Color.lerp(border, other.border, t)!,
      candy1: Color.lerp(candy1, other.candy1, t)!,
      candy2: Color.lerp(candy2, other.candy2, t)!,
      candy3: Color.lerp(candy3, other.candy3, t)!,
      candy4: Color.lerp(candy4, other.candy4, t)!,
      success: Color.lerp(success, other.success, t)!,
      warning: Color.lerp(warning, other.warning, t)!,
      danger: Color.lerp(danger, other.danger, t)!,
    );
  }
}

extension AppColorsX on BuildContext {
  AppColors get colors => AppColors.of(this);
}
