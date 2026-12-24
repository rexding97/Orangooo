import 'package:material_ui/material_ui.dart';

import '../theme/app_colors.dart';
import '../utils/tag_style.dart';

/// 彩色表情标签胶囊：宽度随文字变化，底色和文字色按标签名稳定取色。
class TagPill extends StatelessWidget {
  const TagPill({
    super.key,
    required this.name,
    this.parentName,
    this.emoji,
    this.color,
    this.label,
    this.selected = false,
    this.compact = false,
    this.onTap,
    this.trailing,
    this.leading,
  });

  final String name;
  final String? parentName;
  final String? emoji;

  /// #RRGGBB 自定义颜色；为空时按名字自动配色。
  final String? color;

  /// 可覆盖显示文本；默认是「表情 + 名字 + 表情」。
  final String? label;
  final bool selected;
  final bool compact;
  final VoidCallback? onTap;
  final Widget? trailing;
  final Widget? leading;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final text = (label ?? tagLabel(name, parentName: parentName, emoji: emoji)).trim();
    final height = compact ? 28.0 : 34.0;
    final child = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        ?leading,
        if (leading != null) const SizedBox(width: 3),
        if (selected) ...[
          Icon(
            Icons.check_circle_rounded,
            size: compact ? 13 : 15,
            color: tagForeground(c, name, color: color),
          ),
          const SizedBox(width: 3),
        ],
        Flexible(
          child: Text(
            text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: compact ? 10.5 : 12,
              fontWeight: selected ? FontWeight.w800 : FontWeight.w700,
              color: tagForeground(c, name, color: color),
              height: 1.2,
            ),
          ),
        ),
        ?trailing,
      ],
    );
    final decorated = Container(
      height: height,
      padding: EdgeInsets.only(left: 9, right: trailing == null ? 9 : 2),
      decoration: BoxDecoration(
        color: tagBackground(c, name, selected: selected, color: color),
        borderRadius: BorderRadius.circular(compact ? 10 : 12),
        border: Border.all(
          color: tagBorderColor(c, name, selected: selected, color: color),
          width: selected ? 2 : 1,
        ),
        boxShadow: selected
            ? [
                BoxShadow(
                  color: tagBorderColor(c, name, color: color).withValues(alpha: 0.35),
                  blurRadius: 8,
                  offset: const Offset(0, 2),
                ),
              ]
            : null,
      ),
      child: child,
    );
    if (onTap == null) return decorated;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(compact ? 10 : 12),
        child: decorated,
      ),
    );
  }
}
