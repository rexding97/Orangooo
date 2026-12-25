import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'app_colors.dart';
import 'app_themes.dart';
import 'app_tints.dart';

/// 用户自己的一套配色：只记几个主色，其余颜色由 [toSpec] 推出来。
///
/// 主色谁来定都行（助手、照片），文字看不看得清由这里保证，不靠定颜色的人。
class CustomTheme {
  const CustomTheme({
    required this.id,
    required this.name,
    required this.primary,
    required this.background,
    this.accents = const [],
    this.text,
    this.dark = false,
  });

  final String id;
  final String name;
  final Color primary;
  final Color background;

  /// 图标圆底、图表用的颜色，最多 4 个；不够的按主色补。
  final List<Color> accents;

  /// 想要的文字颜色；空表示按底色来。
  final Color? text;
  final bool dark;

  static const idPrefix = 'my-';
  static const maxCount = 20;

  static Color? parseColor(Object? raw) {
    final m = RegExp(r'^#?([0-9a-fA-F]{6})$').firstMatch('${raw ?? ''}'.trim());
    return m == null ? null : Color(0xFF000000 | int.parse(m[1]!, radix: 16));
  }

  static String hex(Color c) => '#${(c.toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}';

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'dark': dark,
    'primary': hex(primary),
    'background': hex(background),
    'accents': [for (final a in accents) hex(a)],
    if (text != null) 'text': hex(text!),
  };

  @override
  bool operator ==(Object other) => other is CustomTheme && '${other.toJson()}' == '${toJson()}';

  @override
  int get hashCode => '${toJson()}'.hashCode;

  static CustomTheme? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final primary = parseColor(raw['primary']), background = parseColor(raw['background']);
    final id = '${raw['id'] ?? ''}', name = '${raw['name'] ?? ''}';
    if (!id.startsWith(idPrefix) || name.isEmpty || primary == null || background == null) return null;
    return CustomTheme(
      id: id,
      name: name,
      dark: raw['dark'] == true,
      primary: primary,
      background: background,
      accents: [for (final a in raw['accents'] is List ? raw['accents'] as List : const []) ?parseColor(a)],
      text: parseColor(raw['text']),
    );
  }

  AppThemeSpec toSpec() => AppThemeSpec(id: id, name: name, isDark: dark, colors: _derive());

  AppColors _derive() {
    final p = _Lch.of(primary), b = _Lch.of(background);
    // 底色没有色相时（纯白、纯黑、灰），文字和边框跟着主色走。
    final hue = b.c < 0.004 ? p.h : b.h;
    // 底色和主色都是灰的，就是想要黑白灰，别的地方也不带色。
    final grey = b.c < 0.004 && p.c < 0.004;
    double tint(double c) => grey ? 0 : c;
    final bg = dark
        ? _Lch(b.l.clamp(0.16, 0.27), math.min(b.c, 0.04), hue).color
        : _Lch(b.l.clamp(0.94, 1.0), math.min(b.c, 0.035), hue).color;
    final base = _Lch.of(bg);
    final surface = dark ? _Lch(base.l + 0.04, base.c, hue).color : const Color(0xFFFFFFFF);
    final surface2 = dark
        ? _Lch(base.l + 0.08, base.c, hue).color
        : _Lch(math.min(base.l, 0.98) - 0.022, math.max(base.c * 1.5, tint(0.012)), hue).color;
    final grounds = [bg, surface, surface2];

    // 主色要能从卡片底色里跳出来，不然按钮和进度条看不见。
    final main = _reach(p, [bg, surface], dark ? 3.0 : 1.7);
    final m = _Lch.of(main);
    var onPrimary = _Lch(0.27, math.min(m.c, 0.045), m.h).color;
    if (contrast(onPrimary, main) < 4.5) {
      onPrimary = contrast(Colors.white, main) >= 4.5 ? Colors.white : const Color(0xFF000000);
    }

    final wanted = text == null
        ? (dark ? _Lch(0.95, tint(0.012), hue) : _Lch(0.37, tint(0.03), hue))
        : _Lch.of(text!);
    var ink = _reach(wanted, grounds, 7);
    AppColors make() => AppColors(
      bg: bg,
      surface: surface,
      surface2: surface2,
      primary: main,
      primarySoft: dark
          ? Color.lerp(surface, main, 0.18)!
          : _Lch(0.93, (m.c * 0.35).clamp(0.0, 0.05), m.h).color,
      onPrimary: onPrimary,
      text: ink,
      text2: _reach(dark ? _Lch(0.78, tint(0.02), _Lch.of(ink).h) : _Lch(0.5, _Lch.of(ink).c, _Lch.of(ink).h), grounds, 4.6),
      stroke: dark ? _Lch(0.26, tint(0.015), hue).color : ink,
      border: dark
          ? _Lch(base.l + 0.14, base.c, hue).color
          : _Lch(0.925, math.max(base.c, tint(0.012)), hue).color,
      candy1: _candy(0, m),
      candy2: _candy(1, m),
      candy3: _candy(2, m),
      candy4: _candy(3, m),
      success: _reach(_Lch.of(dark ? const Color(0xFF6FCFA1) : const Color(0xFF267658)), grounds, 4.6),
      warning: _reach(_Lch.of(dark ? const Color(0xFFF0C36B) : const Color(0xFF8F5F12)), grounds, 4.6),
      danger: _reach(_Lch.of(dark ? const Color(0xFFFF8787) : const Color(0xFFC23B3B)), grounds, 4.6),
    );
    // 带主色的字（链接、选中的标签）由文字和主色混出来，主色太浅时把文字再压深一点。
    var out = make();
    for (var i = 0; i < 12 && [bg, surface, out.pTint].any((g) => contrast(out.pInk, g) < 4.5); i++) {
      final t = _Lch.of(ink);
      ink = _Lch(dark ? math.min(1, t.l + 0.02) : math.max(0, t.l - 0.03), t.c, t.h).color;
      out = make();
    }
    return out;
  }

  /// 图标的线条是深色的，圆底太深会糊成一团。
  Color _candy(int i, _Lch m) {
    final given = i < accents.length ? _Lch.of(accents[i]) : null;
    final c = given ?? _Lch(0.86, 0.085, m.h + const [70, 140, 215, 290][i]);
    return _Lch(math.max(c.l, dark ? 0.68 : 0.74), c.c, c.h).color;
  }
}

/// 从照片的像素里挑出主色、底色和几个点缀色；[dark] 是照片整体偏暗。
({Color primary, Color background, List<Color> accents, bool dark}) paletteOf(Iterable<Color> pixels) {
  final buckets = <int, ({int n, double l, double a, double b})>{};
  var total = 0, light = 0.0;
  for (final p in pixels) {
    final c = _Lch.of(p);
    final a = c.c * math.cos(c.h * math.pi / 180), b = c.c * math.sin(c.h * math.pi / 180);
    // 相近的颜色归到一格，取平均。
    final key = (c.l * 8).round() * 10000 + ((a + 0.5) * 20).round() * 100 + ((b + 0.5) * 20).round();
    final old = buckets[key] ?? (n: 0, l: 0.0, a: 0.0, b: 0.0);
    buckets[key] = (n: old.n + 1, l: old.l + c.l, a: old.a + a, b: old.b + b);
    total++;
    light += c.l;
  }
  if (total == 0) return (primary: const Color(0xFFFF8A80), background: Colors.white, accents: const [], dark: false);
  final found = [
    for (final v in buckets.values)
      (
        n: v.n,
        c: _Lch(
          v.l / v.n,
          math.sqrt(v.a * v.a + v.b * v.b) / v.n,
          math.atan2(v.b, v.a) * 180 / math.pi,
        ),
      ),
  ]..sort((x, y) => y.n.compareTo(x.n));
  final dark = light / total < 0.42;
  // 主色要鲜明，占的地方也不能太小。
  double weight(({int n, _Lch c}) v) => math.sqrt(v.n / total) * math.min(v.c.c, 0.18) * (v.c.l > 0.3 && v.c.l < 0.92 ? 1 : 0.3);
  final vivid = [...found]..sort((x, y) => weight(y).compareTo(weight(x)));
  double apart(double x, double y) => ((x - y + 540) % 360 - 180).abs();
  final picked = <_Lch>[];
  for (final v in vivid) {
    if (picked.length == 5) break;
    if (v.c.c > 0.03 && v.n > total * 0.004 && picked.every((p) => apart(p.h, v.c.h) > 28)) picked.add(v.c);
  }
  final ground = found.where((v) => dark ? v.c.l < 0.45 : v.c.l > 0.7).firstOrNull?.c ?? vivid.first.c;
  return (
    primary: (picked.firstOrNull ?? vivid.first.c).color,
    background: ground.color,
    accents: [for (final p in picked.skip(1)) p.color],
    dark: dark,
  );
}

/// WCAG 对比度，1 到 21；正文至少 4.5。
double contrast(Color a, Color b) {
  final x = a.computeLuminance(), y = b.computeLuminance();
  return (math.max(x, y) + 0.05) / (math.min(x, y) + 0.05);
}

/// 只调明暗，不改色相，直到在每个底色上都够清楚。
Color _reach(_Lch from, List<Color> grounds, double ratio) {
  final darker = grounds.first.computeLuminance() > 0.18;
  var c = from;
  for (var i = 0; i < 100; i++) {
    final color = c.color;
    if (grounds.every((g) => contrast(color, g) >= ratio)) return color;
    final l = c.l + (darker ? -0.01 : 0.01);
    if (l < 0 || l > 1) break;
    c = _Lch(l, c.c, c.h);
  }
  return darker ? const Color(0xFF000000) : const Color(0xFFFFFFFF);
}

/// OKLCH：明暗、浓淡、色相分开的颜色，调一个不会带偏另外两个。
class _Lch {
  const _Lch(this.l, this.c, this.h);

  factory _Lch.of(Color color) {
    double lin(double v) => v <= 0.04045 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
    final r = lin(color.r), g = lin(color.g), b = lin(color.b);
    double root(double v) => math.pow(v, 1 / 3).toDouble();
    final x = root(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b);
    final y = root(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b);
    final z = root(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b);
    final a2 = 1.9779984951 * x - 2.4285922050 * y + 0.4505937099 * z;
    final b2 = 0.0259040371 * x + 0.7827717662 * y - 0.8086757660 * z;
    return _Lch(
      0.2104542553 * x + 0.7936177850 * y - 0.0040720468 * z,
      math.sqrt(a2 * a2 + b2 * b2),
      math.atan2(b2, a2) * 180 / math.pi,
    );
  }

  final double l;
  final double c;
  final double h;

  /// 屏幕显示不了的颜色，减淡到能显示为止。
  Color get color {
    for (var chroma = c; ; chroma -= 0.004) {
      final rgb = _rgb(math.max(0, chroma));
      if (chroma <= 0 || rgb.every((v) => v >= -0.0005 && v <= 1.0005)) {
        return Color.fromARGB(255, _byte(rgb[0]), _byte(rgb[1]), _byte(rgb[2]));
      }
    }
  }

  static int _byte(double linear) {
    final v = linear.clamp(0.0, 1.0);
    return ((v <= 0.0031308 ? v * 12.92 : 1.055 * math.pow(v, 1 / 2.4) - 0.055) * 255).round();
  }

  List<double> _rgb(double chroma) {
    final a = chroma * math.cos(h * math.pi / 180), b = chroma * math.sin(h * math.pi / 180);
    double cube(double v) => v * v * v;
    final x = cube(l + 0.3963377774 * a + 0.2158037573 * b);
    final y = cube(l - 0.1055613458 * a - 0.0638541728 * b);
    final z = cube(l - 0.0894841775 * a - 1.2914855480 * b);
    return [
      4.0767416621 * x - 3.3077115913 * y + 0.2309699292 * z,
      -1.2684380046 * x + 2.6097574011 * y - 0.3413193965 * z,
      -0.0041960863 * x - 0.7034186147 * y + 1.7076147010 * z,
    ];
  }
}
