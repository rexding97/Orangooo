import 'dart:math';

import 'package:chengtuan_ledger/core/theme/app_themes.dart';
import 'package:chengtuan_ledger/core/theme/app_tints.dart';
import 'package:chengtuan_ledger/core/theme/custom_theme.dart';
import 'package:chengtuan_ledger/core/utils/tag_style.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  /// 内置主题要守的规矩（见 design/themes.css），自己配的也要守。
  void readable(AppThemeSpec s) {
    final c = s.colors;
    void ok(String what, Color ink, Color ground, double ratio) => expect(
      contrast(ink, ground),
      greaterThanOrEqualTo(ratio),
      reason: '${s.name}：$what ${CustomTheme.hex(ink)} 在 ${CustomTheme.hex(ground)} 上',
    );
    for (final ground in [c.bg, c.surface, c.surface2]) {
      ok('正文', c.text, ground, 4.5);
      ok('次要文字', c.text2, ground, 4.5);
    }
    ok('按钮上的字', c.onPrimary, c.primary, 4.5);
    for (final ground in [c.bg, c.surface]) {
      ok('成功', c.success, ground, 4.5);
      ok('提醒', c.warning, ground, 4.5);
      ok('出错', c.danger, ground, 4.5);
      ok('带主色的字', c.pInk, ground, 4.5);
    }
    ok('选中的标签', c.pInk, c.pTint, 4.4);
    ok('按钮', c.primary, c.surface, s.isDark ? 3 : 1.7);
    for (final tag in ['下午茶', '嘴馋', '工作日', '午餐', '通勤', '买菜', '旅行', '礼物']) {
      ok('标签 $tag', tagForeground(c, tag), tagBackground(c, tag), 4.5);
      ok('选中的标签 $tag', tagForeground(c, tag), tagBackground(c, tag, selected: true), 3);
    }
    for (final candy in [c.candy1, c.candy2, c.candy3, c.candy4]) {
      ok('图标线条', c.stroke, candy, 3);
    }
  }

  test('内置的 6 套本来就守规矩', () {
    for (final s in appThemes) {
      readable(s);
    }
  });

  test('随便给什么颜色，配出来的字都看得清', () {
    final random = Random(7);
    Color any() => Color(0xFF000000 | random.nextInt(0x1000000));
    const hard = [Color(0xFFFFFFFF), Color(0xFF000000), Color(0xFFFFFF00), Color(0xFF0000FF), Color(0xFF808080)];
    for (final dark in [false, true]) {
      for (final a in hard) {
        for (final b in hard) {
          readable(CustomTheme(id: 'my-1', name: '极端', primary: a, background: b, accents: hard, text: b, dark: dark).toSpec());
        }
      }
      for (var i = 0; i < 1500; i++) {
        readable(
          CustomTheme(
            id: 'my-1',
            name: '随机 $i',
            primary: any(),
            background: any(),
            accents: [for (var k = random.nextInt(5); k > 0; k--) any()],
            text: random.nextBool() ? any() : null,
            dark: dark,
          ).toSpec(),
        );
      }
    }
  });

  test('给得合适的主色和底色原样用', () {
    const t = CustomTheme(id: 'my-1', name: '海盐薄荷', primary: Color(0xFF5CC8B4), background: Color(0xFFF3FBF9));
    final c = t.toSpec().colors;
    int off(Color a, Color b) => [
      for (final (x, y) in [(a.r, b.r), (a.g, b.g), (a.b, b.b)]) ((x - y).abs() * 255).round(),
    ].reduce(max);
    expect(off(c.primary, t.primary), lessThanOrEqualTo(1));
    expect(off(c.bg, t.background), lessThanOrEqualTo(1));
  });

  test('想要黑白灰，就不带一点别的颜色', () {
    final c = const CustomTheme(id: 'my-1', name: '黑白', primary: Color(0xFF333333), background: Color(0xFFFFFFFF)).toSpec().colors;
    for (final x in [c.text, c.text2, c.stroke, c.border, c.surface2, c.primarySoft]) {
      expect([x.r, x.g, x.b].reduce(max) - [x.r, x.g, x.b].reduce(min), lessThan(0.01), reason: CustomTheme.hex(x));
    }
  });

  test('照片取色：大片的做底，鲜明的做主色，单色照片也不出错', () {
    List<Color> photo(Map<int, int> parts) => [
      for (final e in parts.entries)
        for (var i = 0; i < e.value; i++) Color(0xFF000000 | e.key),
    ];
    CustomTheme of(Map<int, int> parts) {
      final p = paletteOf(photo(parts));
      return CustomTheme(id: 'my-1', name: '照片', primary: p.primary, background: p.background, accents: p.accents, dark: p.dark);
    }

    // 黄昏的海边：浅橙的天、蓝的海、一点红伞。
    final beach = of({0xFFE3C2: 2200, 0x3E8FB0: 1200, 0xE4483B: 200, 0x6B5B4B: 300});
    expect(beach.dark, isFalse);
    expect(CustomTheme.hex(beach.background), '#FFE3C2');
    expect({'#3E8FB0', '#E4483B'}, contains(CustomTheme.hex(beach.primary)));
    expect(beach.accents, isNotEmpty);
    // 夜景：大片深蓝，几点黄灯。
    final night = of({0x101A30: 3000, 0xFFC04A: 300, 0x24406B: 600});
    expect(night.dark, isTrue);
    expect(CustomTheme.hex(night.primary), '#FFC04A');
    for (final t in [beach, night, of({0x808080: 100}), of({0xFFFFFF: 100}), of({0x000000: 100}), of({})]) {
      readable(t.toSpec());
    }
  });

  test('存下来再读出来一样；坏数据丢掉', () {
    const t = CustomTheme(
      id: 'my-1',
      name: '夜航',
      primary: Color(0xFF7FA8FF),
      background: Color(0xFF14181F),
      accents: [Color(0xFFFFD98E)],
      dark: true,
    );
    expect(CustomTheme.fromJson(t.toJson())!.toJson(), t.toJson());
    for (final bad in [null, 'x', {}, {...t.toJson(), 'id': 'cream-strawberry'}, {...t.toJson(), 'primary': 'red'}]) {
      expect(CustomTheme.fromJson(bad), isNull);
    }
  });
}
