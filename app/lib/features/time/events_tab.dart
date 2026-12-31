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
import '../../data/repositories/event_repository.dart';
import '../../data/repositories/models.dart';
import '../../data/repositories/moment_repository.dart';
import '../ledgers/ledger_writable.dart';
import 'journal_text.dart';
import 'journal_widgets.dart';
import 'moment_editor.dart';
import 'moment_entry.dart';

final eventRepositoryProvider = Provider<EventRepository>(
  (ref) => EventRepository(ref.watch(appDatabaseProvider)),
);

final eventsProvider = StreamProvider.autoDispose<List<EventDetail>>(
  (ref) => ref.watch(eventRepositoryProvider).watchEvents(),
);

final eventProvider = StreamProvider.autoDispose.family<EventDetail?, int>(
  (ref, id) => ref.watch(eventRepositoryProvider).watchEvent(id),
);

/// 「12月19日」或「12.19 – 12.21」，不是今年的带上年份。
String eventRange(EventDetail event) {
  final (from, to) = event.range;
  final year = from.year == DateTime.now().year ? '' : '${from.year}.';
  if (DateUtils.isSameDay(from, to)) {
    return year.isEmpty ? '${from.month}月${from.day}日' : '$year${from.month}.${from.day}';
  }
  return '$year${from.month}.${from.day} – ${to.month}.${to.day}';
}

String _counts(EventDetail e) => [
  if (e.bills.isNotEmpty) '${e.bills.length} 笔账单',
  if (e.moments.isNotEmpty) '${e.moments.length} 条时光',
].join(' · ');

/// 问一个名字。取消返回 null。
Future<String?> askEventName(BuildContext context, {String initial = '', required String title}) {
  final input = TextEditingController(text: initial);
  return showDialog<String>(
    context: context,
    builder: (dialog) => AlertDialog(
      title: Text(title),
      content: TextField(
        key: const ValueKey('event-name'),
        controller: input,
        autofocus: true,
        maxLength: 40,
        decoration: const InputDecoration(hintText: '比如：周六动物园、搬家、云南五天'),
        onSubmitted: (text) => Navigator.pop(dialog, text.trim()),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('取消')),
        TextButton(
          key: const ValueKey('event-name-ok'),
          onPressed: () => Navigator.pop(dialog, input.text.trim()),
          child: const Text('好了'),
        ),
      ],
    ),
  );
}

/// 一件事的页签：每件事一张卡片，写着名字、日子、圈了多少、一共花了多少。
class EventsTab extends ConsumerWidget {
  const EventsTab({super.key});

  Future<void> _create(BuildContext context, WidgetRef ref) async {
    final name = await askEventName(context, title: '新建一件事');
    if (name == null || name.isEmpty || !context.mounted) return;
    final ledger = await ref.read(ledgerRepositoryProvider).getDefaultLedger();
    final members = ref.read(membersProvider).value ?? const <Member>[];
    final id = await ref.read(eventRepositoryProvider).createEvent(
      ledgerId: ledger.id,
      memberId: (members.where((m) => m.isDefault).firstOrNull ?? members.firstOrNull)?.id,
      name: name,
    );
    if (context.mounted) _open(context, id);
  }

  static void _open(BuildContext context, int id) =>
      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => EventPage(id: id)));

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final events = ref.watch(eventsProvider);
    final writable = ref.watch(ledgerReadOnlyReasonProvider) == null;
    return events.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (_, _) => LoadFailure(message: '没能读出来', onRetry: () => ref.invalidate(eventsProvider)),
      data: (list) => ListView(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 48),
        children: [
          if (writable)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                key: const ValueKey('event-add'),
                style: TextButton.styleFrom(foregroundColor: c.pInk),
                onPressed: () => _create(context, ref),
                icon: const Icon(Icons.add_circle_outline_rounded, size: 19),
                label: const Text('新建一件事'),
              ),
            ),
          if (list.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 18, 10, 0),
              child: Stack(
                clipBehavior: Clip.none,
                alignment: Alignment.topCenter,
                children: [
                  PaperPage(
                    padding: const EdgeInsets.fromLTRB(20, 28, 20, 22),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text('还没有圈起来的事', style: TextStyle(
                          fontSize: 16, fontWeight: FontWeight.w800, color: c.text,
                        )),
                        const SizedBox(height: 8),
                        Text('一次出游、一次搬家、给孩子办的生日：把那几笔账单和写下的时光圈在一起，'
                            '明细各自保留，合起来看一共花了多少。',
                            style: TextStyle(color: c.text2, height: 1.6)),
                        const SizedBox(height: 12),
                        Text('让橙团自己发现哪些该圈在一起，这个还在做。',
                            style: TextStyle(color: c.text2, fontSize: 12.5, height: 1.5)),
                      ],
                    ),
                  ),
                  Positioned(top: -9, child: WashiTape(color: c.candy4)),
                ],
              ),
            ),
          for (final e in list)
            Padding(
              padding: const EdgeInsets.only(top: 14),
              child: GestureDetector(
                key: ValueKey('event-${e.event.id}'),
                behavior: HitTestBehavior.opaque,
                onTap: () => _open(context, e.event.id),
                child: PaperPage(
                  padding: const EdgeInsets.fromLTRB(16, 16, 16, 14),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(e.event.title, style: TextStyle(
                              color: c.text, fontSize: 17.5, fontWeight: FontWeight.w900, height: 1.3,
                            )),
                            const SizedBox(height: 4),
                            Text(e.isEmpty ? '还没圈东西进来' : '${eventRange(e)} · ${_counts(e)}',
                                style: TextStyle(color: c.text2, fontSize: 12.5)),
                            if (e.bills.isNotEmpty)
                              Padding(
                                padding: const EdgeInsets.only(top: 8),
                                child: Text('一共 ${formatCents(e.spentCents, withSymbol: true)}', style: TextStyle(
                                  color: c.pInk, fontSize: 15.5, fontWeight: FontWeight.w900,
                                )),
                              ),
                          ],
                        ),
                      ),
                      if (e.moments.expand((m) => m.images).toList() case final photos when photos.isNotEmpty) ...[
                        const SizedBox(width: 12),
                        IgnorePointer(
                          child: PhotoPile(
                            images: photos,
                            tapeColor: [c.candy1, c.candy2, c.candy4, c.candy3][e.event.id % 4],
                            width: 84,
                            leanRight: true,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 一件事里面：一共花了多少、圈进来的时光和账单，可以再圈、移出、改名、拆掉。
class EventPage extends ConsumerWidget {
  const EventPage({super.key, required this.id});

  final int id;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final event = ref.watch(eventProvider(id));
    final writable = ref.watch(ledgerReadOnlyReasonProvider) == null;
    final images = ref.watch(homeLayoutProvider.select((layout) => layout.images));
    final members = {
      for (final m in ref.watch(membersProvider).value ?? const <Member>[]) m.id: m,
    };
    final repo = ref.read(eventRepositoryProvider);
    final e = event.asData?.value;

    Future<void> rename() async {
      final name = await askEventName(context, title: '改个名字', initial: e!.event.title);
      if (name != null && name.isNotEmpty) await repo.renameEvent(id, name);
    }

    Future<void> remove() async {
      final ok = await showDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: const Text('拆掉这件事？'),
          content: const Text('只是不再圈在一起。里面的账单和时光都还在原来的地方。'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('取消')),
            TextButton(
              key: const ValueKey('event-delete-ok'),
              onPressed: () => Navigator.pop(dialog, true),
              child: const Text('拆掉'),
            ),
          ],
        ),
      );
      if (ok != true) return;
      await repo.deleteEvent(id);
      if (context.mounted) Navigator.of(context).pop();
    }

    Widget takeOut(VoidCallback onTap) => TextButton(
      style: TextButton.styleFrom(
        foregroundColor: c.text2,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        minimumSize: const Size(0, 30),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      onPressed: onTap,
      child: const Text('移出', style: TextStyle(fontSize: 12.5)),
    );

    return Scaffold(
      backgroundColor: c.bg,
      appBar: AppBar(
        backgroundColor: c.bg,
        title: const Text('一件事'),
        actions: [
          if (writable && e != null)
            PopupMenuButton<String>(
              key: const ValueKey('event-menu'),
              onSelected: (action) => action == 'rename' ? rename() : remove(),
              itemBuilder: (_) => const [
                PopupMenuItem(value: 'rename', child: Text('改名')),
                PopupMenuItem(value: 'delete', child: Text('拆掉这件事')),
              ],
            ),
        ],
      ),
      body: SafeArea(
        child: event.when(
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (_, _) => LoadFailure(message: '没能读出来', onRetry: () => ref.invalidate(eventProvider(id))),
          data: (e) => e == null
              ? Center(child: Text('这件事已经不在了', style: TextStyle(color: c.text2)))
              : ListView(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(4, 0, 4, 14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(e.event.title, style: TextStyle(
                            color: c.text, fontSize: 23, fontWeight: FontWeight.w900, height: 1.3,
                          )),
                          const SizedBox(height: 4),
                          Text(e.isEmpty ? '还没圈东西进来' : '${eventRange(e)} · ${_counts(e)}',
                              style: TextStyle(color: c.text2, fontSize: 13)),
                        ],
                      ),
                    ),
                    if (e.bills.isNotEmpty)
                      ReceiptPaper(
                        color: c.surface,
                        elevation: 1.2,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Wrap(
                              alignment: WrapAlignment.spaceBetween,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                Text('一共花了', style: TextStyle(color: c.pInk, fontWeight: FontWeight.w800)),
                                Text(formatCents(e.spentCents, withSymbol: true), style: TextStyle(
                                  color: c.pInk, fontSize: 20, fontWeight: FontWeight.w900,
                                )),
                              ],
                            ),
                            Padding(
                              padding: const EdgeInsets.only(top: 8, bottom: 2),
                              child: DashedRule(color: c.pLine.withValues(alpha: 0.45)),
                            ),
                            for (final b in e.bills) _BillLine(
                              item: b,
                              trailing: writable ? takeOut(() => repo.detach(id, billUuid: b.bill.uuid)) : null,
                            ),
                          ],
                        ),
                      ),
                    for (final m in e.moments)
                      Padding(
                        padding: const EdgeInsets.only(top: 16),
                        child: PaperPage(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              MomentEntryView(
                                entry: m,
                                author: members[m.moment.memberId],
                                images: images,
                                showDate: true,
                                onTap: !writable
                                    ? null
                                    : () => Navigator.of(context).push(MaterialPageRoute<MomentSaved>(
                                        builder: (_) => MomentEditor(day: m.moment.occurredAt, moment: m),
                                      )),
                              ),
                              if (writable)
                                Align(
                                  alignment: Alignment.centerRight,
                                  child: takeOut(() => repo.detach(id, momentUuid: m.moment.uuid)),
                                ),
                            ],
                          ),
                        ),
                      ),
                    if (e.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 28),
                        child: Text('把这件事相关的账单和时光圈进来，就能看到一共花了多少。',
                            textAlign: TextAlign.center, style: TextStyle(color: c.text2, height: 1.6)),
                      ),
                    if (writable)
                      Padding(
                        padding: const EdgeInsets.only(top: 20),
                        child: FilledButton.icon(
                          key: const ValueKey('event-pick'),
                          style: FilledButton.styleFrom(minimumSize: const Size(0, 48)),
                          onPressed: () => Navigator.of(context).push(
                            MaterialPageRoute<void>(builder: (_) => EventPickerPage(event: e)),
                          ),
                          icon: const Icon(Icons.playlist_add_rounded),
                          label: const Text('圈进账单和时光'),
                        ),
                      ),
                  ],
                ),
        ),
      ),
    );
  }
}

/// 小票上的一行：哪天、什么、多少钱。点一下看原账单。
class _BillLine extends StatelessWidget {
  const _BillLine({required this.item, this.trailing, this.leading});

  final BillListItem item;
  final Widget? trailing;
  final Widget? leading;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final value = formatCents(item.netAmountCents, withSymbol: true);
    final amount = switch (item.bill.type) {
      BillType.expense => value,
      BillType.income => '收 $value',
      BillType.transfer => '转 $value',
    };
    final at = item.bill.occurredAt;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => context.push(AppRoutes.billDetailPath(item.bill.id)),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 5),
        child: Row(
          children: [
            ?leading,
            Text('${at.month}.${at.day}', style: TextStyle(color: c.text2, fontSize: 11.5)),
            const SizedBox(width: 8),
            Expanded(
              child: Text(billDisplayTitle(item.bill, item.category),
                  maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: c.text, fontSize: 14, fontWeight: FontWeight.w600)),
            ),
            const SizedBox(width: 8),
            Text(amount, style: TextStyle(color: c.text, fontSize: 14, fontWeight: FontWeight.w700)),
            ?trailing,
          ],
        ),
      ),
    );
  }
}

/// 从某个月的账单和时光里勾选，圈进一件事。已经在里面的打着勾、不能取消（要移出去回上一页）。
class EventPickerPage extends ConsumerStatefulWidget {
  const EventPickerPage({super.key, required this.event});

  final EventDetail event;

  @override
  ConsumerState<EventPickerPage> createState() => _EventPickerPageState();
}

class _EventPickerPageState extends ConsumerState<EventPickerPage> {
  // 默认翻到这件事所在的月份，新建的空事就是本月。
  late DateTime _month = monthRange(widget.event.range.$2).$1;
  final _bills = <String>{};
  final _moments = <String>{};
  late final _inBills = {for (final b in widget.event.bills) b.bill.uuid};
  late final _inMoments = {for (final m in widget.event.moments) m.moment.uuid};
  late Future<(List<BillListItem>, List<MomentWithImages>)> _loaded = _load();
  bool _saving = false;

  Future<(List<BillListItem>, List<MomentWithImages>)> _load() async {
    final end = DateTime(_month.year, _month.month + 1);
    return (
      await ref.read(billRepositoryProvider).getBillList(start: _month, end: end),
      await ref.read(momentRepositoryProvider).getMoments(start: _month, end: end),
    );
  }

  void _turn(int months) => setState(() {
    _month = DateTime(_month.year, _month.month + months);
    _loaded = _load();
  });

  Future<void> _save() async {
    setState(() => _saving = true);
    try {
      await ref.read(eventRepositoryProvider).attach(
        widget.event.event.id, billUuids: _bills, momentUuids: _moments,
      );
      if (mounted) Navigator.of(context).pop();
    } catch (_) {
      if (mounted) {
        setState(() => _saving = false);
        showAppSnack(context, '没能圈进去，请重试');
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final picked = _bills.length + _moments.length;
    final thisMonth = monthRange(DateTime.now()).$1;
    Widget check(bool inside, bool on, ValueChanged<bool> change) => Checkbox(
      value: inside || on,
      visualDensity: VisualDensity.compact,
      onChanged: inside || _saving ? null : (v) => setState(() => change(v ?? false)),
    );
    return Scaffold(
      backgroundColor: c.bg,
      appBar: AppBar(backgroundColor: c.bg, title: Text('圈进「${widget.event.event.title}」')),
      body: SafeArea(
        child: Column(
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                CandyIconButton(icon: Icons.chevron_left_rounded, tooltip: '上个月', size: 34, onTap: () => _turn(-1)),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  child: Text('${_month.year}年${_month.month}月',
                      style: TextStyle(color: c.pInk, fontWeight: FontWeight.w800)),
                ),
                CandyIconButton(
                  icon: Icons.chevron_right_rounded, tooltip: '下个月', size: 34,
                  onTap: _month.isBefore(thisMonth) ? () => _turn(1) : null,
                ),
              ],
            ),
            Expanded(
              child: FutureBuilder(
                future: _loaded,
                builder: (context, snapshot) {
                  final data = snapshot.data;
                  if (snapshot.hasError) return Center(child: Text('没能读出来', style: TextStyle(color: c.text2)));
                  if (data == null) return const Center(child: CircularProgressIndicator());
                  final (bills, moments) = data;
                  if (bills.isEmpty && moments.isEmpty) {
                    return Center(child: Text('这个月没有账单和时光', style: TextStyle(color: c.text2)));
                  }
                  final days = {
                    for (final b in bills) DateUtils.dateOnly(b.bill.occurredAt),
                    for (final m in moments) DateUtils.dateOnly(m.moment.occurredAt),
                  }.toList()..sort((a, b) => b.compareTo(a));
                  final today = DateUtils.dateOnly(DateTime.now());
                  return ListView(
                    padding: const EdgeInsets.fromLTRB(12, 4, 16, 24),
                    children: [
                      for (final day in days) ...[
                        Padding(
                          padding: const EdgeInsets.fromLTRB(8, 14, 0, 2),
                          child: Text(
                            switch (casualDay(day, today)) { (final main, final sub) => '$main $sub' },
                            style: TextStyle(color: c.text2, fontSize: 12.5, fontWeight: FontWeight.w700),
                          ),
                        ),
                        for (final m in moments.where((m) => DateUtils.isSameDay(m.moment.occurredAt, day)))
                          Row(
                            children: [
                              check(_inMoments.contains(m.moment.uuid), _moments.contains(m.moment.uuid),
                                  (on) => on ? _moments.add(m.moment.uuid) : _moments.remove(m.moment.uuid)),
                              Icon(Icons.auto_stories_outlined, size: 16, color: c.pLine),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  m.moment.title.isNotEmpty ? m.moment.title : m.moment.body,
                                  maxLines: 1, overflow: TextOverflow.ellipsis,
                                  style: TextStyle(color: c.text, fontSize: 14),
                                ),
                              ),
                            ],
                          ),
                        for (final b in bills.where((b) => DateUtils.isSameDay(b.bill.occurredAt, day)))
                          _BillLine(
                            item: b,
                            leading: check(_inBills.contains(b.bill.uuid), _bills.contains(b.bill.uuid),
                                (on) => on ? _bills.add(b.bill.uuid) : _bills.remove(b.bill.uuid)),
                          ),
                      ],
                    ],
                  );
                },
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 12),
              child: FilledButton(
                key: const ValueKey('event-pick-ok'),
                style: FilledButton.styleFrom(minimumSize: const Size(double.infinity, 48)),
                onPressed: picked == 0 || _saving ? null : _save,
                child: Text(picked == 0 ? '勾选要圈进来的' : '圈进 $picked 条'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
