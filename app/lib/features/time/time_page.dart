import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/router/app_router.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/theme/home_layout.dart';
import '../../core/utils/format.dart';
import '../../core/utils/money.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../core/widgets/load_failure.dart';
import '../../data/database/tables.dart';
import '../../data/repositories/models.dart';
import '../../data/repositories/moment_repository.dart';
import '../attachments/attachment_images.dart';
import '../home/month_bills.dart';
import '../ledgers/ledger_writable.dart';
import 'moment_editor.dart';

final monthMomentsProvider = StreamProvider.autoDispose
    .family<List<MomentWithImages>, ({DateTime start, DateTime end})>(
      (ref, month) => ref.watch(momentRepositoryProvider).watchMoments(start: month.start, end: month.end),
    );

/// 按天把当月的账单和时光记录拼在一起，独立于账单页筛选。账单只是引用，不重复保存账单图片或生成新账单。
class TimePage extends ConsumerStatefulWidget {
  const TimePage({super.key});

  @override
  ConsumerState<TimePage> createState() => _TimePageState();
}

class _TimePageState extends ConsumerState<TimePage> {
  DateTime? _month;

  Future<void> _edit(DateTime day, [MomentWithImages? moment]) async {
    final saved = await Navigator.of(context).push<DateTime>(
      MaterialPageRoute(builder: (_) => MomentEditor(day: day, moment: moment)),
    );
    if (saved == null || !mounted) return;
    final month = monthRange(saved).$1;
    setState(() => _month = month == monthRange(DateTime.now()).$1 ? null : month);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final current = monthRange(DateTime.now()).$1;
    final start = _month ?? current;
    final end = DateTime(start.year, start.month + 1);
    final request = monthBillsProvider((
      start: start, end: end, memberId: null, tagId: null,
    ));
    final bills = ref.watch(request);
    final momentsRequest = monthMomentsProvider((start: start, end: end));
    final moments = ref.watch(momentsRequest);
    final writable = ref.watch(ledgerReadOnlyReasonProvider) == null;
    final images = ref.watch(homeLayoutProvider.select((layout) => layout.images));
    return SafeArea(
      bottom: false,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 12, 8),
            child: Row(
              children: [
                Expanded(
                  child: Text('时光', style: TextStyle(
                    fontSize: 20, fontWeight: FontWeight.w800, color: c.text,
                  )),
                ),
                if (writable)
                  TextButton.icon(
                    key: const ValueKey('time-write'),
                    style: TextButton.styleFrom(foregroundColor: c.pInk),
                    // 翻到以前的月份时默认记在那个月，日期在编辑页还能改。
                    onPressed: () => _edit(start == current ? DateUtils.dateOnly(DateTime.now()) : start),
                    icon: const Icon(Icons.edit_note_rounded),
                    label: const Text('写一篇'),
                  ),
              ],
            ),
          ),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              CandyIconButton(
                icon: Icons.chevron_left_rounded,
                tooltip: '上个月',
                onTap: start.year == 1900 && start.month == 1
                    ? null
                    : () => setState(() => _month = DateTime(start.year, start.month - 1)),
              ),
              TextButton(
                onPressed: () => setState(() => _month = null),
                child: Text('${start.year}年${start.month}月', style: TextStyle(color: c.pInk)),
              ),
              CandyIconButton(
                icon: Icons.chevron_right_rounded,
                tooltip: '下个月',
                onTap: start.isBefore(current)
                    ? () => setState(() => _month = end == current ? null : end)
                    : null,
              ),
            ],
          ),
          if (moments.hasError)
            LoadFailure(
              message: '时光记录加载失败',
              onRetry: () => ref.invalidate(momentsRequest),
            ),
          Expanded(
            child: bills.when(
              loading: () => const Center(child: CircularProgressIndicator()),
              error: (_, _) => LoadFailure(
                message: '时光加载失败',
                onRetry: () => ref.invalidate(request),
              ),
              data: (items) {
                // 月账单已按发生时间倒序排列，同一天的小票包含无图、无备注的账单。
                final byDay = <DateTime, List<BillListItem>>{};
                for (final item in items) {
                  final day = DateUtils.dateOnly(item.bill.occurredAt);
                  (byDay[day] ??= []).add(item);
                }
                final byDate = <DateTime, List<MomentWithImages>>{};
                for (final m in moments.asData?.value ?? const <MomentWithImages>[]) {
                  (byDate[DateUtils.dateOnly(m.moment.occurredAt)] ??= []).add(m);
                }
                final days = {...byDay.keys, ...byDate.keys}.toList()..sort((a, b) => b.compareTo(a));
                if (days.isEmpty && moments.isLoading) {
                  return const Center(child: CircularProgressIndicator());
                }
                // 时光记录没读出来时不能说「这个月还没有记录」。
                if (days.isEmpty && moments.hasError) return const SizedBox.shrink();
                if (days.isEmpty) {
                  return Center(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.all(28),
                      child: Column(
                        children: [
                          Icon(Icons.auto_stories_outlined, size: 48, color: c.pInk),
                          const SizedBox(height: 16),
                          Text('这个月还没有记录', style: TextStyle(
                            fontSize: 16, fontWeight: FontWeight.w800, color: c.text,
                          )),
                          const SizedBox(height: 6),
                          Text(writable ? '记过账的日子会自动出现在这里。没花钱的日子，也可以点「写一篇」。' : '这本账暂时只能查看。',
                            textAlign: TextAlign.center, style: TextStyle(color: c.text2)),
                        ],
                      ),
                    ),
                  );
                }
                return ListView.builder(
                  key: ValueKey(start),
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 40),
                  itemCount: days.length,
                  itemBuilder: (context, i) => _DayCard(
                    key: ValueKey(days[i]),
                    day: days[i], items: byDay[days[i]] ?? const [], images: images,
                    moments: byDate[days[i]] ?? const [],
                    onEdit: writable && moments.asData != null ? (m) => _edit(days[i], m) : null,
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

class _DayCard extends StatelessWidget {
  const _DayCard({
    super.key, required this.day, required this.items, required this.images,
    required this.moments, required this.onEdit,
  });

  final List<MomentWithImages> moments;

  /// 传 null 是新写一条；整个回调为 null 表示这本账现在不能写。
  final ValueChanged<MomentWithImages?>? onEdit;

  final DateTime day;
  final List<BillListItem> items;
  final HomeImages images;

  Future<void> _showReceipt(BuildContext context) async {
    final c = context.colors;
    final id = await showModalBottomSheet<int>(
      context: context,
      backgroundColor: c.surface,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (sheet) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(sheet).height * .75),
          child: ListView.builder(
            shrinkWrap: true,
            padding: const EdgeInsets.symmetric(vertical: 12),
            itemCount: items.length + 1,
            itemBuilder: (context, i) {
              if (i == 0) {
                return ListTile(title: Text('${fullDateLabel(day)} · ${items.length} 笔'));
              }
              final item = items[i - 1];
              final value = formatCents(item.netAmountCents, withSymbol: true);
              final amount = switch (item.bill.type) {
                BillType.expense => item.netAmountCents == 0 ? value : '-$value',
                BillType.income => '+$value',
                BillType.transfer => '转账 $value',
              };
              return ListTile(
                title: Text(billDisplayTitle(item.bill, item.category),
                  maxLines: 1, overflow: TextOverflow.ellipsis),
                subtitle: Text(timeLabel(item.bill.occurredAt)),
                trailing: ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(sheet).width * .48),
                  child: FittedBox(fit: BoxFit.scaleDown, child: Text(amount)),
                ),
                onTap: () => Navigator.of(sheet).pop(item.bill.id),
              );
            },
          ),
        ),
      ),
    );
    if (id != null && context.mounted) context.push(AppRoutes.billDetailPath(id));
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final summary = summarizeBillItems(items);
    final attachments = items.expand((item) => item.attachments).toList();
    final notes = items.where((item) => item.bill.note.trim().isNotEmpty).take(3);
    return Container(
      margin: const EdgeInsets.only(bottom: 16),
      padding: const EdgeInsets.all(15),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: c.lineSoft),
        boxShadow: c.shadow1,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(dayLabel(day), style: TextStyle(
                fontSize: 17, color: c.text, fontWeight: FontWeight.w800,
              )),
              if (onEdit != null)
                TextButton.icon(
                  style: TextButton.styleFrom(foregroundColor: c.pInk),
                  onPressed: () => onEdit!(null),
                  icon: const Icon(Icons.edit_outlined, size: 17),
                  label: const Text('写两句'),
                ),
            ],
          ),
          for (final m in moments)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Material(
                color: c.c1Tint,
                borderRadius: BorderRadius.circular(16),
                child: InkWell(
                  borderRadius: BorderRadius.circular(16),
                  onTap: onEdit == null ? null : () => onEdit!(m),
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (m.moment.title.isNotEmpty || m.moment.mood.isNotEmpty)
                          Wrap(
                            spacing: 8, crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              if (m.moment.title.isNotEmpty)
                                Text(m.moment.title, style: TextStyle(
                                  color: c.text, fontSize: 16, fontWeight: FontWeight.w800,
                                )),
                              if (m.moment.mood.isNotEmpty)
                                Text(m.moment.mood, style: TextStyle(color: c.pInk, fontWeight: FontWeight.w700)),
                            ],
                          ),
                        if (m.images.isNotEmpty && images != HomeImages.none)
                          Padding(
                            padding: const EdgeInsets.only(top: 8),
                            child: AttachmentImageStrip(
                              attachments: m.images,
                              height: images == HomeImages.large ? 126 : 64,
                              thumbWidth: images == HomeImages.large ? 154 : 76,
                            ),
                          )
                        else if (m.images.isNotEmpty)
                          Text('${m.images.length} 张照片', style: TextStyle(color: c.text2, fontSize: 12)),
                        if (m.moment.body.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 6),
                            child: Text(m.moment.body, maxLines: 5, overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 16, height: 1.5, color: c.text)),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          if (images != HomeImages.none && attachments.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: AttachmentImageStrip(
                attachments: attachments,
                height: images == HomeImages.large ? 126 : 64,
                thumbWidth: images == HomeImages.large ? 154 : 76,
              ),
            ),
          for (final item in notes)
            InkWell(
              onTap: () => context.push(AppRoutes.billDetailPath(item.bill.id)),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 46),
                child: Row(
                  children: [
                    Text(timeLabel(item.bill.occurredAt), style: TextStyle(color: c.text2, fontSize: 12)),
                    const SizedBox(width: 10),
                    Expanded(child: Text(item.bill.note.trim(), maxLines: 2,
                      overflow: TextOverflow.ellipsis, style: TextStyle(color: c.text, fontSize: 14))),
                  ],
                ),
              ),
            ),
          if (items.isNotEmpty) ...[
            const SizedBox(height: 10),
            Material(
              color: c.pTint,
              borderRadius: BorderRadius.circular(12),
              child: InkWell(
                onTap: () => _showReceipt(context),
                borderRadius: BorderRadius.circular(12),
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      Text('当天小票', style: TextStyle(color: c.pInk, fontWeight: FontWeight.w700)),
                      Text('${items.length} 笔 · 支出 ${formatCents(summary.expenseNetCents, withSymbol: true)}',
                        style: TextStyle(color: c.pInk, fontWeight: FontWeight.w600)),
                      if (summary.incomeCents > 0)
                        Text('收入 ${formatCents(summary.incomeCents, withSymbol: true)}',
                          style: TextStyle(color: c.pInk, fontWeight: FontWeight.w600)),
                      Icon(Icons.chevron_right_rounded, size: 18, color: c.pInk),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
