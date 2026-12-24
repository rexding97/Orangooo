import 'package:flutter_test/flutter_test.dart';
import 'package:chengtuan_ledger/core/icons/category_icon.dart';
import 'package:chengtuan_ledger/core/theme/app_themes.dart';

void main() {
  test('六套主题齐全且与 themes.css 对齐', () {
    expect(appThemes.length, 6);
    expect(
      appThemes.map((t) => t.id),
      [
        'cream-strawberry',
        'matcha-milk',
        'blueberry-soda',
        'taro-milk-tea',
        'peach-oolong',
        'starlight-cocoa',
      ],
    );
    expect(themeSpecById('cream-strawberry').colors.candy1.toARGB32(),
        0xFFFFD98E);
    expect(themeSpecById('cream-strawberry').colors.stroke.toARGB32(),
        0xFF4A3F3A);
    expect(themeSpecById('starlight-cocoa').isDark, isTrue);
    // 未知 id 回退到默认主题。
    expect(themeSpecById('not-a-theme').id, 'cream-strawberry');
  });

  test('图标 SVG 的 var(--candy-N) / var(--stroke) 会替换成主题色', () {
    const svg = '<circle fill="var(--candy-3, #9CCBFF)"/>'
        '<g stroke="var(--stroke, #4A3F3A)">'
        '<path fill="var(--primary, #FF8A80)"/>'
        '</g>';

    final cream = applyThemeToSvg(svg, themeSpecById('cream-strawberry').colors);
    expect(cream, contains('fill="#9CCBFF"'));
    expect(cream, contains('stroke="#4A3F3A"'));
    expect(cream, contains('fill="#FF8A80"'));

    final matcha = applyThemeToSvg(svg, themeSpecById('matcha-milk').colors);
    expect(matcha, contains('fill="#B7D6F2"'));
    expect(matcha, contains('stroke="#3B4735"'));
    expect(matcha, contains('fill="#7DB86F"'));
    expect(matcha, isNot(contains('#9CCBFF')));

    final dark = applyThemeToSvg(svg, themeSpecById('starlight-cocoa').colors);
    expect(dark, contains('stroke="#2A2123"'));
    expect(dark, contains('fill="#86B4E6"'));
  });

  test('不带兜底值的 var(--xxx) 也会被替换（Logo 曾因此渲染成黑块）', () {
    const svg = '<circle fill="var(--primary)"/><path stroke="var(--text)"/>'
        '<rect fill="var(--unknown-var)"/>';
    final cream = applyThemeToSvg(svg, themeSpecById('cream-strawberry').colors);
    expect(cream, isNot(contains('var(')));
    expect(cream, contains('fill="#FF8A80"'));
  });
}
