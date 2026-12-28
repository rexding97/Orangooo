import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/router/app_router.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/money.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../core/widgets/load_failure.dart';
import '../../data/database/app_database.dart';
import '../../data/database/tables.dart';
import '../../data/providers.dart';
import '../../data/repositories/budget_repository.dart';
import '../../data/repositories/models.dart';
import '../categories/category_grid_picker.dart';

/// 预算管理：月度 / 年度总预算 + 分类预算，实时对照本期净支出（扣退款、报销）。
class BudgetPage extends ConsumerStatefulWidget {
  const BudgetPage({super.key});

  @override
  ConsumerState<BudgetPage> createState() => _BudgetPageState();
}

class _BudgetPageState extends ConsumerState<BudgetPage> {
  BudgetPeriod _period = BudgetPeriod.monthly;

  void _back() {
    if (context.canPop()) {
      context.pop();
    } else {
      context.go(AppRoutes.settings);
    }
  }

  String _err(Object e) {
    var s = e.toString();
    for (final prefix in ['Bad state: ', 'Invalid argument(s): ', 'Exception: ']) {
      if (s.startsWith(prefix)) {
        s = s.substring(prefix.length);
        break;
      }
    }
    return s;
  }

  DateTime get _periodStart {
    final now = DateTime.now();
    return _period == BudgetPeriod.monthly
        ? DateTime(now.year, now.month)
        : DateTime(now.year);
  }

  DateTime get _periodEnd {
    final s = _periodStart;
    return _period == BudgetPeriod.monthly
        ? DateTime(s.year, s.month + 1)
        : DateTime(s.year + 1);
  }

  String get _periodLabel {
    final now = DateTime.now();
    return _period == BudgetPeriod.monthly
        ? '${now.year}年${now.month}月'
        : '${now.year}年';
  }

  String _categoryName(int? id, List<Category> categories) {
    if (id == null) return '总预算';
    for (final c in categories) {
      if (c.id == id) {
        if (c.parentId != null) {
          for (final p in categories) {
            if (p.id == c.parentId) return '${p.name} / ${c.name}';
          }
        }
        return c.name;
      }
    }
    return '已删除分类';
  }

  Future<int?> _askAmount({
    required String title,
    int? initialCents,
  }) async {
    final ctrl = TextEditingController(
      text: initialCents == null ? '' : formatCents(initialCents),
    );
    String? error;
    final result = await showDialog<int>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          final c = ctx.colors;
          void submit() {
            final cents = parseYuanToCents(ctrl.text);
            if (cents == null || cents <= 0) {
              setDialogState(() => error = '请输入正确的预算金额');
              return;
            }
            Navigator.of(ctx).pop(cents);
          }

          return AlertDialog(
            key: const ValueKey('budget-edit-dialog'),
            backgroundColor: c.surface,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            title: Text(
              title,
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text),
            ),
            content: TextField(
              key: const ValueKey('budget-amount-field'),
              controller: ctrl,
              autofocus: true,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: c.text),
              decoration: InputDecoration(
                hintText: '预算金额（元）',
                hintStyle: TextStyle(fontSize: 13, color: c.text2),
                prefixText: '¥ ',
                errorText: error,
              ),
              onSubmitted: (_) => submit(),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: Text('取消', style: TextStyle(color: c.text2)),
              ),
              TextButton(
                key: const ValueKey('budget-save'),
                onPressed: submit,
                child: Text('保存', style: TextStyle(color: c.pInk, fontWeight: FontWeight.w800)),
              ),
            ],
          );
        },
      ),
    );
    return result;
  }

  Future<void> _addBudget(List<Category> categories) async {
    final budgets = ref.read(budgetsProvider).value ?? const <Budget>[];
    final existingOverall =
        budgets.where((b) => b.categoryId == null && b.period == _period.name).firstOrNull;
    final choice = await showCandySheet<String>(
      context,
      builder: (ctx) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 8),
            child: Text(
              '添加${_period == BudgetPeriod.monthly ? '月度' : '年度'}预算',
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800, color: ctx.colors.text),
            ),
          ),
          _sheetRow(
            ctx,
            key: const ValueKey('budget-add-overall'),
            icon: Icons.savings_outlined,
            title: '总预算',
            subtitle: existingOverall == null ? '本期全部支出' : '已设置，点击修改',
            onTap: () => Navigator.of(ctx).pop(existingOverall == null ? 'overall' : 'edit-overall'),
          ),
          _sheetRow(
            ctx,
            key: const ValueKey('budget-add-category'),
            icon: Icons.category_outlined,
            title: '分类预算',
            subtitle: '给某个分类单独设预算',
            onTap: () => Navigator.of(ctx).pop('category'),
          ),
          const SizedBox(height: 6),
          _sheetRow(
            ctx,
            icon: Icons.close_rounded,
            title: '取消',
            onTap: () => Navigator.of(ctx).pop(),
          ),
        ],
      ),
    );
    if (!mounted || choice == null) return;
    if (choice == 'overall' || choice == 'edit-overall') {
      if (existingOverall != null) {
        await _editBudget(existingOverall, categories);
        return;
      }
      final cents = await _askAmount(title: '设置$_periodLabel总预算');
      if (cents == null || !mounted) return;
      try {
        final ledger = await ref.read(ledgerRepositoryProvider).getDefaultLedger();
        await ref.read(budgetRepositoryProvider).createBudget(
              ledgerId: ledger.id,
              categoryId: null,
              period: _period,
              amountCents: cents,
            );
        if (mounted) showAppSnack(context, '已设置总预算 ${formatCents(cents, withSymbol: true)}');
      } catch (e) {
        if (mounted) showAppSnack(context, '保存预算失败：${_err(e)}');
      }
      return;
    }
    if (choice == 'category') {
      final picked = await showCategoryPickSheet(
        context,
        title: '选择要设预算的分类',
        categories: categories,
        kind: CategoryKind.expense,
        confirmLabel: '下一步',
        keyPrefix: 'budget-pick-cat',
      );
      if (picked == null || !mounted) return;
      final existing = budgets
          .where((b) => b.categoryId == picked.id && b.period == _period.name)
          .firstOrNull;
      if (existing != null) {
        await _editBudget(existing, categories);
        return;
      }
      final cents = await _askAmount(
        title: '「${_categoryName(picked.id, categories)}」预算',
      );
      if (cents == null || !mounted) return;
      try {
        final ledger = await ref.read(ledgerRepositoryProvider).getDefaultLedger();
        await ref.read(budgetRepositoryProvider).createBudget(
              ledgerId: ledger.id,
              categoryId: picked.id,
              period: _period,
              amountCents: cents,
              colorSlot: budgets.length % 4,
            );
        if (mounted) {
          showAppSnack(
            context,
            '已设置「${_categoryName(picked.id, categories)}」预算 ${formatCents(cents, withSymbol: true)}',
          );
        }
      } catch (e) {
        if (mounted) showAppSnack(context, '保存预算失败：${_err(e)}');
      }
    }
  }

  Future<void> _editBudget(Budget budget, List<Category> categories) async {
    final cents = await _askAmount(
      title: '修改「${_categoryName(budget.categoryId, categories)}」预算',
      initialCents: budget.amount,
    );
    if (cents == null || !mounted) return;
    try {
      await ref.read(budgetRepositoryProvider).updateBudget(
            id: budget.id,
            categoryId: budget.categoryId,
            period: budgetPeriodFrom(budget.period),
            amountCents: cents,
            name: budget.name,
          );
      if (mounted) showAppSnack(context, '预算已更新为 ${formatCents(cents, withSymbol: true)}');
    } catch (e) {
      if (mounted) showAppSnack(context, '保存预算失败：${_err(e)}');
    }
  }

  Future<void> _deleteBudget(Budget budget, List<Category> categories) async {
    final c = context.colors;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: c.surface,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Text(
          '删除「${_categoryName(budget.categoryId, categories)}」预算？',
          style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text),
        ),
        content: Text(
          '删除后不再统计这项预算，已记的账不受影响。',
          style: TextStyle(fontSize: 12, color: c.text2, height: 1.5),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text('取消', style: TextStyle(color: c.text2)),
          ),
          TextButton(
            key: const ValueKey('budget-delete-confirm'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text('删除', style: TextStyle(color: c.dangerInk, fontWeight: FontWeight.w800)),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      await ref.read(budgetRepositoryProvider).deleteBudget(budget.id);
      if (mounted) showAppSnack(context, '已删除预算');
    } catch (e) {
      if (mounted) showAppSnack(context, '删除预算失败：${_err(e)}');
    }
  }

  Widget _sheetRow(
    BuildContext ctx, {
    Key? key,
    required IconData icon,
    required String title,
    String? subtitle,
    required VoidCallback onTap,
  }) {
    final c = ctx.colors;
    return InkWell(
      key: key,
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
        child: Row(
          children: [
            Container(
              width: 32,
              height: 32,
              decoration: BoxDecoration(color: c.surface2, borderRadius: BorderRadius.circular(10)),
              child: Icon(icon, size: 17, color: c.pInk),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800, color: c.text)),
                  if (subtitle != null) ...[
                    const SizedBox(height: 1),
                    Text(subtitle, style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w600, color: c.text2)),
                  ],
                ],
              ),
            ),
            Icon(Icons.chevron_right_rounded, size: 18, color: c.text2),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final budgetsAsync = ref.watch(budgetsProvider);
    final budgets = budgetsAsync.value ?? const <Budget>[];
    final categoriesAsync = ref.watch(categoriesProvider);
    final categories = categoriesAsync.value ?? const <Category>[];
    final failed = budgetsAsync.hasError || categoriesAsync.hasError;
    final ready = !failed && budgetsAsync.hasValue && categoriesAsync.hasValue;
    final billRepo = ref.watch(billRepositoryProvider);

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
                      onTap: _back,
                    ),
                    Expanded(
                      child: Center(
                        child: Text(
                          '预算管理',
                          style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: c.text),
                        ),
                      ),
                    ),
                    CandyPillButton(
                      key: const ValueKey('budget-add'),
                      label: '添加预算',
                      height: 30,
                      onTap: ready ? () => _addBudget(categories) : null,
                    ),
                  ],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 2, 16, 8),
              child: Container(
                height: 36,
                padding: const EdgeInsets.all(3),
                decoration: BoxDecoration(
                  color: c.surface2,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Row(
                  children: [
                    Expanded(child: _periodTab(c, BudgetPeriod.monthly, '月度预算')),
                    Expanded(child: _periodTab(c, BudgetPeriod.yearly, '年度预算')),
                  ],
                ),
              ),
            ),
            Expanded(
              child: failed
                  ? LoadFailure(
                      message: '预算或分类加载失败',
                      onRetry: () {
                        if (budgetsAsync.hasError) ref.invalidate(budgetsProvider);
                        if (categoriesAsync.hasError) ref.invalidate(categoriesProvider);
                      },
                    )
                  : !ready
                  ? const Center(child: CircularProgressIndicator())
                  : StreamBuilder<List<BillListItem>>(
                key: ValueKey(_period),
                stream: billRepo.watchBillList(
                  start: _periodStart,
                  end: _periodEnd,
                ),
                builder: (context, snap) {
                  if (snap.hasError) {
                    return LoadFailure(message: '预算支出加载失败', onRetry: () => setState(() {}));
                  }
                  if (!snap.hasData) return const Center(child: CircularProgressIndicator());
                  final items = snap.requireData;
                  final expenses = items.where((it) => it.bill.type == BillType.expense);
                  final periodBudgets =
                      budgets.where((b) => b.period == _period.name).toList();
                  final overall = periodBudgets.where((b) => b.categoryId == null).firstOrNull;
                  final catBudgets = periodBudgets.where((b) => b.categoryId != null).toList();
                  final overallSpent = budgetSpentCents(expenses, null, categories);
                  return ListView(
                    padding: const EdgeInsets.fromLTRB(16, 2, 16, 24),
                    children: [
                      _buildOverallCard(
                        c,
                        overall,
                        overallSpent,
                        categories,
                      ),
                      const SizedBox(height: 14),
                      Row(
                        children: [
                          Text(
                            '分类预算',
                            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: c.text),
                          ),
                          const SizedBox(width: 6),
                          Text(
                            '${catBudgets.length} 项',
                            style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: c.text2),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      if (catBudgets.isEmpty)
                        Container(
                          padding: const EdgeInsets.symmetric(vertical: 24, horizontal: 14),
                          decoration: BoxDecoration(
                            color: c.surface,
                            borderRadius: BorderRadius.circular(16),
                            border: Border.all(color: c.border),
                          ),
                          child: Text(
                            '还没有分类预算。点右上角「添加预算」给餐饮、购物等分类单独设上限。',
                            textAlign: TextAlign.center,
                            style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: c.text2, height: 1.5),
                          ),
                        )
                      else
                        for (final b in catBudgets)
                          _buildCategoryBudgetCard(
                            c,
                            b,
                            budgetSpentCents(expenses, b.categoryId, categories),
                            categories,
                          ),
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

  Widget _periodTab(AppColors c, BudgetPeriod period, String label) {
    final on = _period == period;
    return GestureDetector(
      key: ValueKey('budget-tab-${period.name}'),
      behavior: HitTestBehavior.opaque,
      onTap: () => setState(() => _period = period),
      child: Container(
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: on ? c.surface : Colors.transparent,
          borderRadius: BorderRadius.circular(999),
          boxShadow: on ? c.shadow1 : null,
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.w800,
            color: on ? c.text : c.text2,
          ),
        ),
      ),
    );
  }

  Widget _progressBar(AppColors c, double ratio, {bool danger = false}) {
    final r = ratio.clamp(0.0, 1.0);
    return ClipRRect(
      borderRadius: BorderRadius.circular(999),
      child: SizedBox(
        height: 8,
        child: Stack(
          children: [
            Container(color: c.surface2),
            FractionallySizedBox(
              widthFactor: r <= 0 ? 0.0 : r,
              child: Container(color: danger ? c.danger : c.primary),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildOverallCard(
    AppColors c,
    Budget? budget,
    int spent,
    List<Category> categories,
  ) {
    final amount = budget?.amount ?? 0;
    final remaining = amount - spent;
    final over = amount > 0 && remaining < 0;
    final ratio = amount <= 0 ? 0.0 : spent / amount;
    return Container(
      key: const ValueKey('budget-overall-card'),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [c.pTint2, c.surface],
        ),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: c.pLine.withValues(alpha: 0.6)),
        boxShadow: c.shadow1,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '$_periodLabel · ${_period == BudgetPeriod.monthly ? '月度' : '年度'}总预算',
                  style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: c.text2),
                ),
              ),
              if (budget != null)
                GestureDetector(
                  key: const ValueKey('budget-overall-edit'),
                  behavior: HitTestBehavior.opaque,
                  onTap: () => _editBudget(budget, categories),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                    child: Text(
                      '修改',
                      style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w800, color: c.pInk),
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 4),
          if (budget == null)
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '还没有设置${_period == BudgetPeriod.monthly ? '月度' : '年度'}总预算',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: c.text),
                ),
                const SizedBox(height: 4),
                Text(
                  '本期已支出 ${formatCents(spent, withSymbol: true)}',
                  style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: c.text2),
                ),
                const SizedBox(height: 8),
                GestureDetector(
                  key: const ValueKey('budget-set-overall'),
                  onTap: () => _addBudget(categories),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                    decoration: BoxDecoration(
                      color: c.primary,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      '设置总预算',
                      style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: c.onPrimary),
                    ),
                  ),
                ),
              ],
            )
          else ...[
            Text(
              formatCents(spent, withSymbol: true),
              key: const ValueKey('budget-overall-spent'),
              style: TextStyle(fontSize: 26, fontWeight: FontWeight.w900, color: c.text, height: 1.15),
            ),
            const SizedBox(height: 2),
            Text(
              '预算 ${formatCents(amount, withSymbol: true)} · ${over ? '已超支' : '剩余'} ${formatCents(remaining.abs(), withSymbol: true)}',
              key: const ValueKey('budget-overall-remaining'),
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w800,
                color: over ? c.dangerInk : c.pInk,
              ),
            ),
            const SizedBox(height: 8),
            _progressBar(c, ratio, danger: over),
            const SizedBox(height: 4),
            Text(
              '已用 ${(ratio * 100).clamp(0, 999).toStringAsFixed(0)}%',
              style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w700, color: c.text2),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildCategoryBudgetCard(
    AppColors c,
    Budget budget,
    int spent,
    List<Category> categories,
  ) {
    final amount = budget.amount;
    final remaining = amount - spent;
    final over = remaining < 0;
    final ratio = amount <= 0 ? 0.0 : spent / amount;
    final name = _categoryName(budget.categoryId, categories);
    return Container(
      key: ValueKey('budget-card-${budget.id}'),
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: c.border),
        boxShadow: c.shadow1,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 30,
                height: 30,
                decoration: BoxDecoration(color: c.c1Tint, borderRadius: BorderRadius.circular(9)),
                child: Icon(Icons.category_outlined, size: 16, color: c.pInk),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800, color: c.text),
                    ),
                    const SizedBox(height: 1),
                    Text(
                      '已花 ${formatCents(spent, withSymbol: true)} / 预算 ${formatCents(amount, withSymbol: true)}',
                      style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w600, color: c.text2),
                    ),
                  ],
                ),
              ),
              Text(
                '${over ? '超 ' : '剩 '}${formatCents(remaining.abs(), withSymbol: true)}',
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w800,
                  color: over ? c.dangerInk : c.pInk,
                ),
              ),
              IconButton(
                key: ValueKey('budget-delete-${budget.id}'),
                visualDensity: VisualDensity.compact,
                tooltip: '删除预算',
                onPressed: () => _deleteBudget(budget, categories),
                icon: Icon(Icons.delete_outline_rounded, size: 17, color: c.text2),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Padding(
            padding: const EdgeInsets.only(right: 4),
            child: _progressBar(c, ratio, danger: over),
          ),
        ],
      ),
    );
  }
}
