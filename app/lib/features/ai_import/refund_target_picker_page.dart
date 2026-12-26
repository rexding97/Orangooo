import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../ai/ai_import_job.dart';
import '../../ai/bill_review.dart';
import '../../ai/refund_candidates.dart';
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

/// 退款退到一起核对的另一条 [draft]，或者已有的账单 [billId]；两个都没有就是这笔退款不记。
typedef RefundPick = ({AiDraftState? draft, int? billId, String title});

/// 给一笔退款选原账单；返回键返回 null。
class RefundTargetPickerPage extends ConsumerStatefulWidget {
  const RefundTargetPickerPage({
    super.key,
    required this.amountCents,
    required this.title,
    this.merchant = '',
    this.occurredAt,
    this.pending = const [],
    this.canSkip = true,
  });

  final int amountCents;
  final String title;
  final String merchant;
  final DateTime? occurredAt;

  /// 一起核对的、退得下这么多钱的几笔。
  final List<ReviewEntry> pending;
  final bool canSkip;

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

  Widget _pendingRow(AppColors c, ReviewEntry e) => Material(
    color: c.surface,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(14),
      side: BorderSide(color: c.border),
    ),
    clipBehavior: Clip.antiAlias,
    child: ListTile(
      key: ValueKey('ai-refund-pending-${e.job.id}-${e.job.drafts!.indexOf(e.draft)}'),
      dense: true,
      title: Text(
        e.title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800, color: c.text),
      ),
      subtitle: Text('这次一起核对的', style: TextStyle(fontSize: 11.5, color: c.text2)),
      trailing: Text(
        formatCents(e.draft.amountCents, withSymbol: true),
        style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800, color: c.text),
      ),
      onTap: () => Navigator.of(context).pop<RefundPick>((draft: e.draft, billId: null, title: e.title)),
    ),
  );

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
    final title = widget.title.trim().isEmpty ? '这笔' : widget.title.trim();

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
                    if (!widget.canSkip)
                      const SizedBox(width: 36)
                    else
                    TextButton(
                      key: const ValueKey('ai-refund-skip'),
                      onPressed: () => Navigator.of(context)
                          .pop<RefundPick>((draft: null, billId: null, title: '')),
                      child: Text(
                        '不记',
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
                  '$title 退款 ${formatCents(widget.amountCents, withSymbol: true)}，退的是哪一笔？',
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
            if (_query.trim().isEmpty)
              for (final e in widget.pending)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: _pendingRow(c, e),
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
                            _query.trim().isEmpty ? '没有够退这么多的账单' : '没有找到匹配的账单',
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
                              onTap: () => Navigator.of(context).pop<RefundPick>((
                                draft: null,
                                billId: item.bill.id,
                                title: billDisplayTitle(item.bill, item.category),
                              )),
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
