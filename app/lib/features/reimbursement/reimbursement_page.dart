import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/router/app_router.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/money.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../core/widgets/load_failure.dart';
import '../../data/database/tables.dart';
import '../../data/providers.dart';
import '../../data/repositories/models.dart';
import '../home/widgets/bill_card.dart';
import '../reimburse/reimburse_editor.dart';

enum _ReimburseFilter { all, pending, done }

/// 报销管理：汇总待报销 / 已报销金额，统一列表跟踪，可快速标记已报销 / 改回待报销。
class ReimbursementPage extends ConsumerStatefulWidget {
  const ReimbursementPage({super.key});

  @override
  ConsumerState<ReimbursementPage> createState() => _ReimbursementPageState();
}

class _ReimbursementPageState extends ConsumerState<ReimbursementPage> {
  _ReimburseFilter _filter = _ReimburseFilter.pending;

  void _back() {
    if (context.canPop()) {
      context.pop();
    } else {
      context.go(AppRoutes.settings);
    }
  }

  String _money(int cents) =>
      cents < 0 ? '-${formatCents(-cents, withSymbol: true)}' : formatCents(cents, withSymbol: true);

  String _date(DateTime d) => '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  Future<void> _editReimburse(BillListItem item, {ReimburseStatus? presetStatus}) async {
    final bill = item.bill;
    final draft = await showReimburseEditor(
      context,
      billAmountCents: bill.amount,
      refundedCents: item.refundedCents,
      initialStatus: presetStatus ?? bill.reimburseStatus,
      initialAmountCents: bill.reimbursedAmount,
      initialDate: bill.reimbursedAt,
      initialNote: bill.reimburseNote,
    );
    if (draft == null || !mounted) return;
    try {
      final done = draft.status == ReimburseStatus.done;
      await ref.read(billRepositoryProvider).updateReimbursement(
            billId: bill.id,
            status: draft.status,
            reimbursedCents: done ? draft.amountCents : null,
            reimbursedAt: done ? draft.reimbursedAt : null,
            reimburseNote: done ? draft.note : '',
          );
      if (mounted) {
        showAppSnack(
          context,
          draft.status == ReimburseStatus.done
              ? '已报销 ${formatCents(draft.amountCents, withSymbol: true)}'
              : (draft.status == ReimburseStatus.pending ? '已改为待报销' : '已取消报销'),
        );
      }
    } on ArgumentError catch (e) {
      if (mounted) showAppSnack(context, '保存失败：${e.message}');
    } catch (e) {
      if (mounted) showAppSnack(context, '保存失败：$e');
    }
  }

  Future<void> _quickStatus(BillListItem item, ReimburseStatus status) async {
    try {
      await ref.read(billRepositoryProvider).updateReimbursement(
            billId: item.bill.id,
            status: status,
            reimbursedCents: null,
            reimbursedAt: null,
            reimburseNote: '',
          );
      if (mounted) {
        showAppSnack(context, status == ReimburseStatus.pending ? '已改回待报销' : '已取消报销');
      }
    } catch (e) {
      if (mounted) showAppSnack(context, '操作失败：$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final repo = ref.watch(billRepositoryProvider);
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
                          '报销管理',
                          style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: c.text),
                        ),
                      ),
                    ),
                    const SizedBox(width: 36),
                  ],
                ),
              ),
            ),
            Expanded(
              child: StreamBuilder<List<BillListItem>>(
                stream: repo.watchReimbursementItems(),
                builder: (context, snap) {
                  if (snap.hasError) {
                    return LoadFailure(message: '报销记录加载失败', onRetry: () => setState(() {}));
                  }
                  if (!snap.hasData) return const Center(child: CircularProgressIndicator());
                  final all = snap.requireData;
                  final pending = all.where((it) => it.bill.reimburseStatus == ReimburseStatus.pending).toList();
                  final done = all.where((it) => it.bill.reimburseStatus == ReimburseStatus.done).toList();
                  final pendingTotal = pending.fold<int>(0, (s, it) => s + it.bill.amount);
                  final doneTotal = done.fold<int>(0, (s, it) => s + it.reimbursedCents);
                  final items = switch (_filter) {
                    _ReimburseFilter.all => all,
                    _ReimburseFilter.pending => pending,
                    _ReimburseFilter.done => done,
                  };
                  return ListView(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                    children: [
                      Container(
                        key: const ValueKey('reimburse-summary'),
                        padding: const EdgeInsets.fromLTRB(16, 13, 16, 13),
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
                        child: Row(
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    '待报销 · ${pending.length} 笔',
                                    style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: c.text2),
                                  ),
                                  const SizedBox(height: 3),
                                  FittedBox(
                                    fit: BoxFit.scaleDown,
                                    alignment: Alignment.centerLeft,
                                    child: Text(
                                      _money(pendingTotal),
                                      key: const ValueKey('reimburse-pending-total'),
                                      style: TextStyle(fontSize: 22, fontWeight: FontWeight.w900, color: c.text),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            Container(width: 1, height: 36, color: c.lineSoft),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    '已报销 · ${done.length} 笔',
                                    style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: c.text2),
                                  ),
                                  const SizedBox(height: 3),
                                  FittedBox(
                                    fit: BoxFit.scaleDown,
                                    alignment: Alignment.centerLeft,
                                    child: Text(
                                      _money(doneTotal),
                                      key: const ValueKey('reimburse-done-total'),
                                      style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800, color: c.successInk),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          for (final (f, label) in const [
                            (_ReimburseFilter.pending, '待报销'),
                            (_ReimburseFilter.done, '已报销'),
                            (_ReimburseFilter.all, '全部'),
                          ])
                            Padding(
                              padding: const EdgeInsets.only(right: 6),
                              child: ChoiceChip(
                                key: ValueKey('reimburse-tab-${f.name}'),
                                label: Text(
                                  f == _ReimburseFilter.pending
                                      ? '$label ${pending.length}'
                                      : (f == _ReimburseFilter.done ? '$label ${done.length}' : '$label ${all.length}'),
                                ),
                                selected: _filter == f,
                                onSelected: (_) => setState(() => _filter = f),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      if (items.isEmpty)
                        Container(
                          padding: const EdgeInsets.symmetric(vertical: 30, horizontal: 16),
                          decoration: BoxDecoration(
                            color: c.surface,
                            borderRadius: BorderRadius.circular(16),
                            border: Border.all(color: c.border),
                          ),
                          child: Text(
                            _filter == _ReimburseFilter.pending
                                ? '没有待报销的账单。\n在记一笔或账单详情里把账单设为「待报销」后会出现在这里。'
                                : '这里还没有报销记录',
                            textAlign: TextAlign.center,
                            style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: c.text2, height: 1.55),
                          ),
                        )
                      else
                        for (final item in items) _buildCard(c, item),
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

  Widget _buildCard(AppColors c, BillListItem item) {
    final bill = item.bill;
    final pending = bill.reimburseStatus == ReimburseStatus.pending;
    final title = billDisplayTitle(bill, item.category);
    final catName = item.category?.name ?? '未分类';
    final note = bill.note.trim();
    return Container(
      key: ValueKey('reimburse-card-${bill.id}'),
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: c.border),
        boxShadow: c.shadow1,
      ),
      child: InkWell(
        onTap: () => context.push(AppRoutes.billDetailPath(bill.id)),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                CategoryIconBox(category: item.category, size: 36),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w800, color: c.text),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '$catName · ${_date(bill.occurredAt)}${note.isEmpty ? '' : ' · $note'}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: c.text2),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Text(
                      _money(bill.amount),
                      style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800, color: c.text),
                    ),
                    const SizedBox(height: 2),
                    CandyTag(
                      pending ? '待报销' : '已报销',
                      background: pending ? c.c3Tint : c.successTint,
                    ),
                  ],
                ),
              ],
            ),
            if (!pending) ...[
              const SizedBox(height: 6),
              Text(
                '已报销 ${_money(item.reimbursedCents)}'
                '${bill.reimbursedAt == null ? '' : ' · ${_date(bill.reimbursedAt!)}'}'
                '${bill.reimburseNote.trim().isEmpty ? '' : ' · ${bill.reimburseNote.trim()}'}',
                key: ValueKey('reimburse-card-done-text-${bill.id}'),
                style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: c.successInk),
              ),
            ],
            const SizedBox(height: 8),
            Row(
              children: [
                if (pending) ...[
                  _actionButton(
                    c,
                    key: ValueKey('reimburse-done-action-${bill.id}'),
                    label: '设为已报销',
                    filled: true,
                    onTap: () => _editReimburse(item, presetStatus: ReimburseStatus.done),
                  ),
                  const SizedBox(width: 6),
                  _actionButton(
                    c,
                    key: ValueKey('reimburse-cancel-action-${bill.id}'),
                    label: '不报了',
                    filled: false,
                    onTap: () => _quickStatus(item, ReimburseStatus.none),
                  ),
                ] else ...[
                  _actionButton(
                    c,
                    key: ValueKey('reimburse-edit-action-${bill.id}'),
                    label: '修改报销',
                    filled: true,
                    onTap: () => _editReimburse(item),
                  ),
                  const SizedBox(width: 6),
                  _actionButton(
                    c,
                    key: ValueKey('reimburse-pending-action-${bill.id}'),
                    label: '改回待报销',
                    filled: false,
                    onTap: () => _quickStatus(item, ReimburseStatus.pending),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _actionButton(
    AppColors c, {
    required Key key,
    required String label,
    required bool filled,
    required VoidCallback onTap,
  }) {
    return InkWell(
      key: key,
      onTap: onTap,
      borderRadius: BorderRadius.circular(999),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: filled ? c.primarySoft : c.surface2,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: filled ? c.pLine : c.border),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 10.5,
            fontWeight: FontWeight.w800,
            color: filled ? c.pInk : c.text2,
          ),
        ),
      ),
    );
  }
}
