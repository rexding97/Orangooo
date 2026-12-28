import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/format.dart';
import '../../core/utils/money.dart';
import '../../core/utils/tag_style.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../core/widgets/load_failure.dart';
import '../../data/database/tables.dart';
import '../../data/providers.dart';
import '../../data/repositories/models.dart';
import '../home/widgets/bill_card.dart' show CategoryIconBox;
import '../image_viewer/fullscreen_image_viewer.dart';
import 'bill_detail_page.dart';
import 'bill_detail_providers.dart';

/// 从底部拉起几笔已有账单，对照是不是记重了；不离开正在核对的页面。
Future<void> showBillPeek(BuildContext context, List<int> billIds) => showModalBottomSheet<void>(
  context: context,
  backgroundColor: context.colors.bg,
  isScrollControlled: true,
  useSafeArea: true,
  showDragHandle: true,
  shape: const RoundedRectangleBorder(
    borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
  ),
  builder: (ctx) => DraggableScrollableSheet(
    expand: false,
    initialChildSize: billIds.length > 1 ? 0.7 : 0.5,
    maxChildSize: 1,
    builder: (_, scroll) => ListView(
      key: const ValueKey('bill-peek'),
      controller: scroll,
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 2, bottom: 12),
          child: Text(
            billIds.length > 1 ? '相似的 ${billIds.length} 笔' : '相似账单',
            style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: ctx.colors.text),
          ),
        ),
        for (final id in billIds) _PeekCard(billId: id),
      ],
    ),
  ),
);

class _PeekCard extends ConsumerWidget {
  const _PeekCard({required this.billId});

  final int billId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final async = ref.watch(billDetailProvider(billId));
    final detail = async.value;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Material(
        color: c.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: BorderSide(color: c.border),
        ),
        clipBehavior: Clip.antiAlias,
        child: async.hasError
            ? LoadFailure(
                message: '相似账单加载失败',
                onRetry: () => ref.invalidate(billDetailProvider(billId)),
              )
            : detail == null
            ? SizedBox(
                height: 72,
                child: Center(
                  child: Text(
                    async.isLoading ? '' : '已删除',
                    style: TextStyle(fontSize: 13, color: c.text2),
                  ),
                ),
              )
            : InkWell(
                key: ValueKey('bill-peek-$billId'),
                onTap: () => Navigator.of(context)
                    .push(MaterialPageRoute<void>(builder: (_) => BillDetailPage(billId: billId))),
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: _content(context, ref, detail),
                ),
              ),
      ),
    );
  }

  Widget _content(BuildContext context, WidgetRef ref, BillDetail detail) {
    final c = context.colors;
    final media = ref.watch(mediaStoreProvider);
    final bill = detail.bill;
    final sign = switch (bill.type) {
      BillType.income => '+',
      BillType.expense => '-',
      BillType.transfer => '',
    };
    final title = billDisplayTitle(bill, detail.category);
    final facts = [
      if (detail.category case final cat? when cat.name != title) cat.name,
      if (bill.account.trim().isNotEmpty) bill.account.trim(),
      ?detail.member?.name,
      if (detail.hasRefund) '已退 ${formatCents(detail.refundedCents, withSymbol: true)}',
      for (final t in detail.tags) tagLabel(t.name),
    ].join(' · ');
    final small = TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: c.text2, height: 1.4);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            CategoryIconBox(category: detail.category, size: 42),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text),
                  ),
                  const SizedBox(height: 2),
                  Text(dateTimeLabel(bill.occurredAt), style: small),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Text(
              '$sign${formatCents(bill.amount, withSymbol: true)}',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800, color: c.text),
            ),
            Icon(Icons.chevron_right_rounded, size: 18, color: c.text2),
          ],
        ),
        if (facts.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Text(facts, style: small),
          ),
        if (detail.overCents > 0)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: CandyTag('待核对', background: c.warningTint, foreground: c.warningInk),
          ),
        if (bill.note.trim().isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              bill.note.trim(),
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: small,
            ),
          ),
        if (detail.attachments.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final (i, a) in detail.attachments.indexed)
                  GestureDetector(
                    key: ValueKey('bill-peek-image-$billId-$i'),
                    onTap: () => openImageViewer(
                      context,
                      attachments: detail.attachments,
                      mediaStore: media,
                      initialIndex: i,
                    ),
                    child: SizedBox(
                      width: 72,
                      height: 90,
                      child: ThumbImage(
                        file: media.thumbFile(a.thumbPath),
                        seed: a.sha256,
                        radius: 10,
                        iconSize: 24,
                      ),
                    ),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}
