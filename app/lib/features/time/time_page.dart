import 'dart:io';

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
import '../../data/providers.dart';
import '../../data/repositories/models.dart';
import '../../data/repositories/journal_store.dart';
import '../attachments/attachment_images.dart';
import '../home/month_bills.dart';
import '../image_viewer/fullscreen_image_viewer.dart';
import '../ledgers/ledger_writable.dart';
import 'journal_editor.dart';

/// 每日手账从本账本实时汇总，独立于账单页筛选，不重复保存账单图片或生成新账单。
class TimePage extends ConsumerStatefulWidget {
  const TimePage({super.key});

  @override
  ConsumerState<TimePage> createState() => _TimePageState();
}

class _TimePageState extends ConsumerState<TimePage> {
  DateTime? _month;

  Future<void> _edit(DateTime day, JournalNote? note, {bool daily = true}) async {
    final saved = await Navigator.of(context).push<DateTime>(
      MaterialPageRoute(builder: (_) => JournalEditor(day: day, note: note, daily: note?.daily ?? daily)),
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
    final journal = ref.watch(journalMonthProvider(start));
    final writable = ref.watch(ledgerReadOnlyReasonProvider) == null &&
        ref.watch(journalStoreProvider) != null;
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
                if (writable && !journal.hasError)
                  TextButton.icon(
                    style: TextButton.styleFrom(foregroundColor: c.pInk),
                    onPressed: () {
                      final day = start == current ? DateUtils.dateOnly(DateTime.now()) : start;
                      _edit(day, null, daily: false);
                    },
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
          if (journal.hasError)
            LoadFailure(
              message: '本机手账加载失败',
              onRetry: () => ref.invalidate(journalMonthProvider(start)),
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
                final byDate = <DateTime, List<JournalNote>>{};
                for (final note in journal.asData?.value ?? const <JournalNote>[]) {
                  (byDate[note.day] ??= []).add(note);
                }
                final days = {...byDay.keys, ...byDate.keys}.toList()
                  ..sort((a, b) => b.compareTo(a));
                if (days.isEmpty && journal.isLoading) {
                  return const Center(child: CircularProgressIndicator());
                }
                if (days.isEmpty && journal.hasError) return const SizedBox.shrink();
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
                    journal: byDate[days[i]] ?? const [],
                    writable: writable && journal.asData != null,
                    onEdit: (note) => _edit(days[i], note),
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
    required this.journal, required this.writable, required this.onEdit,
  });

  final List<JournalNote> journal;
  final bool writable;
  final ValueChanged<JournalNote?> onEdit;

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
    final daily = journal.where((note) => note.daily).firstOrNull;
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
              if (daily == null && writable)
                TextButton.icon(
                  style: TextButton.styleFrom(foregroundColor: c.pInk),
                  onPressed: () => onEdit(null),
                  icon: const Icon(Icons.edit_outlined, size: 17),
                  label: const Text('写两句'),
                ),
            ],
          ),
          for (final note in journal)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Material(
                color: note.daily ? c.c1Tint : c.c2Tint,
                borderRadius: BorderRadius.circular(16),
                child: InkWell(
                  borderRadius: BorderRadius.circular(16),
                  onTap: () => onEdit(note),
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Wrap(
                          spacing: 8, crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text(note.daily ? '每日手账' : '独立手账',
                                style: TextStyle(color: c.text2, fontSize: 12)),
                            if (note.mood.isNotEmpty)
                              Text(note.mood, style: TextStyle(color: c.pInk, fontWeight: FontWeight.w700)),
                            if (images == HomeImages.none && note.photos.isNotEmpty)
                              Text('${note.photos.length} 张照片', style: TextStyle(color: c.text2, fontSize: 12)),
                            Icon(Icons.lock_outline_rounded, size: 14, color: c.text2),
                            Text('仅本机', style: TextStyle(color: c.text2, fontSize: 12)),
                          ],
                        ),
                        if (note.photos.isNotEmpty && images != HomeImages.none)
                          _JournalPhotos(note.photos, large: images == HomeImages.large),
                        if (note.text.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 6),
                            child: Text(note.text, maxLines: 5, overflow: TextOverflow.ellipsis,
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

class _JournalPhotos extends ConsumerWidget {
  const _JournalPhotos(this.paths, {required this.large});

  final List<String> paths;
  final bool large;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: SizedBox(
        height: large ? 136 : 68,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          itemCount: paths.length,
          separatorBuilder: (_, _) => const SizedBox(width: 8),
          itemBuilder: (context, index) => Semantics(
            button: true, label: '查看第${index + 1}张照片',
            child: GestureDetector(
              key: ValueKey('journal-photo-$index'),
              onTap: () => openViewerImages(
                context,
                images: [for (final path in paths) ViewerImage.file(path)],
                mediaStore: ref.read(mediaStoreProvider),
                initialIndex: index,
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: SizedBox(
                  width: large ? 158 : 80,
                  child: Image.file(
                    File(paths[index]), fit: BoxFit.cover, cacheWidth: large ? 480 : 240,
                    errorBuilder: (_, _, _) => const Icon(Icons.broken_image_outlined),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
