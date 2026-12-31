import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/utils/format.dart';
import '../../core/utils/money.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../core/widgets/option_sheet.dart';
import '../../data/providers.dart';
import '../../data/repositories/bill_merge.dart';
import '../../data/repositories/bill_repository.dart';
import '../../data/repositories/models.dart';

// 首页多选以后的三个操作：不计入收支、合并、设主从。做成了就调 [done] 退出多选。
// 提示用页面自己的 [ScaffoldMessenger]，多选退出、列表重建以后「撤销」还点得了。

void _say(ScaffoldMessengerState messenger, String text) {
  if (messenger.mounted) showAppSnack(messenger.context, text);
}

/// 把选中的几笔改成不计入收支，或者改回来。
Future<void> batchSetCounting(BuildContext context, WidgetRef ref, List<BillListItem> chosen, VoidCallback done) async {
  final messenger = ScaffoldMessenger.of(context);
  final exclude = await showOptionSheet<bool>(
    context,
    title: '选中的 ${chosen.length} 笔账单…',
    options: const [true, false],
    keyOf: (v) => v ? 'batch-counting-off' : 'batch-counting-on',
    labelOf: (v) => v ? '不计入收支' : '照常计入收支',
    subtitleOf: (v) => v ? '留在账本里、能搜到，不算进支出、收入、预算和统计' : '改回正常计入',
  );
  if (exclude == null || !context.mounted) return;
  final repo = ref.read(billRepositoryProvider);
  try {
    final changed = await repo.setExcluded([for (final it in chosen) it.bill.id], exclude);
    if (!context.mounted) return;
    done();
    if (changed.isEmpty) return _say(messenger, exclude ? '这几笔本来就不计入收支' : '这几笔本来就照常计入');
    showAppSnack(
      context,
      exclude ? '${changed.length} 笔改成不计入收支了' : '${changed.length} 笔改回计入收支了',
      actionLabel: '撤销',
      onAction: () async {
        try {
          await repo.setExcluded(changed, !exclude);
        } catch (_) {
          _say(messenger, '撤销失败，请检查账单');
        }
      },
    );
  } catch (e) {
    _say(messenger, '修改失败：$e');
  }
}

/// 把选中的几笔合成一笔。金额默认相加；记重了的可以只留一份。
Future<void> batchMerge(BuildContext context, WidgetRef ref, List<BillListItem> chosen, VoidCallback done) async {
  final messenger = ScaffoldMessenger.of(context);
  if (chosen.length < 2) return showAppSnack(context, '至少选两笔才能合并');
  final choices = BillMerger.amountChoices([for (final it in chosen) it.bill]);
  final amount = await showOptionSheet<int>(
    context,
    title: '把 ${chosen.length} 笔合成一笔，金额记多少？',
    options: choices,
    keyOf: (a) => 'batch-merge-$a',
    labelOf: (a) => formatCents(a, withSymbol: true),
    subtitleOf: (a) => a == choices.first
        ? '${chosen.length} 笔相加；图片、退款、标签都并到一笔上，其余几笔进回收站'
        : '只留这一份的金额，适合同一笔记了两次',
  );
  if (amount == null || !context.mounted) return;
  final merger = ref.read(billMergerProvider);
  try {
    final merged = await merger.merge([for (final it in chosen) it.bill.id], amountCents: amount);
    if (!context.mounted) return;
    done();
    showAppSnack(
      context,
      '合成了一笔，其余 ${merged.mergedCount - 1} 笔在回收站里留三天',
      actionLabel: '撤销',
      onAction: () async {
        try {
          if (!await merger.undo(merged)) _say(messenger, '合并以后这笔又改过，没有撤销');
        } catch (_) {
          _say(messenger, '撤销失败，请检查账单');
        }
      },
    );
  } on BillMergeError catch (e) {
    _say(messenger, e.message);
  } catch (e) {
    _say(messenger, '合并失败：$e');
  }
}

/// 从选中的几笔里挑一笔当主账单，其余挂在它下面。
Future<void> batchLink(BuildContext context, WidgetRef ref, List<BillListItem> chosen, VoidCallback done) async {
  final messenger = ScaffoldMessenger.of(context);
  if (chosen.length < 2) return showAppSnack(context, '至少选两笔：一笔当主账单，其余当从账单');
  final main = await showOptionSheet<BillListItem>(
    context,
    title: '哪一笔当主账单？其余 ${chosen.length - 1} 笔挂在它下面，各自照常计入收支',
    options: chosen,
    keyOf: (it) => 'batch-link-main-${it.bill.id}',
    labelOf: (it) => billDisplayTitle(it.bill, it.category),
    subtitleOf: (it) => '${fullDateLabel(it.bill.occurredAt)} · ${formatCents(it.bill.amount, withSymbol: true)}',
  );
  if (main == null || !context.mounted) return;
  final repo = ref.read(billRepositoryProvider);
  try {
    final before = await repo.linkSubBills(main.bill.id, [
      for (final it in chosen)
        if (it.bill.id != main.bill.id) it.bill.id,
    ]);
    if (!context.mounted) return;
    done();
    showAppSnack(
      context,
      '关联好了：「${billDisplayTitle(main.bill, main.category)}」带 ${chosen.length - 1} 笔从账单',
      actionLabel: before.isEmpty ? null : '撤销',
      onAction: before.isEmpty
          ? null
          : () async {
              try {
                await repo.setMainUuids(before);
              } catch (_) {
                _say(messenger, '撤销失败，请检查账单');
              }
            },
    );
  } on BillLinkError catch (e) {
    _say(messenger, e.message);
  } catch (e) {
    _say(messenger, '关联失败：$e');
  }
}
