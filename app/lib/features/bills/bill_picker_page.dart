import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/theme/app_colors.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../data/database/app_database.dart';
import '../../data/providers.dart';
import '../../data/repositories/bill_repository.dart';
import '../../data/repositories/models.dart';
import '../home/widgets/bill_card.dart';
import '../search/search_page.dart';

/// 从账本里挑账单：给主账单挑从账单（可以多选），或者给一笔账单挑它的主账单（只选一笔）。
/// 返回选中的账单编号；按返回键返回 null。
class BillPickerPage extends ConsumerStatefulWidget {
  const BillPickerPage({
    super.key,
    required this.title,
    required this.hint,
    required this.canPick,
    this.multiple = false,
    this.near,
    this.confirmLabel = '选好了',
  });

  final String title;

  /// 页面上方的一句话，说明在挑什么。
  final String hint;

  /// 哪些账单能挑；不能挑的不列出来。
  final bool Function(BillListItem item) canPick;
  final bool multiple;

  /// 没搜的时候，离这个时间近的排前面：关联的账单多半是前后脚记的。
  final DateTime? near;
  final String confirmLabel;

  @override
  ConsumerState<BillPickerPage> createState() => _BillPickerPageState();
}

class _BillPickerPageState extends ConsumerState<BillPickerPage> {
  final _queryCtrl = TextEditingController();
  String _query = '';
  final _picked = <int>{};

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

  List<BillListItem> _shown(List<BillListItem> all, List<Category> categories) {
    final able = [for (final it in all) if (widget.canPick(it)) it];
    if (_query.trim().isNotEmpty) return filterBills(able, categories, query: _query);
    final near = widget.near;
    if (near == null) return able;
    return able..sort((a, b) {
      final da = a.bill.occurredAt.difference(near).abs();
      final db = b.bill.occurredAt.difference(near).abs();
      return da.compareTo(db);
    });
  }

  void _tap(BillListItem item) {
    if (!widget.multiple) return Navigator.of(context).pop(<int>[item.bill.id]);
    setState(() => _picked.contains(item.bill.id) ? _picked.remove(item.bill.id) : _picked.add(item.bill.id));
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final resultAsync = ref.watch(allBillItemsProvider);
    final categories = ref.watch(categoriesProvider).value ?? const <Category>[];
    final items = _shown(resultAsync.value ?? const <BillListItem>[], categories);
    final byId = {for (final cat in categories) cat.id: cat};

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
                          widget.title,
                          style: TextStyle(fontSize: 17, fontWeight: FontWeight.w900, color: c.text),
                        ),
                      ),
                    ),
                    const SizedBox(width: 36),
                  ],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
                decoration: BoxDecoration(color: c.surface2, borderRadius: BorderRadius.circular(12)),
                child: Text(
                  widget.hint,
                  style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: c.text2, height: 1.45),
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
                        key: const ValueKey('bill-picker-search'),
                        controller: _queryCtrl,
                        onChanged: (v) => setState(() => _query = v),
                        style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: c.text),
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
                        child: CircularProgressIndicator(strokeWidth: 2.5, color: c.primary),
                      ),
                    )
                  : items.isEmpty
                  ? Center(
                      child: Text(
                        _query.trim().isEmpty ? '没有可以选的账单' : '没有找到匹配的账单',
                        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: c.text2),
                      ),
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                      itemCount: items.length,
                      itemBuilder: (context, index) {
                        final item = items[index];
                        return BillCard(
                          key: ValueKey('bill-pick-${item.bill.id}'),
                          showDate: true,
                          item: item,
                          categoryPath: _categoryPath(item, byId),
                          selected: _picked.contains(item.bill.id),
                          onTap: () => _tap(item),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
      bottomNavigationBar: !widget.multiple
          ? null
          : SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                child: FilledButton(
                  key: const ValueKey('bill-picker-confirm'),
                  onPressed: _picked.isEmpty ? null : () => Navigator.of(context).pop(_picked.toList()),
                  child: Text(
                    _picked.isEmpty ? '点账单来选' : '${widget.confirmLabel}（${_picked.length} 笔）',
                    style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w800),
                  ),
                ),
              ),
            ),
    );
  }
}
