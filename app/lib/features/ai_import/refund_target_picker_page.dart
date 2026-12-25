import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/money.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../data/database/app_database.dart';
import '../../data/providers.dart';
import '../../data/repositories/bill_repository.dart';
import '../../data/repositories/models.dart';
import '../home/widgets/bill_card.dart';
import '../search/search_page.dart';
import 'refund_candidates.dart';

/// 为 `refund_of == null` 的退款草稿选一笔已有账单。
///
/// 返回选中的账单 id；[skipSentinel] 表示跳过这笔退款；`null`（返回键）表示放弃保存。
const int refundTargetSkip = -1;

class RefundTargetPickerPage extends ConsumerStatefulWidget {
  const RefundTargetPickerPage({
    super.key,
    required this.amountCents,
    required this.title,
    this.merchant = '',
    this.occurredAt,
  });

  final int amountCents;
  final String title;
  final String merchant;
  final DateTime? occurredAt;

  @override
  ConsumerState<RefundTargetPickerPage> createState() =>
      _RefundTargetPickerPageState();
}

class _RefundTargetPickerPageState
    extends ConsumerState<RefundTargetPickerPage> {
  final TextEditingController _queryCtrl = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _queryCtrl.dispose();
    super.dispose();
  }

  String _categoryPath(BillListItem item, Map<int, Category> byId) {
    final cat = item.category;
    if (cat == null) return '未分类';
    final parent = cat.parentId == null ? null : byId[cat.parentId];
    return parent == null ? cat.name : '${parent.name} / ${cat.name}';
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final resultAsync = ref.watch(allBillItemsProvider);
    final categories = ref.watch(categoriesProvider).value ?? const <Category>[];
    final all = resultAsync.value ?? const <BillListItem>[];
    final ranked = rankRefundTargets(
      all,
      amountCents: widget.amountCents,
      names: [widget.title, widget.merchant],
      at: widget.occurredAt,
    );
    final items = _query.trim().isNotEmpty
        ? filterBills(all, categories, query: _query)
        : [...ranked.likely, ...ranked.others];
    // 自己搜的时候照搜到的来，不再分「可能」和「其他」。
    final likely = _query.trim().isEmpty ? ranked.likely.length : 0;
    final byId = {for (final cat in categories) cat.id: cat};
    final title = widget.title.trim().isEmpty ? '退款草稿' : widget.title.trim();

    return Scaffold(
      backgroundColor: c.bg,
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: SizedBox(
                height: 46,
                child: Row(
                  children: [
                    CandyIconButton(
                      icon: Icons.chevron_left_rounded,
                      tooltip: '返回',
                      onTap: () => Navigator.of(context).pop(),
                    ),
                    Expanded(
                      child: Center(
                        child: Text(
                          '选择要退的账单',
                          style: TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w900,
                            color: c.text,
                          ),
                        ),
                      ),
                    ),
                    TextButton(
                      key: const ValueKey('ai-refund-skip'),
                      onPressed: () =>
                          Navigator.of(context).pop(refundTargetSkip),
                      child: Text(
                        '跳过',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w800,
                          color: c.pInk,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
                decoration: BoxDecoration(
                  color: c.warningTint,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Text(
                  '这笔退款草稿（${formatCents(widget.amountCents, withSymbol: true)} · $title）没找到同批次的原账单，请选一笔已有账单挂上去，或跳过不保存。',
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w700,
                    color: c.warningInk,
                    height: 1.45,
                  ),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Container(
                height: 38,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                decoration: BoxDecoration(
                  color: c.surface,
                  borderRadius: BorderRadius.circular(13),
                  border: Border.all(color: c.border),
                ),
                child: Row(
                  children: [
                    Icon(Icons.search_rounded, size: 18, color: c.text2),
                    const SizedBox(width: 6),
                    Expanded(
                      child: TextField(
                        key: const ValueKey('ai-refund-search-field'),
                        controller: _queryCtrl,
                        onChanged: (v) => setState(() => _query = v),
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: c.text,
                        ),
                        decoration: InputDecoration(
                          isDense: true,
                          border: InputBorder.none,
                          hintText: '搜商户、备注、分类、标签、账户、金额…',
                          hintStyle: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: c.text2.withValues(alpha: 0.8),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            Expanded(
              child: resultAsync.isLoading && items.isEmpty
                  ? Center(
                      child: SizedBox(
                        width: 24,
                        height: 24,
                        child: CircularProgressIndicator(
                          strokeWidth: 2.5,
                          color: c.primary,
                        ),
                      ),
                    )
                  : items.isEmpty
                      ? Center(
                          child: Text(
                            _query.trim().isEmpty ? '没有够退这么多的账单，可以跳过这笔' : '没有找到匹配的账单',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: c.text2,
                            ),
                          ),
                        )
                      : ListView.builder(
                          padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                          itemCount: items.length,
                          itemBuilder: (context, index) {
                            final item = items[index];
                            final card = BillCard(
                              key: ValueKey('ai-refund-pick-${item.bill.id}'),
                              showDate: true,
                              item: item,
                              categoryPath: _categoryPath(item, byId),
                              onTap: () =>
                                  Navigator.of(context).pop(item.bill.id),
                            );
                            final header = likely == 0
                                ? null
                                : index == 0
                                ? '可能是'
                                : index == likely
                                ? '其他账单'
                                : null;
                            if (header == null) return card;
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Padding(
                                  padding: const EdgeInsets.fromLTRB(2, 2, 2, 6),
                                  child: Text(
                                    header,
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w800,
                                      color: c.text2,
                                    ),
                                  ),
                                ),
                                card,
                              ],
                            );
                          },
                        ),
            ),
          ],
        ),
      ),
    );
  }
}
