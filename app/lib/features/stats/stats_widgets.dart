import 'package:material_ui/material_ui.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/money.dart';

/// 带符号、千分位的金额：`¥1,234.50`，负数显示为 `-¥12.00`。
/// 统计页的数字常常上万（年度合计），加千分位更好读。
String statsMoney(int cents) => formatCents(cents, withSymbol: true);

/// 上万的金额缩写成「¥12.3万」，用在空间紧张的小字里。
String statsMoneyShort(int cents) {
  final abs = cents.abs();
  final sign = cents < 0 ? '-' : '';
  if (abs >= 1000000) {
    final wan = abs / 1000000;
    return '$sign¥${wan.toStringAsFixed(wan >= 100 ? 0 : 1)}万';
  }
  return statsMoney(cents);
}

/// 统计页卡片容器。
class StatsCard extends StatelessWidget {
  const StatsCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.fromLTRB(14, 12, 14, 14),
  });

  final Widget child;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: padding,
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: c.border),
        boxShadow: c.shadow1,
      ),
      child: child,
    );
  }
}

/// 卡片小标题：左侧糖果色小竖条 + 文字 + 右侧附加内容。
class StatsSectionTitle extends StatelessWidget {
  const StatsSectionTitle(this.title, {super.key, this.trailing});

  final String title;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Row(
      children: [
        Container(
          width: 4,
          height: 14,
          decoration: BoxDecoration(
            color: c.primary,
            borderRadius: BorderRadius.circular(999),
          ),
        ),
        const SizedBox(width: 7),
        Text(
          title,
          style: TextStyle(
            fontSize: 13.5,
            fontWeight: FontWeight.w800,
            color: c.text,
          ),
        ),
        const Spacer(),
        ?trailing,
      ],
    );
  }
}

/// 胶囊分段切换（月/年、支出/收入）。
class StatsSegmented<T> extends StatelessWidget {
  const StatsSegmented({
    super.key,
    required this.value,
    required this.items,
    required this.onChanged,
  });

  final T value;

  /// (值, 文案, key)
  final List<(T, String, Key)> items;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      height: 32,
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: c.surface2,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final (v, label, key) in items)
            GestureDetector(
              key: key,
              behavior: HitTestBehavior.opaque,
              onTap: () => onChanged(v),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 140),
                alignment: Alignment.center,
                padding: const EdgeInsets.symmetric(horizontal: 14),
                decoration: BoxDecoration(
                  color: v == value ? c.surface : Colors.transparent,
                  borderRadius: BorderRadius.circular(999),
                  boxShadow: v == value
                      ? [
                          BoxShadow(
                            color: c.text.withValues(alpha: 0.13),
                            blurRadius: 6,
                            offset: const Offset(0, 2),
                          ),
                        ]
                      : null,
                ),
                child: Text(
                  label,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w800,
                    color: v == value ? c.text : c.text2,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 筛选胶囊（与主页成员筛选同款）。
class StatsFilterPill extends StatelessWidget {
  const StatsFilterPill({
    super.key,
    required this.label,
    required this.active,
    required this.onTap,
    this.leading,
    this.trailingIcon,
  });

  final String label;
  final bool active;
  final VoidCallback onTap;
  final Widget? leading;
  final IconData? trailingIcon;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final fg = active ? c.bg : c.text2;
    return Material(
      color: active ? c.text : c.surface,
      shape: StadiumBorder(side: BorderSide(color: active ? c.text : c.border)),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: SizedBox(
          height: 30,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (leading != null) ...[leading!, const SizedBox(width: 5)],
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 110),
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: fg,
                    ),
                  ),
                ),
                if (trailingIcon != null) ...[
                  const SizedBox(width: 2),
                  Icon(trailingIcon, size: 14, color: fg),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 翻页小圆按钮；[onTap] 为空时置灰。
class StatsArrow extends StatelessWidget {
  const StatsArrow({super.key, required this.icon, required this.onTap});

  final IconData icon;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final enabled = onTap != null;
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Padding(
        padding: const EdgeInsets.all(6),
        child: Container(
          width: 28,
          height: 28,
          decoration: BoxDecoration(
            color: enabled ? c.surface : c.surface2,
            shape: BoxShape.circle,
            border: Border.all(color: enabled ? c.pLine : c.border),
          ),
          child: Icon(
            icon,
            size: 18,
            color: enabled ? c.text2 : c.text2.withValues(alpha: 0.35),
          ),
        ),
      ),
    );
  }
}

/// 底部弹层里的单选项。
class StatsOptionTile extends StatelessWidget {
  const StatsOptionTile({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    this.indent = 0,
    this.leading,
    this.subtitle,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final double indent;
  final Widget? leading;
  final String? subtitle;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: EdgeInsets.fromLTRB(10 + indent, 11, 10, 11),
        child: Row(
          children: [
            if (leading != null) ...[leading!, const SizedBox(width: 10)],
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    label,
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w700,
                      color: selected ? c.pInk : c.text,
                    ),
                  ),
                  if (subtitle != null && subtitle!.isNotEmpty)
                    Text(
                      subtitle!,
                      style: TextStyle(fontSize: 10.5, color: c.text2),
                    ),
                ],
              ),
            ),
            if (selected) Icon(Icons.check_rounded, size: 18, color: c.pInk),
          ],
        ),
      ),
    );
  }
}
