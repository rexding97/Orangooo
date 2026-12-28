import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/router/app_router.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/format.dart';
import '../../core/utils/money.dart';
import '../../core/widgets/load_failure.dart';
import '../../data/database/app_database.dart';
import '../../data/providers.dart';
import '../../data/repositories/models.dart';
import '../home/widgets/bill_card.dart';
import '../image_viewer/fullscreen_image_viewer.dart';

typedef CollectionBillsArg = ({
  DateTime start,
  DateTime end,
  int? tagId,
  int? accountId,
});

/// 账单集合（按标签 / 按账户）的账单列表；列表按时间倒序。
final collectionBillsProvider = StreamProvider.autoDispose
    .family<List<BillListItem>, CollectionBillsArg>(
      (ref, arg) => ref
          .watch(billRepositoryProvider)
          .watchBillList(
            start: arg.start,
            end: arg.end,
            tagId: arg.tagId,
            accountId: arg.accountId,
          ),
    );

/// 标签详情 / 账户详情共用：概览（支出、收入、结余，净额口径与主页一致）
/// + 「本月 / 全部」切换 + 账单列表。
class BillCollectionView extends ConsumerStatefulWidget {
  const BillCollectionView({
    super.key,
    this.tagId,
    this.accountId,
    this.emptyText = '这个范围内还没有账单',
  }) : assert(tagId != null || accountId != null);

  final int? tagId;
  final int? accountId;
  final String emptyText;

  @override
  ConsumerState<BillCollectionView> createState() => _BillCollectionViewState();
}

class _BillCollectionViewState extends ConsumerState<BillCollectionView> {
  List<BillListItem> _shown = const [];
  bool _allTime = false;

  /// 同一个组件换了标签或账户：上一个的明细不能留着占位。
  @override
  void didUpdateWidget(BillCollectionView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.tagId != widget.tagId || oldWidget.accountId != widget.accountId) _shown = const [];
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final now = DateTime.now();
    final month = monthRange(now);
    final start = _allTime ? DateTime(2000, 1, 1) : month.$1;
    final end = _allTime ? DateTime(2101, 1, 1) : month.$2;
    final arg = (
      start: start,
      end: end,
      tagId: widget.tagId,
      accountId: widget.accountId,
    );
    final billsAsync = ref.watch(collectionBillsProvider(arg));
    // 切「本月 / 全部」时新的一份读好之前先留着原来的，不闪一下 0 笔。
    final pending = billsAsync.isLoading && !billsAsync.hasValue;
    final items = _shown = billsAsync.hasError ? const [] : billsAsync.value ?? (pending ? _shown : const []);
    final ready = !billsAsync.hasError && !pending;
    final summary = summarizeBillItems(items);
    final categories =
        ref.watch(categoriesProvider).value ?? const <Category>[];
    final categoryById = {for (final cat in categories) cat.id: cat};

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
          child: Row(
            children: [
              Container(
                height: 32,
                padding: const EdgeInsets.all(3),
                decoration: BoxDecoration(
                  color: c.surface2,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _RangeButton(
                      key: const ValueKey('collection-range-month'),
                      label: '本月',
                      active: !_allTime,
                      onTap: () => setState(() => _allTime = false),
                    ),
                    _RangeButton(
                      key: const ValueKey('collection-range-all'),
                      label: '全部',
                      active: _allTime,
                      onTap: () => setState(() => _allTime = true),
                    ),
                  ],
                ),
              ),
              const Spacer(),
              Text(
                ready ? '共 ${items.length} 笔' : (pending ? '更新中…' : ''),
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w700,
                  color: c.text2,
                ),
              ),
            ],
          ),
        ),
        if (ready) Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
            decoration: BoxDecoration(
              color: c.surface,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: c.border),
              boxShadow: c.shadow1,
            ),
            child: Row(
              children: [
                Expanded(
                  child: _OverviewStat(
                    label: '支出',
                    value: _money(summary.expenseNetCents),
                    color: c.dangerInk,
                    valueKey: const ValueKey('collection-expense'),
                  ),
                ),
                Container(width: 1, height: 26, color: c.border),
                Expanded(
                  child: _OverviewStat(
                    label: '收入',
                    value: _money(summary.incomeCents),
                    color: c.successInk,
                    valueKey: const ValueKey('collection-income'),
                  ),
                ),
                Container(width: 1, height: 26, color: c.border),
                Expanded(
                  child: _OverviewStat(
                    label: '结余',
                    value: _money(summary.balanceCents),
                    color: c.pInk,
                    valueKey: const ValueKey('collection-balance'),
                  ),
                ),
              ],
            ),
          ),
        ),
        Expanded(
          child: billsAsync.hasError
              ? LoadFailure(
                  message: '账单加载失败',
                  onRetry: () => ref.invalidate(collectionBillsProvider(arg)),
                )
              : items.isEmpty && billsAsync.isLoading
              ? Center(
                  child: SizedBox(
                    width: 26,
                    height: 26,
                    child: CircularProgressIndicator(
                      strokeWidth: 3,
                      color: c.primary,
                    ),
                  ),
                )
              : items.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(
                      widget.emptyText,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: c.text2,
                      ),
                    ),
                  ),
                )
              : IgnorePointer(
                  ignoring: pending,
                  child: ListView.builder(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                    itemCount: items.length,
                    itemBuilder: (context, index) {
                      final item = items[index];
                      return BillCard(
                        key: ValueKey('collection-bill-${item.bill.id}'),
                        showDate: true,
                        item: item,
                        categoryPath: _categoryPath(item, categoryById),
                        onTap: () =>
                            context.push(AppRoutes.billDetailPath(item.bill.id)),
                        onThumbTap: (i) => openImageViewer(
                          context,
                          attachments: item.attachments,
                          mediaStore: ref.read(mediaStoreProvider),
                          initialIndex: i,
                        ),
                      );
                    },
                  ),
                ),
        ),
      ],
    );
  }

  String _money(int cents) {
    if (cents < 0) return '-${formatCents(cents.abs(), withSymbol: true)}';
    return formatCents(cents, withSymbol: true);
  }

  String _categoryPath(BillListItem item, Map<int, Category> byId) {
    final cat = item.category;
    if (cat == null) return '未分类';
    final parent = cat.parentId == null ? null : byId[cat.parentId];
    return parent == null ? cat.name : '${parent.name} / ${cat.name}';
  }
}

class _RangeButton extends StatelessWidget {
  const _RangeButton({
    super.key,
    required this.label,
    required this.active,
    required this.onTap,
  });

  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        alignment: Alignment.center,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        decoration: BoxDecoration(
          color: active ? c.surface : Colors.transparent,
          borderRadius: BorderRadius.circular(999),
          boxShadow: active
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
            fontSize: 11,
            fontWeight: FontWeight.w800,
            color: active ? c.text : c.text2,
          ),
        ),
      ),
    );
  }
}

class _OverviewStat extends StatelessWidget {
  const _OverviewStat({
    required this.label,
    required this.value,
    required this.color,
    required this.valueKey,
  });

  final String label;
  final String value;
  final Color color;
  final Key valueKey;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Column(
      children: [
        Text(
          label,
          style: TextStyle(
            fontSize: 10,
            fontWeight: FontWeight.w700,
            color: c.text2,
          ),
        ),
        const SizedBox(height: 3),
        FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            value,
            key: valueKey,
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w800,
              color: color,
            ),
          ),
        ),
      ],
    );
  }
}
