import 'package:material_ui/material_ui.dart';

import 'app_colors.dart';
import 'app_page_transitions.dart';

/// 一套主题的定义，和 `design/themes.css` 里的 `[data-theme]` 一一对应。
class AppThemeSpec {
  const AppThemeSpec({
    required this.id,
    required this.name,
    required this.isDark,
    required this.colors,
  });

  final String id;
  final String name;
  final bool isDark;
  final AppColors colors;
}

const String defaultThemeId = 'cream-strawberry';
const String darkThemeId = 'starlight-cocoa';

const _creamStrawberry = AppColors(
  bg: Color(0xFFFFF9F2),
  surface: Color(0xFFFFFFFF),
  surface2: Color(0xFFFFF1E6),
  primary: Color(0xFFFF8A80),
  primarySoft: Color(0xFFFFE1DC),
  onPrimary: Color(0xFF3A2B28),
  text: Color(0xFF4A3F3A),
  text2: Color(0xFF6E5F57),
  stroke: Color(0xFF4A3F3A),
  border: Color(0xFFF3E4D8),
  candy1: Color(0xFFFFD98E),
  candy2: Color(0xFF9EE6CF),
  candy3: Color(0xFF9CCBFF),
  candy4: Color(0xFFC9B6FF),
  success: Color(0xFF267658),
  warning: Color(0xFF8F5F12),
  danger: Color(0xFFC23B3B),
);

const _matchaMilk = AppColors(
  bg: Color(0xFFF8FBF2),
  surface: Color(0xFFFFFFFF),
  surface2: Color(0xFFEFF6E5),
  primary: Color(0xFF7DB86F),
  primarySoft: Color(0xFFDDEFD2),
  onPrimary: Color(0xFF22301D),
  text: Color(0xFF3B4735),
  text2: Color(0xFF5F6E57),
  stroke: Color(0xFF3B4735),
  border: Color(0xFFE2ECD8),
  candy1: Color(0xFFFFE08E),
  candy2: Color(0xFFA6D99B),
  candy3: Color(0xFFB7D6F2),
  candy4: Color(0xFFF4C2C8),
  success: Color(0xFF2E7D55),
  warning: Color(0xFF8D5F14),
  danger: Color(0xFFBD3A3A),
);

const _blueberrySoda = AppColors(
  bg: Color(0xFFF4F8FF),
  surface: Color(0xFFFFFFFF),
  surface2: Color(0xFFE7F0FE),
  primary: Color(0xFF6C9BF5),
  primarySoft: Color(0xFFDCE8FF),
  onPrimary: Color(0xFF1C2A45),
  text: Color(0xFF343E57),
  text2: Color(0xFF5C6B8A),
  stroke: Color(0xFF343E57),
  border: Color(0xFFDCE7F8),
  candy1: Color(0xFF9CCBFF),
  candy2: Color(0xFFC9B6FF),
  candy3: Color(0xFF9EE6CF),
  candy4: Color(0xFFFFD98E),
  success: Color(0xFF267759),
  warning: Color(0xFF8E5F15),
  danger: Color(0xFFBD3B52),
);

const _taroMilkTea = AppColors(
  bg: Color(0xFFFAF6FF),
  surface: Color(0xFFFFFFFF),
  surface2: Color(0xFFF1E9FF),
  primary: Color(0xFFA88CF0),
  primarySoft: Color(0xFFE9DFFF),
  onPrimary: Color(0xFF2E2247),
  text: Color(0xFF43395C),
  text2: Color(0xFF6B6087),
  stroke: Color(0xFF43395C),
  border: Color(0xFFE7DDF7),
  candy1: Color(0xFFC9B6FF),
  candy2: Color(0xFFFFB7D5),
  candy3: Color(0xFFFFE0A3),
  candy4: Color(0xFFA9DCD6),
  success: Color(0xFF28775F),
  warning: Color(0xFF8C5C15),
  danger: Color(0xFFBC3D5F),
);

const _peachOolong = AppColors(
  bg: Color(0xFFFFF7F2),
  surface: Color(0xFFFFFFFF),
  surface2: Color(0xFFFFEDE2),
  primary: Color(0xFFFF9478),
  primarySoft: Color(0xFFFFE1D3),
  onPrimary: Color(0xFF3F251F),
  text: Color(0xFF4E3A33),
  text2: Color(0xFF7A6055),
  stroke: Color(0xFF4E3A33),
  border: Color(0xFFF6E2D7),
  candy1: Color(0xFFFFC29E),
  candy2: Color(0xFFFFD98E),
  candy3: Color(0xFFA8DFCD),
  candy4: Color(0xFFCDB6F5),
  success: Color(0xFF287A5D),
  warning: Color(0xFF8F5C14),
  danger: Color(0xFFBA3939),
);

const _starlightCocoa = AppColors(
  bg: Color(0xFF1F1B1D),
  surface: Color(0xFF2A2427),
  surface2: Color(0xFF342D31),
  primary: Color(0xFFFF9C92),
  primarySoft: Color(0xFF4A3330),
  onPrimary: Color(0xFF2B1614),
  text: Color(0xFFF7EFE8),
  text2: Color(0xFFC4B6AC),
  stroke: Color(0xFF2A2123),
  border: Color(0xFF443A3E),
  candy1: Color(0xFFE7C06C),
  candy2: Color(0xFF7FCBB2),
  candy3: Color(0xFF86B4E6),
  candy4: Color(0xFFB9A3EC),
  success: Color(0xFF6FCFA1),
  warning: Color(0xFFF0C36B),
  danger: Color(0xFFFF8787),
);

const List<AppThemeSpec> appThemes = [
  AppThemeSpec(
    id: 'cream-strawberry',
    name: '奶油草莓',
    isDark: false,
    colors: _creamStrawberry,
  ),
  AppThemeSpec(
    id: 'matcha-milk',
    name: '抹茶牛奶',
    isDark: false,
    colors: _matchaMilk,
  ),
  AppThemeSpec(
    id: 'blueberry-soda',
    name: '蓝莓苏打',
    isDark: false,
    colors: _blueberrySoda,
  ),
  AppThemeSpec(
    id: 'taro-milk-tea',
    name: '香芋奶茶',
    isDark: false,
    colors: _taroMilkTea,
  ),
  AppThemeSpec(
    id: 'peach-oolong',
    name: '蜜桃乌龙',
    isDark: false,
    colors: _peachOolong,
  ),
  AppThemeSpec(
    id: 'starlight-cocoa',
    name: '星夜可可',
    isDark: true,
    colors: _starlightCocoa,
  ),
];

final Map<String, AppThemeSpec> appThemeSpecs = {
  for (final spec in appThemes) spec.id: spec,
};

AppThemeSpec themeSpecById(String id) =>
    appThemeSpecs[id] ?? appThemeSpecs[defaultThemeId]!;

/// 把 [AppThemeSpec] 编译成 Flutter 的 [ThemeData]。
ThemeData buildAppTheme(AppThemeSpec spec) {
  final c = spec.colors;
  final brightness = spec.isDark ? Brightness.dark : Brightness.light;
  final scheme = ColorScheme.fromSeed(
    seedColor: c.primary,
    brightness: brightness,
  ).copyWith(
    primary: c.primary,
    onPrimary: c.onPrimary,
    secondary: c.candy2,
    onSecondary: c.text,
    error: c.danger,
    onError: spec.isDark ? c.bg : Colors.white,
    surface: c.surface,
    onSurface: c.text,
    surfaceContainer: c.surface2,
    surfaceContainerLow: c.surface,
    surfaceContainerHigh: c.surface2,
    surfaceContainerHighest: c.surface2,
    outline: c.border,
    outlineVariant: c.border,
  );

  final base = ThemeData(
    useMaterial3: true,
    brightness: brightness,
    colorScheme: scheme,
    fontFamily: 'Roboto',
  );

  return base.copyWith(
    pageTransitionsTheme: const PageTransitionsTheme(
      builders: {TargetPlatform.android: AppPageTransitionsBuilder()},
    ),
    scaffoldBackgroundColor: c.bg,
    canvasColor: c.bg,
    cardColor: c.surface,
    dividerColor: c.border,
    iconTheme: IconThemeData(color: c.text),
    textTheme: base.textTheme.apply(
      bodyColor: c.text,
      displayColor: c.text,
    ),
    extensions: [c],
  );
}
