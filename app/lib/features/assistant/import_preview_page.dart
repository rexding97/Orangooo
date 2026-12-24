import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../ai/import/import_workspace.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/money.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../data/database/app_database.dart';
import '../../data/database/tables.dart';
import '../../data/providers.dart';
import '../categories/category_grid_picker.dart';
import '../ledgers/ledger_widgets.dart';
import '../ledgers/ledger_writable.dart';

/// 导入前逐笔看一遍：勾掉不要的、补上分类。返回 true 表示「就这样导入」。
class ImportPreviewPage extends ConsumerStatefulWidget {
  const ImportPreviewPage({super.key, required this.file});

  final ImportWorkspace file;

  @override
  ConsumerState<ImportPreviewPage> createState() => _ImportPreviewPageState();
}

enum _Tab { fresh, repeated, skipped }

class _ImportPreviewPageState extends ConsumerState<ImportPreviewPage> {
  _Tab _tab = _Tab.fresh;

  List<ImportedBill> _of(_Tab tab) => [
    for (final b in widget.file.bills)
      if (switch (tab) {
        _Tab.fresh => b.skip.isEmpty && b.duplicate.isEmpty,
        _Tab.repeated => b.skip.isEmpty && b.duplicate.isNotEmpty,
        _Tab.skipped => b.skip.isNotEmpty,
      })
        b,
  ]..sort((a, b) => b.time.compareTo(a.time));

  Future<void> _pickCategory(ImportedBill bill) async {
    final categories = ref.read(categoriesProvider).value ?? const <Category>[];
    final picked = await showCategoryPickSheet(
      context,
      title: '分类',
      subtitle: bill.title.isEmpty ? bill.merchant : bill.title,
      categories: categories,
      kind: bill.type == BillType.income ? CategoryKind.income : CategoryKind.expense,
      initialSelectedId: bill.categoryId,
      keyPrefix: 'import-category',
    );
    if (picked == null || !mounted) return;
    final parent = categories.where((c) => c.id == picked.parentId).firstOrNull;
    await widget.file.setCategory(
      bill,
      parent == null ? picked.name : '${parent.name}/${picked.name}',
    );
    if (mounted) setState(() {});
  }

  String _time(ImportedBill b) {
    final d = b.time;
    String two(int n) => n.toString().padLeft(2, '0');
    final day = '${d.year == DateTime.now().year ? '' : '${d.year}年'}${d.month}月${d.day}日';
    return b.dateOnly ? day : '$day ${two(d.hour)}:${two(d.minute)}';
  }

  @override
  Widget build(BuildContext context) {
    final readOnly = ref.watch(ledgerReadOnlyReasonProvider);
    final c = context.colors;
    final list = _of(_tab);
    final chosen = widget.file.chosen;
    final all = list.isNotEmpty && list.every((b) => b.selected);
    return Scaffold(
      backgroundColor: c.bg,
      body: SafeArea(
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
                      child: Text(
                        '导入预览',
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: c.text),
                      ),
                    ),
                    if (_tab == _Tab.skipped || list.isEmpty)
                      const SizedBox(width: 36)
                    else
                      TextButton(
                        key: const ValueKey('import-toggle-all'),
                        onPressed: () => setState(() {
                          for (final b in list) {
                            b.pick(!all);
                          }
                        }),
                        child: Text(all ? '全不选' : '全选'),
                      ),
                  ],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 2, 16, 8),
              child: Row(
                children: [
                  for (final (tab, label) in const [
                    (_Tab.fresh, '新账单'),
                    (_Tab.repeated, '已经有了'),
                    (_Tab.skipped, '不导入'),
                  ]) ...[
                    ChoiceChip(
                      key: ValueKey('import-tab-${tab.name}'),
                      label: Text('$label ${_of(tab).length}'),
                      labelStyle: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: tab == _tab ? c.pInk : c.text2,
                      ),
                      selected: tab == _tab,
                      showCheckmark: false,
                      selectedColor: c.primarySoft,
                      backgroundColor: c.surface,
                      side: BorderSide(color: tab == _tab ? c.pLine : c.border),
                      shape: const StadiumBorder(),
                      onSelected: (_) => setState(() => _tab = tab),
                    ),
                    const SizedBox(width: 6),
                  ],
                ],
              ),
            ),
            Expanded(
              child: list.isEmpty
                  ? Center(child: Text('这里没有账单', style: TextStyle(color: c.text2)))
                  : ListView.separated(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                      itemCount: list.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 8),
                      itemBuilder: (context, i) => _buildBill(c, list[i]),
                    ),
            ),
            if (readOnly != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
                child: NoticeBox(readOnly, tone: NoticeTone.warning),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 12),
              child: SizedBox(
                width: double.infinity,
                child: FilledButton(
                  key: const ValueKey('import-confirm'),
                  onPressed: chosen.isEmpty || readOnly != null ? null : () => Navigator.of(context).pop(true),
                  child: Text(chosen.isEmpty ? '一笔都没勾选' : '导入选中的 ${chosen.length} 笔'),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBill(AppColors c, ImportedBill b) {
    final skipped = b.skip.isNotEmpty;
    final income = b.type == BillType.income;
    final title = b.title.isNotEmpty ? b.title : (b.merchant.isNotEmpty ? b.merchant : '（没有标题）');
    final small = TextStyle(fontSize: 11, color: c.text2, height: 1.4);
    final extra = [
      if (b.refundCents > 0) '已退 ${formatCents(b.refundCents, withSymbol: true)}',
      if (b.originalCents > 0) '原价 ${formatCents(b.originalCents, withSymbol: true)}',
      if (b.reimburse == ReimburseStatus.done) '已报销 ${formatCents(b.reimbursedCents, withSymbol: true)}',
      if (b.reimburse == ReimburseStatus.pending) '待报销',
      if (b.images.isNotEmpty) '${b.images.length} 张图',
      for (final t in b.tagNames) '#$t',
    ].join(' · ');
    return Material(
      color: c.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: !skipped && b.selected ? c.pLine : c.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: ValueKey('import-bill-${b.index}'),
        onTap: skipped ? null : () => setState(() => b.pick(!b.selected)),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(4, 8, 12, 9),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: 38,
                child: skipped
                    ? Icon(Icons.block_rounded, size: 18, color: c.text2)
                    : Icon(
                        b.selected ? Icons.check_circle_rounded : Icons.circle_outlined,
                        size: 20,
                        color: b.selected ? c.primary : c.text2,
                      ),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w800,
                              color: skipped ? c.text2 : c.text,
                            ),
                          ),
                        ),
                        if (b.amountCents > 0)
                          Text(
                            '${income ? '+' : '-'}${formatCents(b.amountCents, withSymbol: true)}',
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w800,
                              color: skipped ? c.text2 : (income ? c.successInk : c.text),
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    if (skipped)
                      Text('第 ${b.row} 行 · ${b.skip}', style: small)
                    else ...[
                      Text(
                        [
                          _time(b),
                          if (b.merchant.isNotEmpty && b.merchant != title) b.merchant,
                          b.accountName ?? '没写账户',
                          ?b.memberName,
                        ].join(' · '),
                        style: small,
                      ),
                      if (extra.isNotEmpty) Text(extra, style: small),
                      if (b.amountUnclear)
                        Text(
                          '金额和原表第 ${b.row} 行对不上，核对一下',
                          style: small.copyWith(color: c.warningInk),
                        ),
                      if (b.duplicate.isNotEmpty)
                        Text(b.duplicate, style: small.copyWith(color: c.warningInk)),
                      const SizedBox(height: 5),
                      InkWell(
                        key: ValueKey('import-category-${b.index}'),
                        borderRadius: BorderRadius.circular(999),
                        onTap: () => _pickCategory(b),
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                          decoration: BoxDecoration(
                            color: b.categoryId == null ? c.warningTint : c.surface2,
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Text(
                            b.categoryPath ?? '还没分类，点这里选',
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                              color: b.categoryId == null ? c.warningInk : c.text,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
