import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/icons/category_icon.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_tints.dart';
import '../../../core/theme/home_layout.dart';
import '../../../core/utils/money.dart';
import '../../../core/utils/tag_style.dart';
import '../../../core/widgets/candy_widgets.dart';
import '../../../data/database/app_database.dart';
import '../../../data/database/tables.dart';
import '../../../data/ledgers/ledger_providers.dart';
import '../../../data/providers.dart';
import '../../../data/repositories/models.dart';
import '../../../sync/member_label.dart';

/// 主页账单卡片：头部信息 + 标签 + 缩略图横滑条（3 张 + 第 4 张露边 + “+N”）。
class BillCard extends ConsumerWidget {
  const BillCard({
    super.key,
    required this.item,
    required this.categoryPath,
    this.onTap,
    this.onLongPress,
    this.onThumbTap,
    this.selected = false,
    this.selectionMode = false,
    this.showDate = false,
    this.images = HomeImages.large,
    this.showTags = true,
  });

  final BillListItem item;
  final String categoryPath;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final void Function(int index)? onThumbTap;
  final bool selected;

  /// 多选模式：分类图标上显示勾选圈，选没选一眼能看出来。
  final bool selectionMode;

  /// 在分类那一行显示日期（搜索结果、标签/账户详情这类不按天分组的列表用）。
  final bool showDate;

  /// 首页可以把图片改小、收起来，或者不显示标签。
  final HomeImages images;
  final bool showTags;

  String _dateText(DateTime d) {
    final now = DateTime.now();
    final md = '${d.month}月${d.day}日';
    return d.year == now.year ? md : '${d.year}年$md';
  }

  String get _title => billDisplayTitle(item.bill, item.category);

  String get _amountText {
    final net = item.netAmountCents;
    final abs = formatCents(net.abs(), withSymbol: true);
    switch (item.bill.type) {
      case BillType.expense:
        return net == 0 ? abs : '-$abs';
      case BillType.income:
        return net == 0 ? abs : '+$abs';
      case BillType.transfer:
        return abs;
    }
  }

  String get _refundLabel {
    switch (item.refundStatus) {
      case RefundStatus.partial:
        return '部分退款';
      case RefundStatus.full:
        return '全额退款';
      case RefundStatus.over:
        return '超额退款';
      case RefundStatus.none:
        return '';
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final mediaStore = ref.watch(mediaStoreProvider);
    final myMemberUuid = ref.watch(ledgerIdentityProvider).memberUuid;
    final bill = item.bill;
    final note = bill.note.trim();
    final category = item.category;
    final member = item.member;
    final tags = showTags ? item.tags.take(3).toList() : const <Tag>[];
    final hiddenTags = showTags ? item.tags.length - tags.length : 0;
    final reimburseStatus = bill.reimburseStatus;
    final folded = images == HomeImages.none && item.attachments.isNotEmpty;
    final showStatusRow =
        tags.isNotEmpty ||
        item.hasRefund ||
        reimburseStatus != ReimburseStatus.none ||
        bill.recurringRuleId != null ||
        !item.counted ||
        item.isMain ||
        item.isSub ||
        folded;
    final attachments = item.attachments;
    final extra = attachments.length - 3;
    final large = images == HomeImages.large;
    final (thumbWidth, thumbHeight) = large ? (92.0, 70.0) : (58.0, 44.0);

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(16),
        boxShadow: c.shadow1,
      ),
      child: Material(
        color: selected ? Color.lerp(c.surface, c.primary, 0.08)! : c.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(
            color: selected ? c.primary : c.border,
            width: selected ? 1.6 : 1,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          onLongPress: onLongPress,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(13, 11, 13, 9),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (selectionMode)
                      Stack(
                        clipBehavior: Clip.none,
                        children: [
                          CategoryIconBox(category: category),
                          Positioned(
                            right: -3,
                            bottom: -3,
                            child: Container(
                              key: ValueKey('bill-card-check-${bill.id}'),
                              width: 18,
                              height: 18,
                              decoration: BoxDecoration(
                                color: selected ? c.primary : c.surface,
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: selected ? c.surface : c.text2,
                                  width: 1.5,
                                ),
                              ),
                              child: selected
                                  ? Icon(
                                      Icons.check_rounded,
                                      size: 12,
                                      color: c.onPrimary,
                                    )
                                  : null,
                            ),
                          ),
                        ],
                      )
                    else
                      CategoryIconBox(category: category),
                    const SizedBox(width: 9),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w800,
                              color: c.text,
                              height: 1.25,
                            ),
                          ),
                          if (note.isNotEmpty) ...[
                            const SizedBox(height: 2),
                            Text(
                              note,
                              key: ValueKey('bill-card-note-${bill.id}'),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                                color: c.text2,
                                height: 1.35,
                              ),
                            ),
                          ],
                          const SizedBox(height: 3),
                          Row(
                            children: [
                              if (showDate) ...[
                                Text(
                                  _dateText(bill.occurredAt),
                                  key: ValueKey('bill-card-date-${bill.id}'),
                                  style: TextStyle(
                                    fontSize: 10,
                                    fontWeight: FontWeight.w800,
                                    color: c.text2,
                                  ),
                                ),
                                const SizedBox(width: 4),
                                Text(
                                  '·',
                                  style: TextStyle(
                                    fontSize: 10,
                                    color: c.text2,
                                  ),
                                ),
                                const SizedBox(width: 4),
                              ],
                              Flexible(
                                child: Text(
                                  categoryPath,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 10,
                                    fontWeight: FontWeight.w600,
                                    color: c.text2,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 4),
                              Text(
                                '·',
                                style: TextStyle(fontSize: 10, color: c.text2),
                              ),
                              const SizedBox(width: 4),
                              MiniAvatar(
                                name: memberAvatarName(member, myMemberUuid),
                                slot: member?.colorSlot ?? 0,
                                size: 15,
                              ),
                              const SizedBox(width: 3),
                              // 屏窄字大时和分类一起缩短，不往右边挤出去。
                              Flexible(
                                child: Text(
                                  memberRecorderLabel(member, myMemberUuid),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 10,
                                    fontWeight: FontWeight.w600,
                                    color: c.text2,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 6),
                    // 金额列限宽：大额（¥123456.78）+ 大字号时缩小金额，标题不被挤没。
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 132),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.centerRight,
                            child: Text(
                              _amountText,
                              maxLines: 1,
                              style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w800,
                                // 不计入收支的金额淡一点，一眼看得出没算进上面的合计。
                                color: item.counted ? c.text : c.text2,
                                height: 1.2,
                                letterSpacing: -0.2,
                              ),
                            ),
                          ),
                          if (item.hasDiscount)
                            Padding(
                              padding: const EdgeInsets.only(top: 2),
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                alignment: Alignment.centerRight,
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Container(
                                      key: ValueKey('bill-card-discount-${bill.id}'),
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 4,
                                        vertical: 1,
                                      ),
                                      decoration: BoxDecoration(
                                        color: c.c4Tint,
                                        borderRadius: BorderRadius.circular(999),
                                      ),
                                      child: Text(
                                        '惠${formatCents(item.discountCents, withSymbol: true)}',
                                        style: TextStyle(
                                          fontSize: 8.5,
                                          fontWeight: FontWeight.w800,
                                          color: c.pInk,
                                          height: 1.2,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 4),
                                    Text(
                                      formatCents(item.originalAmountCents, withSymbol: true),
                                      key: ValueKey('bill-card-original-${bill.id}'),
                                      style: TextStyle(
                                        fontSize: 9,
                                        fontWeight: FontWeight.w600,
                                        color: c.text2,
                                        decoration: TextDecoration.lineThrough,
                                        decorationColor: c.text2,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          if (item.hasRefund || item.hasReimbursement)
                            Padding(
                              padding: const EdgeInsets.only(top: 1),
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                alignment: Alignment.centerRight,
                                child: Text(
                                  '${item.hasDiscount ? '实付' : '原价'} ${formatCents(bill.amount, withSymbol: true)}',
                                  maxLines: 1,
                                  style: TextStyle(
                                    fontSize: 9,
                                    fontWeight: FontWeight.w600,
                                    color: c.text2,
                                    decoration: TextDecoration.lineThrough,
                                    decorationColor: c.text2,
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
                if (showStatusRow) ...[
                  const SizedBox(height: 7),
                  Wrap(
                    spacing: 5,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      for (final tag in tags)
                        CandyTag(
                          tagLabel(tag.name, emoji: tag.emoji),
                          background: tagBackground(c, tag.name, color: tag.color),
                          foreground: tagForeground(c, tag.name, color: tag.color),
                        ),
                      if (hiddenTags > 0)
                        CandyTag('+$hiddenTags', background: c.surface2),
                      if (folded) CandyTag('${attachments.length} 张图', background: c.surface2),
                      if (bill.recurringRuleId != null)
                        CandyTag('周期', background: c.c1Tint),
                      if (!item.counted)
                        CandyTag('不计入收支', key: ValueKey('bill-card-excluded-${bill.id}'), background: c.surface2),
                      if (item.isMain)
                        CandyTag(
                          '主账单 · 带 ${item.subCount} 笔',
                          key: ValueKey('bill-card-main-${bill.id}'),
                          background: c.c1Tint,
                        ),
                      if (item.main case final main?)
                        CandyTag(
                          '从属 ${main.title.characters.take(8)}${main.title.characters.length > 8 ? '…' : ''}',
                          key: ValueKey('bill-card-sub-${bill.id}'),
                          background: c.c1Tint,
                        ),
                      if (reimburseStatus == ReimburseStatus.pending)
                        CandyTag('待报销', background: c.c3Tint),
                      if (reimburseStatus == ReimburseStatus.done)
                        CandyTag(
                          '已报销 ${formatCents(item.reimbursedCents, withSymbol: true)}',
                          background: c.successTint,
                        ),
                      if (item.hasRefund) ...[
                        CandyTag(
                          '已退 ${formatCents(item.refundedCents, withSymbol: true)}',
                          background: c.primarySoft,
                        ),
                        // 超额的标「待核对」，不再标退款进度。
                        if (item.overCents == 0) CandyTag(_refundLabel, background: c.c2Tint),
                      ],
                      if (item.overCents > 0)
                        CandyTag('待核对', background: c.warningTint, foreground: c.warningInk),
                    ],
                  ),
                ],
                if (attachments.isNotEmpty && !folded) ...[
                  const SizedBox(height: 8),
                  SizedBox(
                    height: thumbHeight,
                    child: LayoutBuilder(
                      builder: (context, constraints) {
                        return Stack(
                          children: [
                            ClipRRect(
                              borderRadius: BorderRadius.circular(12),
                              child: SingleChildScrollView(
                                scrollDirection: Axis.horizontal,
                                physics: const BouncingScrollPhysics(),
                                child: Row(
                                  children: [
                                    for (var i = 0; i < attachments.length; i++)
                                      Padding(
                                        padding: EdgeInsets.only(
                                          right: i == attachments.length - 1
                                              ? 0
                                              : 8,
                                        ),
                                        child: GestureDetector(
                                          key: ValueKey('thumb-${bill.id}-$i'),
                                          behavior: HitTestBehavior.opaque,
                                          onTap: () => onThumbTap?.call(i),
                                          child: ThumbImage(
                                            file: mediaStore.thumbFile(
                                              attachments[i].thumbPath,
                                            ),
                                            seed: attachments[i].sha256,
                                            width: thumbWidth,
                                            height: thumbHeight,
                                            radius: 11,
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                            ),
                            if (large && extra > 0)
                              Positioned(
                                right: 2,
                                top: 23,
                                child: IgnorePointer(
                                  child: Container(
                                    height: 24,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 7,
                                    ),
                                    decoration: BoxDecoration(
                                      color: c.glass,
                                      borderRadius: BorderRadius.circular(999),
                                      border: Border.all(color: c.border),
                                      boxShadow: [
                                        BoxShadow(
                                          color: c.text.withValues(alpha: 0.16),
                                          blurRadius: 8,
                                          offset: const Offset(0, 3),
                                        ),
                                      ],
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Text(
                                          '+$extra',
                                          style: TextStyle(
                                            fontSize: 10,
                                            fontWeight: FontWeight.w800,
                                            color: c.text,
                                          ),
                                        ),
                                        Icon(
                                          Icons.chevron_right_rounded,
                                          size: 12,
                                          color: c.text,
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        );
                      },
                    ),
                  ),
                  if (large) const SizedBox(height: 5),
                  if (large) Row(
                    children: [
                      Expanded(
                        child: Text(
                          // 3 张以内一屏放得下，不提示「滑动」。
                          extra > 0
                              ? '← 左右滑动看更多（共 ${attachments.length} 张）'
                              : '共 ${attachments.length} 张',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 9,
                            fontWeight: FontWeight.w600,
                            color: c.text2,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        '点图放大 · 点卡片进详情',
                        maxLines: 1,
                        style: TextStyle(
                          fontSize: 9,
                          fontWeight: FontWeight.w600,
                          color: c.text2,
                        ),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 分类图标圆片：没有分类时显示一个“其他”占位。
class CategoryIconBox extends ConsumerWidget {
  const CategoryIconBox({super.key, required this.category, this.size = 40});

  final Category? category;
  final double size;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return SizedBox(
      width: size,
      height: size,
      child: CategoryIcon(
        iconRef: category?.iconRef ?? 'other',
        iconType: category?.iconType ?? 'builtin',
        size: size,
      ),
    );
  }
}
