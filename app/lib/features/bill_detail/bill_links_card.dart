import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/router/app_router.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/format.dart';
import '../../core/utils/money.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../data/database/tables.dart';
import '../../data/providers.dart';
import '../../data/repositories/bill_repository.dart';
import '../../data/repositories/models.dart';
import '../bills/bill_picker_page.dart';
import '../ledgers/ledger_writable.dart';
import 'bill_detail_providers.dart';

/// 主账单连同从账单的合计怎么说。[net] 和主账单同方向为正，见 [BillListItem.groupNetCents]。
String billGroupTotalLabel(BillType mainType, int net) {
  final money = formatCents(net.abs(), withSymbol: true);
  final spending = (mainType == BillType.income) != (net >= 0);
  if (net >= 0) return spending ? '连同从账单一共花了 $money' : '连同从账单一共收入 $money';
  return spending ? '从账单花的比这笔收的多，净支出 $money' : '从账单收回来的比这笔花的多，净收入 $money';
}

/// 详情页里的两张卡片：这笔计不计入收支；它是主账单、从账单，还是没有关联。
class BillLinksCard extends ConsumerWidget {
  const BillLinksCard({super.key, required this.billId});

  final int billId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final links = ref.watch(billLinksProvider(billId)).value;
    if (links == null) return const SizedBox.shrink();
    final writable = ref.watch(ledgerReadOnlyReasonProvider) == null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 转账本来就不算收支，没有这一项。
        if (links.self.bill.type != BillType.transfer) _CountingCard(item: links.self, writable: writable),
        _LinksCard(links: links, writable: writable),
      ],
    );
  }
}

Widget _card(AppColors c, {required List<Widget> children}) => Container(
  margin: const EdgeInsets.fromLTRB(16, 9, 16, 0),
  padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
  decoration: BoxDecoration(
    color: c.surface,
    borderRadius: BorderRadius.circular(18),
    border: Border.all(color: c.border),
    boxShadow: c.shadow1,
  ),
  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: children),
);

/// 窄屏加大字号时一行放不下，按钮自己换到下一行。
Widget _heading(AppColors c, String title, {Widget? tag, Widget? action}) => Wrap(
  alignment: WrapAlignment.spaceBetween,
  crossAxisAlignment: WrapCrossAlignment.center,
  spacing: 6,
  children: [
    Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(width: 7, height: 7, decoration: BoxDecoration(color: c.primary, shape: BoxShape.circle)),
        const SizedBox(width: 6),
        Text(title, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800, color: c.text)),
        if (tag != null) ...[const SizedBox(width: 7), Flexible(child: tag)],
      ],
    ),
    ?action,
  ],
);

Widget _action(AppColors c, String key, String label, VoidCallback? onTap) => TextButton(
  key: ValueKey(key),
  onPressed: onTap,
  style: TextButton.styleFrom(
    minimumSize: const Size(0, 28),
    padding: const EdgeInsets.symmetric(horizontal: 8),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
  ),
  child: Text(
    label,
    style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w800, color: onTap == null ? c.text2 : c.pInk),
  ),
);

Widget _note(AppColors c, String text, {Key? key}) => Padding(
  padding: const EdgeInsets.only(top: 3),
  child: Text(text, key: key, style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: c.text2, height: 1.45)),
);

class _CountingCard extends ConsumerWidget {
  const _CountingCard({required this.item, required this.writable});

  final BillListItem item;
  final bool writable;

  Future<void> _toggle(BuildContext context, WidgetRef ref) async {
    final repo = ref.read(billRepositoryProvider);
    final to = item.counted;
    final messenger = ScaffoldMessenger.of(context);
    try {
      final changed = await repo.setExcluded([item.bill.id], to);
      if (!context.mounted || changed.isEmpty) return;
      showAppSnack(
        context,
        to ? '好，这笔不算进收支了' : '好，这笔照常计入收支',
        actionLabel: '撤销',
        onAction: () async {
          try {
            await repo.setExcluded(changed, !to);
          } catch (_) {
            if (messenger.mounted) messenger.showSnackBar(const SnackBar(content: Text('撤销失败，请到账单里改回来')));
          }
        },
      );
    } catch (e) {
      if (context.mounted) showAppSnack(context, '修改失败：$e');
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final counted = item.counted;
    return _card(
      c,
      children: [
        _heading(
          c,
          '计入收支',
          tag: CandyTag(
            counted ? '照常计入' : '不计入收支',
            key: const ValueKey('bill-detail-counting'),
            background: counted ? c.successTint : c.surface2,
          ),
          action: _action(
            c,
            'bill-detail-counting-toggle',
            counted ? '改成不计入' : '改回计入',
            writable ? () => _toggle(context, ref) : null,
          ),
        ),
        if (!counted) _note(c, '这笔照常留在账本里、能搜到，只是不算进支出、收入、预算和统计。'),
      ],
    );
  }
}

class _LinksCard extends ConsumerWidget {
  const _LinksCard({required this.links, required this.writable});

  final BillLinks links;
  final bool writable;

  BillListItem get _self => links.self;

  Future<void> _run(
    BuildContext context,
    WidgetRef ref,
    Future<Map<int, String?>> Function(BillRepository repo) change,
    String done,
  ) async {
    final repo = ref.read(billRepositoryProvider);
    final messenger = ScaffoldMessenger.of(context);
    try {
      final before = await change(repo);
      if (!context.mounted || before.isEmpty) return;
      showAppSnack(
        context,
        done,
        actionLabel: '撤销',
        onAction: () async {
          try {
            await repo.setMainUuids(before);
          } catch (_) {
            if (messenger.mounted) messenger.showSnackBar(const SnackBar(content: Text('撤销失败，请到账单里改回来')));
          }
        },
      );
    } on BillLinkError catch (e) {
      if (context.mounted) showAppSnack(context, e.message);
    } catch (e) {
      if (context.mounted) showAppSnack(context, '修改失败：$e');
    }
  }

  Future<List<int>?> _pick(BuildContext context, {required bool subs}) => Navigator.of(context).push<List<int>>(
    MaterialPageRoute(
      builder: (_) => BillPickerPage(
        title: subs ? '选从账单' : '选主账单',
        hint: subs
            ? '选出跟「${billDisplayTitle(_self.bill, _self.category)}」是一回事的账单，比如同一次出门的打车和门票、别人转回来的钱。它们各自照常计入收支。'
            : '把「${billDisplayTitle(_self.bill, _self.category)}」挂到哪笔主账单下面？',
        multiple: subs,
        near: _self.bill.occurredAt,
        confirmLabel: '关联',
        // 只有一层：带着从账单的不能再当从账单，从账单不能当主账单。
        canPick: (it) => it.bill.id != _self.bill.id && (subs ? !it.isMain : !it.isSub),
      ),
    ),
  );

  Future<void> _addSubs(BuildContext context, WidgetRef ref) async {
    final picked = await _pick(context, subs: true);
    if (picked == null || picked.isEmpty || !context.mounted) return;
    await _run(context, ref, (repo) => repo.linkSubBills(_self.bill.id, picked), '关联了 ${picked.length} 笔从账单');
  }

  Future<void> _setMain(BuildContext context, WidgetRef ref) async {
    final picked = await _pick(context, subs: false);
    if (picked == null || picked.isEmpty || !context.mounted) return;
    await _run(context, ref, (repo) => repo.linkSubBills(picked.single, [_self.bill.id]), '挂到主账单下面了');
  }

  Future<void> _choose(BuildContext context, WidgetRef ref) async {
    final c = context.colors;
    Widget row(BuildContext ctx, String key, IconData icon, String title, String about, String value) => InkWell(
      key: ValueKey(key),
      borderRadius: BorderRadius.circular(12),
      onTap: () => Navigator.of(ctx).pop(value),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 6),
        child: Row(
          children: [
            Container(
              width: 34,
              height: 34,
              decoration: BoxDecoration(color: c.surface2, borderRadius: BorderRadius.circular(11)),
              child: Icon(icon, size: 18, color: c.text),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: c.text)),
                  Text(about, style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: c.text2)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
    final what = await showCandySheet<String>(
      context,
      builder: (ctx) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text('主从账单', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: c.text)),
          ),
          row(ctx, 'bill-link-as-main', Icons.account_tree_outlined, '这笔当主账单', '给它挑几笔从账单', 'main'),
          row(ctx, 'bill-link-as-sub', Icons.subdirectory_arrow_right_rounded, '这笔当从账单', '挂到另一笔主账单下面', 'sub'),
        ],
      ),
    );
    if (!context.mounted) return;
    if (what == 'main') return _addSubs(context, ref);
    if (what == 'sub') return _setMain(context, ref);
  }

  Widget _subRow(BuildContext context, WidgetRef ref, AppColors c, BillListItem sub) {
    final income = sub.bill.type == BillType.income;
    final amount = '${income ? '+' : sub.bill.type == BillType.expense ? '-' : ''}'
        '${formatCents(sub.netAmountCents, withSymbol: true)}';
    return InkWell(
      key: ValueKey('bill-sub-${sub.bill.id}'),
      borderRadius: BorderRadius.circular(10),
      onTap: () => context.push(AppRoutes.billDetailPath(sub.bill.id)),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 5),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    billDisplayTitle(sub.bill, sub.category),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: c.text),
                  ),
                  Text(
                    '${fullDateLabel(sub.bill.occurredAt)}${sub.counted ? '' : ' · 不计入收支'}',
                    style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: c.text2),
                  ),
                ],
              ),
            ),
            Text(
              amount,
              style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800, color: sub.counted ? c.text : c.text2),
            ),
            if (writable)
              IconButton(
                key: ValueKey('bill-sub-unlink-${sub.bill.id}'),
                tooltip: '解除关联',
                visualDensity: VisualDensity.compact,
                iconSize: 16,
                color: c.text2,
                icon: const Icon(Icons.link_off_rounded),
                onPressed: () => _run(context, ref, (repo) => repo.unlinkSubBills([sub.bill.id]), '解除了，这笔变回单独的账单'),
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    if (_self.main case final main?) {
      return _card(
        c,
        children: [
          _heading(
            c,
            '主从账单',
            tag: CandyTag('从账单', key: const ValueKey('bill-detail-is-sub'), background: c.c1Tint),
            action: _action(
              c,
              'bill-detail-unlink',
              '解除关联',
              writable
                  ? () => _run(context, ref, (repo) => repo.unlinkSubBills([_self.bill.id]), '解除了，这笔变回单独的账单')
                  : null,
            ),
          ),
          InkWell(
            key: const ValueKey('bill-detail-open-main'),
            borderRadius: BorderRadius.circular(10),
            onTap: () => context.push(AppRoutes.billDetailPath(main.id)),
            child: Padding(
              padding: const EdgeInsets.only(top: 4, bottom: 2),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '主账单：${main.title}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: c.text),
                    ),
                  ),
                  Icon(Icons.chevron_right_rounded, size: 16, color: c.text2),
                ],
              ),
            ),
          ),
        ],
      );
    }
    if (_self.isMain) {
      return _card(
        c,
        children: [
          _heading(
            c,
            '主从账单',
            tag: CandyTag('主账单 · 带 ${_self.subCount} 笔', key: const ValueKey('bill-detail-is-main'), background: c.c1Tint),
            action: _action(c, 'bill-detail-add-subs', '再加几笔', writable ? () => _addSubs(context, ref) : null),
          ),
          _note(
            c,
            billGroupTotalLabel(_self.bill.type, _self.groupNetCents),
            key: const ValueKey('bill-detail-group-total'),
          ),
          const SizedBox(height: 2),
          for (final sub in links.subs) _subRow(context, ref, c, sub),
        ],
      );
    }
    return _card(
      c,
      children: [
        _heading(
          c,
          '主从账单',
          action: _action(c, 'bill-detail-link', '关联账单', writable ? () => _choose(context, ref) : null),
        ),
        _note(c, '几笔账是一回事时，可以挂到一笔主账单下面一起看、算合计。各自照常计入收支。'),
      ],
    );
  }
}
