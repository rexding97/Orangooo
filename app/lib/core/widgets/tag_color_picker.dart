import 'package:material_ui/material_ui.dart';

import '../theme/app_colors.dart';
import '../theme/app_tints.dart';
import '../utils/tag_color.dart';

/// 标签可选的自定义颜色（粉彩系，深浅主题都好看）。
const List<String> tagColorPresets = [
  '#FF8A80', // 珊瑚红
  '#FFB74D', // 蜜桃橙
  '#FFD54F', // 奶油黄
  '#AED581', // 抹茶绿
  '#4DB6AC', // 薄荷青
  '#4FC3F7', // 天空蓝
  '#7986CB', // 雾霾蓝
  '#9575CD', // 香芋紫
  '#F06292', // 草莓粉
  '#BA68C8', // 葡萄紫
  '#A1887F', // 可可棕
  '#90A4AE', // 云灰
];

/// 颜色选择器：自动配色 + 预设色块 + #RRGGBB 自定义输入。
class TagColorPicker extends StatelessWidget {
  const TagColorPicker({
    super.key,
    required this.controller,
    required this.onChanged,
  });

  final TextEditingController controller;
  final VoidCallback onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final current = normalizeTagColorHex(controller.text);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '颜色',
          style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: c.text2),
        ),
        const SizedBox(height: 5),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            GestureDetector(
              key: const ValueKey('tag-color-auto'),
              behavior: HitTestBehavior.opaque,
              onTap: () {
                controller.text = '';
                onChanged();
              },
              child: Container(
                height: 32,
                padding: const EdgeInsets.symmetric(horizontal: 8),
                decoration: BoxDecoration(
                  color: current.isEmpty ? c.primarySoft : c.surface2,
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(
                    color: current.isEmpty ? c.primary : c.border,
                    width: current.isEmpty ? 1.6 : 1,
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.auto_awesome_rounded, size: 13, color: c.pInk),
                    const SizedBox(width: 3),
                    Text(
                      '自动',
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w800,
                        color: current.isEmpty ? c.pInk : c.text2,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            for (var i = 0; i < tagColorPresets.length; i++)
              GestureDetector(
                key: ValueKey('tag-color-$i'),
                behavior: HitTestBehavior.opaque,
                onTap: () {
                  controller.text = tagColorPresets[i];
                  onChanged();
                },
                child: Container(
                  width: 30,
                  height: 30,
                  decoration: BoxDecoration(
                    color: _colorOf(tagColorPresets[i]),
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: current == tagColorPresets[i] ? c.text : c.surface,
                      width: current == tagColorPresets[i] ? 2.5 : 2,
                    ),
                    boxShadow: current == tagColorPresets[i]
                        ? [
                            BoxShadow(
                              color: _colorOf(tagColorPresets[i]).withValues(alpha: 0.55),
                              blurRadius: 8,
                              spreadRadius: 1,
                            ),
                          ]
                        : null,
                  ),
                  child: current == tagColorPresets[i]
                      ? Icon(Icons.check_rounded, size: 15, color: c.surface)
                      : null,
                ),
              ),
          ],
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Container(
              width: 26,
              height: 26,
              decoration: BoxDecoration(
                color: current.isEmpty ? c.surface2 : _colorOf(current),
                shape: BoxShape.circle,
                border: Border.all(color: c.border),
              ),
              child: current.isEmpty
                  ? Icon(Icons.palette_outlined, size: 14, color: c.text2)
                  : null,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: TextField(
                key: const ValueKey('tag-color-field'),
                controller: controller,
                maxLength: 9,
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: c.text),
                decoration: InputDecoration(
                  hintText: '自定义 #RRGGBB（留空用自动配色）',
                  hintStyle: TextStyle(fontSize: 11, color: c.text2),
                  counterText: '',
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                    borderSide: BorderSide(color: c.border),
                  ),
                ),
                onChanged: (_) => onChanged(),
              ),
            ),
          ],
        ),
      ],
    );
  }

  static Color _colorOf(String hex) {
    return Color(0xFF000000 | int.parse(hex.substring(1), radix: 16));
  }
}
