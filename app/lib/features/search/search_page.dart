import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/utils/dates.dart';
import '../../core/router/app_router.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/format.dart';
import '../../core/utils/money.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../core/widgets/load_failure.dart';
import '../../data/database/app_database.dart';
import '../../data/database/tables.dart';
import '../../data/providers.dart';
import '../../data/repositories/bill_repository.dart';
import '../../data/repositories/models.dart';
import '../home/widgets/bill_card.dart';
import '../image_viewer/fullscreen_image_viewer.dart';

/// 整本账，搜索时只读一次，边输边在里面找；离开搜索页就放掉。
final allBillItemsProvider = StreamProvider.autoDispose<List<BillListItem>>(
  (ref) => ref.watch(billRepositoryProvider).watchAllItems(),
);

/// 搜索账单：按备注 / 商户 / 分类名 / 标签名 / 账户名 / 金额（23.5 匹配 ¥23.50），
/// 几个词用空格隔开；
/// 支持日期范围和收 / 支筛选；结果顶部显示笔数和支出、收入合计。
class SearchPage extends ConsumerStatefulWidget {
  const SearchPage({super.key, this.initialQuery = ''});

  final String initialQuery;

  @override
  ConsumerState<SearchPage> createState() => _SearchPageState();
}

class _SearchPageState extends ConsumerState<SearchPage> {
  late final TextEditingController _queryCtrl = TextEditingController(text: widget.initialQuery);
  late String _query = widget.initialQuery;
  BillType? _type;
  DateTime? _start;
  DateTime? _end;
  bool _monthOnly = false;

  /// 上次找的条件和结果：条件没变就不再找一遍。
  Object? _foundFor;
  List<BillListItem> _found = const [];
  MonthSummary _foundSummary = summarizeBillItems(const []);

  void _find(List<BillListItem> all, List<Category> categories, DateTime? start, DateTime? end) {
    final arg = (all, categories, _query.trim(), start, end, _type);
    if (arg == _foundFor) return;
    _foundFor = arg;
    _found = filterBills(all, categories, query: _query, start: start, end: end, type: _type);
    _foundSummary = summarizeBillItems(_found);
  }

  @override
  void dispose() {
    _queryCtrl.dispose();
    super.dispose();
  }

  void _back() {
    if (context.canPop()) {
      context.pop();
    } else {
      context.go(AppRoutes.home);
    }
  }

  DateTime _dayOnly(DateTime d) => DateTime(d.year, d.month, d.day);

  String _dateText(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  Future<void> _pickDate({required bool isStart}) async {
    final now = DateTime.now();
    final initial = isStart ? (_start ?? now) : (_end ?? _start ?? now);
    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
      helpText: isStart ? '选择开始日期' : '选择结束日期',
    );
    if (!mounted || picked == null) return;
    setState(() {
      _monthOnly = false;
      if (isStart) {
        _start = _dayOnly(picked);
        if (_end != null && _end!.isBefore(_start!)) _end = _start;
      } else {
        _end = _dayOnly(picked);
        if (_start != null && _end!.isBefore(_start!)) _start = _end;
      }
    });
  }

  void _clearDates() {
    setState(() {
      _monthOnly = false;
      _start = null;
      _end = null;
    });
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

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    DateTime? start;
    DateTime? end;
    if (_monthOnly) {
      final range = monthRange(DateTime.now());
      start = range.$1;
      end = range.$2;
    } else {
      start = _start;
      end = _end == null
          ? null
          : nextDay(_end!);
    }
    final resultAsync = ref.watch(allBillItemsProvider);
    final categoriesAsync = ref.watch(categoriesProvider);
    final categories = categoriesAsync.value ?? const <Category>[];
    final failed = resultAsync.hasError || categoriesAsync.hasError;
    final ready = !failed && resultAsync.hasValue && categoriesAsync.hasValue;
    _find(resultAsync.value ?? const [], categories, start, end);
    final items = _found;
    final summary = _foundSummary;
    final byId = {for (final cat in categories) cat.id: cat};
    final hasDateFilter = _monthOnly || _start != null || _end != null;

    return Scaffold(
      backgroundColor: c.bg,
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 4, 14, 6),
              child: Row(
                children: [
                  CandyIconButton(
                    icon: Icons.chevron_left_rounded,
                    tooltip: '返回',
                    onTap: _back,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Container(
                      height: 38,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      decoration: BoxDecoration(
                        color: c.surface,
                        borderRadius: BorderRadius.circular(13),
                        border: Border.all(color: c.border),
                        boxShadow: c.shadow1,
                      ),
                      child: Row(
                        children: [
                          Icon(Icons.search_rounded, size: 18, color: c.text2),
                          const SizedBox(width: 6),
                          Expanded(
                            child: TextField(
                              key: const ValueKey('search-field'),
                              controller: _queryCtrl,
                              // 从主页点搜索进来就是要打字：直接聚焦弹键盘。
                              autofocus: true,
                              onChanged: (v) => setState(() => _query = v),
                              textInputAction: TextInputAction.search,
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                                color: c.text,
                              ),
                              decoration: InputDecoration(
                                isDense: true,
                                border: InputBorder.none,
                                hintText: '搜备注、商户、分类、金额，可用空格隔开几个词',
                                hintStyle: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                  color: c.text2.withValues(alpha: 0.8),
                                ),
                              ),
                            ),
                          ),
                          if (_query.isNotEmpty)
                            GestureDetector(
                              key: const ValueKey('search-clear'),
                              behavior: HitTestBehavior.opaque,
                              onTap: () {
                                _queryCtrl.clear();
                                setState(() => _query = '');
                              },
                              child: Padding(
                                padding: const EdgeInsets.all(4),
                                child: Icon(
                                  Icons.cancel_rounded,
                                  size: 16,
                                  color: c.text2,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
              child: Wrap(
                spacing: 6,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  _SearchChip(
                    key: const ValueKey('search-type-all'),
                    label: '全部',
                    active: _type == null,
                    onTap: () => setState(() => _type = null),
                  ),
                  _SearchChip(
                    key: const ValueKey('search-type-expense'),
                    label: '支出',
                    active: _type == BillType.expense,
                    onTap: () => setState(() => _type = BillType.expense),
                  ),
                  _SearchChip(
                    key: const ValueKey('search-type-income'),
                    label: '收入',
                    active: _type == BillType.income,
                    onTap: () => setState(() => _type = BillType.income),
                  ),
                  Container(width: 1, height: 16, color: c.border),
                  _SearchChip(
                    key: const ValueKey('search-date-all'),
                    label: '全部日期',
                    active: !hasDateFilter,
                    onTap: _clearDates,
                  ),
                  _SearchChip(
                    key: const ValueKey('search-date-month'),
                    label: '本月',
                    active: _monthOnly,
                    onTap: () => setState(() {
                      _monthOnly = true;
                      _start = null;
                      _end = null;
                    }),
                  ),
                  _SearchChip(
                    key: const ValueKey('search-start-date'),
                    label: _start == null ? '开始日期' : _dateText(_start!),
                    active: _start != null,
                    onTap: () => _pickDate(isStart: true),
                  ),
                  _SearchChip(
                    key: const ValueKey('search-end-date'),
                    label: _end == null ? '结束日期' : _dateText(_end!),
                    active: _end != null,
                    onTap: () => _pickDate(isStart: false),
                  ),
                ],
              ),
            ),
            if (ready) Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 9,
                ),
                decoration: BoxDecoration(
                  color: c.surface,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: c.border),
                  boxShadow: c.shadow1,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '共 ${items.length} 笔',
                        key: const ValueKey('search-total-count'),
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w800,
                          color: c.text,
                        ),
                      ),
                    ),
                    _TotalStat(
                      label: '支出',
                      value: _money(summary.expenseNetCents),
                      valueKey: const ValueKey('search-total-expense'),
                      color: c.dangerInk,
                    ),
                    const SizedBox(width: 14),
                    _TotalStat(
                      label: '收入',
                      value: _money(summary.incomeCents),
                      valueKey: const ValueKey('search-total-income'),
                      color: c.successInk,
                    ),
                  ],
                ),
              ),
            ),
            Expanded(
              child: failed
                  ? LoadFailure(
                      message: '账单或分类加载失败',
                      onRetry: () {
                        if (resultAsync.hasError) ref.invalidate(allBillItemsProvider);
                        if (categoriesAsync.hasError) ref.invalidate(categoriesProvider);
                      },
                    )
                  : !ready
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
                      child: Text(
                        _query.trim().isEmpty && _type == null && !hasDateFilter
                            ? '还没有账单'
                            : '没有找到匹配的账单',
                        key: const ValueKey('search-empty'),
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: c.text2,
                        ),
                      ),
                    )
                  : ListView.builder(
                      // 往下翻结果时收起键盘，露出更多结果。
                      keyboardDismissBehavior:
                          ScrollViewKeyboardDismissBehavior.onDrag,
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                      itemCount: items.length,
                      itemBuilder: (context, index) {
                        final item = items[index];
                        return BillCard(
                          key: ValueKey('search-bill-${item.bill.id}'),
                          showDate: true,
                          item: item,
                          categoryPath: _categoryPath(item, byId),
                          onTap: () => context.push(
                            AppRoutes.billDetailPath(item.bill.id),
                          ),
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
          ],
        ),
      ),
    );
  }
}

class _SearchChip extends StatelessWidget {
  const _SearchChip({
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
    return Material(
      color: active ? c.text : c.surface,
      shape: StadiumBorder(side: BorderSide(color: active ? c.text : c.border)),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w700,
              color: active ? c.bg : c.text2,
            ),
          ),
        ),
      ),
    );
  }
}

class _TotalStat extends StatelessWidget {
  const _TotalStat({
    required this.label,
    required this.value,
    required this.valueKey,
    required this.color,
  });

  final String label;
  final String value;
  final Key valueKey;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          '$label ',
          style: TextStyle(
            fontSize: 10,
            fontWeight: FontWeight.w700,
            color: c.text2,
          ),
        ),
        Text(
          value,
          key: valueKey,
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w800,
            color: color,
          ),
        ),
      ],
    );
  }
}
