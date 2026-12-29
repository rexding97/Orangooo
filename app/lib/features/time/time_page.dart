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
import '../../data/database/app_database.dart';
import '../../data/database/tables.dart';
import '../../data/providers.dart';
import '../../data/repositories/models.dart';
import '../../data/repositories/moment_repository.dart';
import '../attachments/attachment_images.dart';
import '../home/month_bills.dart';
import '../ledgers/ledger_writable.dart';
import 'journal_widgets.dart';
import 'moment_editor.dart';

final monthMomentsProvider = StreamProvider.autoDispose
    .family<List<MomentWithImages>, ({DateTime start, DateTime end})>(
      (ref, month) => ref.watch(momentRepositoryProvider).watchMoments(start: month.start, end: month.end),
    );

/// 按天把当月的账单和时光记录拼成一本手账，独立于账单页筛选。
///
/// 写过时光的日子是一页方格纸，当天的账单是贴在页尾的小票；只记了账的日子只有一张小票。
/// 账单只是引用，不重复保存账单图片或生成新账单。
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
    final members = {
      for (final m in ref.watch(membersProvider).value ?? const <Member>[]) m.id: m,
    };
    final written = moments.asData?.value.length ?? 0;
    return SafeArea(
      bottom: false,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 16, 6),
            child: Row(
              children: [
                Expanded(
                  child: Text('时光', style: TextStyle(
                    fontSize: 24, fontWeight: FontWeight.w900, color: c.text, letterSpacing: 1,
                  )),
                ),
                if (writable)
                  DecoratedBox(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(18),
                      boxShadow: c.shadowPrimary,
                    ),
                    child: FilledButton.icon(
                      key: const ValueKey('time-write'),
                      style: FilledButton.styleFrom(
                        backgroundColor: c.primary,
                        foregroundColor: c.onPrimary,
                        padding: const EdgeInsets.symmetric(horizontal: 14),
                        minimumSize: const Size(0, 40),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
                      ),
                      // 翻到以前的月份时默认记在那个月，日期在编辑页还能改。
                      onPressed: () => _edit(start == current ? DateUtils.dateOnly(DateTime.now()) : start),
                      icon: const Icon(Icons.edit_rounded, size: 17),
                      label: const Text('写一篇', style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w800)),
                    ),
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 20, 6),
            child: SizedBox(
              width: double.infinity,
              child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              runSpacing: 4,
              children: [
                Container(
                  decoration: BoxDecoration(
                    color: c.surface,
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: c.lineSoft),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      CandyIconButton(
                        icon: Icons.chevron_left_rounded,
                        tooltip: '上个月',
                        size: 34,
                        onTap: start.year == 1900 && start.month == 1
                            ? null
                            : () => setState(() => _month = DateTime(start.year, start.month - 1)),
                      ),
                      TextButton(
                        style: TextButton.styleFrom(
                          foregroundColor: c.pInk,
                          padding: const EdgeInsets.symmetric(horizontal: 6),
                          minimumSize: const Size(0, 34),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        onPressed: () => setState(() => _month = null),
                        child: Text('${start.year}年${start.month}月',
                            style: const TextStyle(fontWeight: FontWeight.w800)),
                      ),
                      CandyIconButton(
                        icon: Icons.chevron_right_rounded,
                        tooltip: '下个月',
                        size: 34,
                        onTap: start.isBefore(current)
                            ? () => setState(() => _month = end == current ? null : end)
                            : null,
                      ),
                    ],
                  ),
                ),
                if (written > 0)
                  Text('这个月写了 $written 条', style: TextStyle(color: c.text2, fontSize: 12.5)),
              ],
              ),
            ),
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
                if (days.isEmpty) return _EmptyMonth(writable: writable);
                return ListView.builder(
                  key: ValueKey(start),
                  padding: const EdgeInsets.fromLTRB(16, 6, 16, 48),
                  itemCount: days.length,
                  itemBuilder: (context, i) => _DaySection(
                    key: ValueKey(days[i]),
                    day: days[i], items: byDay[days[i]] ?? const [], images: images,
                    moments: byDate[days[i]] ?? const [],
                    members: members,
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

class _EmptyMonth extends StatelessWidget {
  const _EmptyMonth({required this.writable});

  final bool writable;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(32),
        child: Transform.rotate(
          angle: -0.015,
          child: Stack(
            clipBehavior: Clip.none,
            alignment: Alignment.topCenter,
            children: [
              PaperPage(
                padding: const EdgeInsets.fromLTRB(22, 30, 22, 24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.auto_stories_rounded, size: 44, color: c.pLine),
                    const SizedBox(height: 14),
                    Text('这个月还没有记录', style: TextStyle(
                      fontSize: 16, fontWeight: FontWeight.w800, color: c.text,
                    )),
                    const SizedBox(height: 6),
                    Text(writable ? '记过账的日子会自动出现在这里。没花钱的日子，也可以点「写一篇」。' : '这本账暂时只能查看。',
                      textAlign: TextAlign.center, style: TextStyle(color: c.text2, height: 1.5)),
                  ],
                ),
              ),
              Positioned(top: -9, child: WashiTape(color: c.candy1)),
            ],
          ),
        ),
      ),
    );
  }
}

/// 一天：日期在纸外，写过时光的是一页方格纸，小票贴在页尾；只记了账的只有小票。
class _DaySection extends StatelessWidget {
  const _DaySection({
    super.key, required this.day, required this.items, required this.images,
    required this.moments, required this.members, required this.onEdit,
  });

  final DateTime day;
  final List<BillListItem> items;
  final HomeImages images;
  final List<MomentWithImages> moments;
  final Map<int, Member> members;

  /// 传 null 是新写一条；整个回调为 null 表示这本账现在不能写。
  final ValueChanged<MomentWithImages?>? onEdit;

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
    final today = day == DateUtils.dateOnly(DateTime.now());
    Widget chip(String text, Color bg, Color fg) => Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
      decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(999)),
      child: Text(text, style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: fg, height: 1.2)),
    );
    final receipt = items.isEmpty
        ? null
        : _Receipt(
            items: items, images: images, onPage: moments.isNotEmpty,
            onOpen: () => _showReceipt(context),
          );
    return Padding(
      padding: const EdgeInsets.only(bottom: 22),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 4),
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Wrap(
                  spacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text('${day.month}月${day.day}日', style: TextStyle(
                      fontSize: 20, color: c.text, fontWeight: FontWeight.w900, letterSpacing: 0.5,
                    )),
                    chip(weekdaysZh[day.weekday - 1], c.pTint, c.pInk),
                    if (today) chip('今天', c.c1Tint, c.text),
                  ],
                ),
                if (onEdit != null)
                  TextButton.icon(
                    style: TextButton.styleFrom(
                      foregroundColor: c.pInk,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      minimumSize: const Size(0, 36),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: () => onEdit!(null),
                    icon: const Icon(Icons.edit_outlined, size: 16),
                    label: const Text('写两句'),
                  )
                else
                  const SizedBox(height: 36),
              ],
            ),
          ),
          const SizedBox(height: 4),
          if (moments.isEmpty)
            Padding(padding: const EdgeInsets.symmetric(horizontal: 6), child: receipt)
          else
            PaperPage(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final (i, m) in moments.indexed) ...[
                    if (i > 0)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 16),
                        child: DashedRule(color: c.pLine),
                      ),
                    _MomentEntry(
                      entry: m,
                      author: members[m.moment.memberId],
                      images: images,
                      tape: [c.candy1, c.candy2, c.candy4, c.candy3][m.moment.id % 4],
                      onTap: onEdit == null ? null : () => onEdit!(m),
                    ),
                  ],
                  if (receipt != null) ...[const SizedBox(height: 16), receipt],
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// 一条时光：标题和心情贴纸、照片、正文、谁在几点记的。点一下修改。
class _MomentEntry extends StatelessWidget {
  const _MomentEntry({
    required this.entry, required this.author, required this.images,
    required this.tape, required this.onTap,
  });

  final MomentWithImages entry;
  final Member? author;
  final HomeImages images;
  final Color tape;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final m = entry.moment;
    final showPhotos = entry.images.isNotEmpty && images != HomeImages.none;
    final sticker = m.mood.isEmpty ? null : MoodSticker(m.mood);
    final body = m.body.isEmpty
        ? null
        : Text(m.body, maxLines: 6, overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 15.5, height: 1.7, color: c.text));
    // 贴纸贴在哪：有标题就在标题右边；没标题有照片就压在照片角上；都没有就在正文右边。
    final onTitle = m.title.isNotEmpty;
    final onPhoto = !onTitle && showPhotos;
    final parts = <Widget>[
      if (onTitle)
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(m.title, style: TextStyle(
                  color: c.text, fontSize: 18.5, fontWeight: FontWeight.w900, height: 1.3,
                )),
              ),
            ),
            if (sticker != null) Padding(padding: const EdgeInsets.only(left: 8), child: sticker),
          ],
        ),
      if (showPhotos)
        Stack(
          clipBehavior: Clip.none,
          children: [
            TapedPhotos(images: entry.images, tapeColor: tape, compact: images != HomeImages.large),
            if (onPhoto && sticker != null) Positioned(top: 0, right: -6, child: sticker),
          ],
        )
      else if (entry.images.isNotEmpty)
        Text('${entry.images.length} 张照片', style: TextStyle(color: c.text2, fontSize: 12)),
      if (body != null)
        if (!onTitle && !onPhoto && sticker != null)
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: body),
              Padding(padding: const EdgeInsets.only(left: 10, top: 2), child: sticker),
            ],
          )
        else
          body
      else if (!onTitle && !onPhoto && sticker != null)
        Align(alignment: Alignment.centerLeft, child: sticker),
    ];
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (i, part) in parts.indexed) ...[
            if (i > 0) const SizedBox(height: 11),
            part,
          ],
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Row(
              children: [
                if (author != null) ...[
                  MiniAvatar(name: author!.name, slot: author!.colorSlot, size: 18),
                  const SizedBox(width: 6),
                ],
                Flexible(
                  child: Text(
                    '${author == null ? '' : '${author!.name} · '}${timeLabel(m.occurredAt)}',
                    maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: c.text2, fontSize: 12),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 当天的小票：抬头是笔数和合计，下面列最近三笔，点抬头看全部。
class _Receipt extends StatelessWidget {
  const _Receipt({required this.items, required this.images, required this.onPage, required this.onOpen});

  final List<BillListItem> items;
  final HomeImages images;

  /// 贴在手账页里还是单独一张，底色不同。
  final bool onPage;
  final VoidCallback onOpen;

  static const _shown = 3;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final summary = summarizeBillItems(items);
    final attachments = items.expand((item) => item.attachments).toList();
    final strong = TextStyle(color: c.pInk, fontWeight: FontWeight.w800, fontSize: 13.5);
    return ReceiptPaper(
      color: onPage ? c.pTint : c.surface,
      elevation: onPage ? 0 : 1.2,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onOpen,
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              runSpacing: 4,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.receipt_long_rounded, size: 17, color: c.pInk),
                    const SizedBox(width: 6),
                    Text('当天小票', style: strong),
                  ],
                ),
                Wrap(
                  spacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text('${items.length} 笔 · 支出 ${formatCents(summary.expenseNetCents, withSymbol: true)}',
                        style: strong),
                    if (summary.incomeCents > 0)
                      Text('收入 ${formatCents(summary.incomeCents, withSymbol: true)}', style: strong),
                    Icon(Icons.chevron_right_rounded, size: 18, color: c.pInk),
                  ],
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(top: 9, bottom: 3),
            child: DashedRule(color: c.pLine),
          ),
          for (final item in items.take(_shown)) _ReceiptLine(item),
          if (items.length > _shown)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: onOpen,
                child: Text('还有 ${items.length - _shown} 笔，点开看全部',
                    textAlign: TextAlign.center, style: TextStyle(color: c.text2, fontSize: 12)),
              ),
            ),
          if (images != HomeImages.none && attachments.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: AttachmentImageStrip(
                attachments: attachments,
                height: images == HomeImages.large ? 64 : 46,
                thumbWidth: images == HomeImages.large ? 64 : 46,
              ),
            ),
        ],
      ),
    );
  }
}

class _ReceiptLine extends StatelessWidget {
  const _ReceiptLine(this.item);

  final BillListItem item;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final value = formatCents(item.netAmountCents, withSymbol: true);
    // 小票上不写负号，颜色和「收」「转」已经说明了方向。
    final amount = switch (item.bill.type) {
      BillType.expense => value,
      BillType.income => '收 $value',
      BillType.transfer => '转 $value',
    };
    final note = item.bill.note.trim();
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => context.push(AppRoutes.billDetailPath(item.bill.id)),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 5),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            LayoutBuilder(
              builder: (context, box) => Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text(timeLabel(item.bill.occurredAt), style: TextStyle(color: c.text2, fontSize: 11.5)),
                  const SizedBox(width: 8),
                  ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: box.maxWidth * 0.5),
                    child: Text(billDisplayTitle(item.bill, item.category),
                      maxLines: 1, overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: c.text, fontSize: 14, fontWeight: FontWeight.w600)),
                  ),
                  Expanded(child: DotLeader(color: c.pLine)),
                  Text(amount, style: TextStyle(
                    color: item.bill.type == BillType.income ? c.successInk : c.text,
                    fontSize: 14, fontWeight: FontWeight.w700,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  )),
                ],
              ),
            ),
            if (note.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(note, maxLines: 2, overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: c.text2, fontSize: 12.5, height: 1.4)),
              ),
          ],
        ),
      ),
    );
  }
}
