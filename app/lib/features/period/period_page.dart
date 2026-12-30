import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/router/app_router.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/dates.dart';
import '../../core/utils/format.dart';
import '../../core/widgets/candy_widgets.dart';
import '../stats/stats_widgets.dart';
import 'period_calendar.dart';
import 'period_log.dart';
import 'period_store.dart';

/// 生理期：记下哪几天来了，按记录估算下一次。记录只在这台手机上。
class PeriodPage extends ConsumerStatefulWidget {
  const PeriodPage({super.key});

  @override
  ConsumerState<PeriodPage> createState() => _PeriodPageState();
}

class _PeriodPageState extends ConsumerState<PeriodPage> {
  /// 日历正在看的月份；空着就是今天所在的月份。
  DateTime? _month;

  DateTime get _today => periodDay(ref.read(periodTodayProvider)());

  void _back() {
    if (context.canPop()) {
      context.pop();
    } else {
      context.go(AppRoutes.settings);
    }
  }

  /// 今年的日子不写年份。
  String _date(DateTime d) =>
      d.year == _today.year ? '${d.month}月${d.day}日' : '${d.year}年${d.month}月${d.day}日';

  Future<void> _startToday() async {
    final today = _today;
    await ref.read(periodStoreProvider.notifier).startToday();
    if (!mounted) return;
    final span = ref.read(periodStoreProvider).spanOf(today);
    if (span == null) return;
    showAppSnack(
      context,
      span.end.isAfter(today)
          ? '记下了。先按 ${span.days} 天算，结束那天点「今天结束了」'
          : span.start.isBefore(today)
          ? '记下了，和前几天算同一次'
          : '记下了',
    );
  }

  Future<void> _endToday() async {
    final today = _today;
    await ref.read(periodStoreProvider.notifier).endToday();
    if (!mounted) return;
    final span = ref.read(periodStoreProvider).spanOf(today);
    if (span != null) showAppSnack(context, '记下了，这次到今天结束，一共 ${span.days} 天');
  }

  Future<void> _openDay(DateTime day) =>
      showCandySheet<void>(context, builder: (_) => _DaySheet(day: day));

  Future<void> _clearAll() async {
    final c = context.colors;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const ValueKey('period-clear-dialog'),
        backgroundColor: c.surface,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Text(
          '清空全部生理期记录？',
          style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text),
        ),
        content: Text(
          '记下的每一次经期，还有流量、疼痛和备注都会删掉，找不回来。',
          style: TextStyle(fontSize: 12, color: c.text2, height: 1.5),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text('取消', style: TextStyle(color: c.text2)),
          ),
          TextButton(
            key: const ValueKey('period-clear-confirm'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text('清空', style: TextStyle(color: c.dangerInk, fontWeight: FontWeight.w800)),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await ref.read(periodStoreProvider.notifier).clearAll();
    if (mounted) showAppSnack(context, '已清空生理期记录');
  }

  /// 状态卡片大字下面的那句。
  String _statusHint(PeriodOutlook o) {
    final date = o.status.date;
    switch (o.status.phase) {
      case PeriodPhase.empty:
        return '来的那天点「今天来了」，以前的可以在日历上点日子补记。记两次以上，就能按你自己的周期推算下一次。';
      case PeriodPhase.inPeriod:
        final span = o.log.spanOf(o.today)!;
        return span.end.isAfter(o.today)
            ? '${_date(span.start)}开始，先按 ${span.days} 天算（到 ${_date(span.end)}）'
            : '${_date(span.start)}开始，记到今天';
      case PeriodPhase.upcoming:
        return '预计 ${_date(date!)} ${weekdaysZh[date.weekday - 1]} 前后';
      case PeriodPhase.dueToday:
        return '按记录推算，大约就在今天前后';
      case PeriodPhase.late:
        return '原先预计 ${_date(date!)} ${weekdaysZh[date.weekday - 1]} 前后';
      case PeriodPhase.stale:
        return '最近一次记的是 ${_date(date!)}开始的那次。再记一次，就能接着推算。';
    }
  }

  String _statsNote(PeriodOutlook o) {
    if (o.log.periods.length < 2) {
      return '记录还不到两次，周期先按常见的 ${PeriodOutlook.defaultCycleDays} 天算，'
          '经期按 ${PeriodOutlook.defaultPeriodDays} 天；记多了就改用你自己的平均值。';
    }
    if (o.stats.cycleIsDefault) {
      return '几次记录隔得太久或太近，周期先按常见的 ${PeriodOutlook.defaultCycleDays} 天算。';
    }
    return '按最近 ${o.stats.cycleCount} 个周期算的。';
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final today = periodDay(ref.watch(periodTodayProvider)());
    final log = ref.watch(periodStoreProvider);
    final outlook = PeriodOutlook(log, today);
    final month = _month ?? DateTime(today.year, today.month);
    final history = outlook.history;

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
                    CandyIconButton(icon: Icons.chevron_left_rounded, tooltip: '返回', onTap: _back),
                    Expanded(
                      child: Center(
                        child: Text(
                          '生理期',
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
              child: ListView(
                padding: const EdgeInsets.fromLTRB(16, 6, 16, 24),
                children: [
                  Container(
                    key: const ValueKey('period-status'),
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
                        Text(
                          '今天 · ${dayLabel(today)}',
                          style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: c.text2),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          outlook.status.headline,
                          key: const ValueKey('period-status-headline'),
                          style: TextStyle(fontSize: 24, fontWeight: FontWeight.w900, color: c.text, height: 1.2),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          _statusHint(outlook),
                          key: const ValueKey('period-status-hint'),
                          style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: c.pInk, height: 1.45),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 10),
                  switch (outlook.quick) {
                    PeriodQuick.start => Align(
                      alignment: Alignment.centerLeft,
                      child: CandyPillButton(
                        key: const ValueKey('period-start-today'),
                        label: '今天来了',
                        icon: Icons.water_drop_rounded,
                        height: 38,
                        padding: const EdgeInsets.symmetric(horizontal: 18),
                        onTap: _startToday,
                      ),
                    ),
                    PeriodQuick.end => Align(
                      alignment: Alignment.centerLeft,
                      child: CandyPillButton(
                        key: const ValueKey('period-end-today'),
                        label: '今天结束了',
                        icon: Icons.check_rounded,
                        height: 38,
                        padding: const EdgeInsets.symmetric(horizontal: 18),
                        onTap: _endToday,
                      ),
                    ),
                    PeriodQuick.none => Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      child: Text(
                        '这次已经记到今天。要是明天还没结束，到时再点「今天来了」接着记。',
                        key: const ValueKey('period-quick-none'),
                        style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: c.text2, height: 1.5),
                      ),
                    ),
                  },
                  const SizedBox(height: 14),
                  StatsCard(
                    key: const ValueKey('period-calendar'),
                    padding: const EdgeInsets.fromLTRB(8, 8, 8, 12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        PeriodCalendar(
                          month: month,
                          outlook: outlook,
                          onMonthChanged: (m) => setState(() => _month = m),
                          onDayTap: _openDay,
                        ),
                        const SizedBox(height: 8),
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 4),
                          child: Text(
                            '点一天可以标记或取消。预测经期、易孕期和排卵日都是按记录估算的，会有偏差；'
                            '不是医疗建议，也不能用来避孕。',
                            key: const ValueKey('period-disclaimer'),
                            style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: c.text2, height: 1.5),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  StatsCard(
                    key: const ValueKey('period-stats'),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(
                              child: _Figure(
                                key: const ValueKey('period-avg-cycle'),
                                label: '平均周期',
                                value: '${outlook.stats.cycleDays} 天',
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: _Figure(
                                key: const ValueKey('period-avg-length'),
                                label: '平均经期',
                                value: '${outlook.stats.periodDays} 天',
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Text(
                          _statsNote(outlook),
                          key: const ValueKey('period-stats-note'),
                          style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: c.text2, height: 1.5),
                        ),
                      ],
                    ),
                  ),
                  if (history.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    StatsCard(
                      key: const ValueKey('period-history'),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          const StatsSectionTitle('最近几次'),
                          for (final past in history)
                            Padding(
                              key: ValueKey('period-history-${periodDayKey(past.span.start)}'),
                              padding: const EdgeInsets.only(top: 10),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    past.unfinished
                                        ? '${_date(past.span.start)}起'
                                        : past.span.days == 1
                                        ? _date(past.span.start)
                                        : '${_date(past.span.start)} – ${_date(past.span.end)}',
                                    style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800, color: c.text),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    [
                                      past.unfinished ? '还没结束，先按 ${past.span.days} 天算' : '${past.span.days} 天',
                                      if (past.cycleDays case final gap?)
                                        past.cycleCounted ? '隔 $gap 天到下一次' : '隔 $gap 天到下一次（没算进平均周期）',
                                    ].join(' · '),
                                    style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: c.text2),
                                  ),
                                ],
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                  const SizedBox(height: 14),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: Text(
                      '这些记录只存在这台手机上：不会同步给家人，不在账本备份里，也不会发给 AI。'
                      '清除应用数据或卸载应用后，记录就没有了。',
                      key: const ValueKey('period-privacy'),
                      style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: c.text2, height: 1.55),
                    ),
                  ),
                  if (!log.isEmpty)
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton(
                        key: const ValueKey('period-clear'),
                        onPressed: _clearAll,
                        child: Text(
                          '清空全部记录',
                          style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w800, color: c.dangerInk),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 一个数字：上面小字说是什么，下面大字是多少。
class _Figure extends StatelessWidget {
  const _Figure({super.key, required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: c.text2),
        ),
        const SizedBox(height: 2),
        Text(
          value,
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.w900, color: c.text, height: 1.15),
        ),
      ],
    );
  }
}

/// 点日历上一天弹出来的：标记或取消经期；是经期的话再选流量、疼痛，写一句备注。改了就存。
class _DaySheet extends ConsumerStatefulWidget {
  const _DaySheet({required this.day});

  final DateTime day;

  @override
  ConsumerState<_DaySheet> createState() => _DaySheetState();
}

class _DaySheetState extends ConsumerState<_DaySheet> {
  late final TextEditingController _note;

  @override
  void initState() {
    super.initState();
    _note = TextEditingController(text: ref.read(periodStoreProvider).detailOf(widget.day)?.note ?? '');
  }

  @override
  void dispose() {
    _note.dispose();
    super.dispose();
  }

  /// 存着的这一天的细节；改其中一项时其余的照旧。
  PeriodDay get _detail => ref.read(periodStoreProvider).detailOf(widget.day) ?? const PeriodDay();

  void _keep(PeriodDay detail) => ref.read(periodStoreProvider.notifier).setDayDetail(widget.day, detail);

  Widget _choice(AppColors c, String label, Widget picker) => Row(
    children: [
      Text(
        label,
        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: c.text2),
      ),
      const SizedBox(width: 12),
      Flexible(
        child: Align(
          alignment: Alignment.centerLeft,
          child: FittedBox(fit: BoxFit.scaleDown, child: picker),
        ),
      ),
    ],
  );

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final day = widget.day;
    final today = periodDay(ref.watch(periodTodayProvider)());
    final log = ref.watch(periodStoreProvider);
    final span = log.spanOf(day);
    final future = day.isAfter(today);
    final detail = log.detailOf(day) ?? const PeriodDay();
    final mark = PeriodOutlook(log, today).markOf(day);
    final state = switch (mark) {
      PeriodMark.period => '经期第 ${calendarDaysBetween(span!.start, day) + 1} 天',
      PeriodMark.predicted => '预计在经期（估算）',
      PeriodMark.fertile => '在估算的易孕期里',
      PeriodMark.ovulation => '估算的排卵日',
      PeriodMark.none => '没有标记',
    };
    final editable = span != null && !future;

    return SingleChildScrollView(
      child: Column(
        key: const ValueKey('period-day-sheet'),
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 4),
            child: Text(
              fullDateLabel(day),
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800, color: c.text),
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(left: 4, top: 2, bottom: 12),
            child: Text(
              state,
              key: const ValueKey('period-sheet-state'),
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w700,
                color: mark == PeriodMark.none ? c.text2 : c.pInk,
              ),
            ),
          ),
          if (future)
            Padding(
              padding: const EdgeInsets.only(left: 4),
              child: Text(
                '这一天还没到，到了再记。',
                key: const ValueKey('period-sheet-future'),
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: c.text2),
              ),
            )
          else if (span == null)
            Align(
              alignment: Alignment.centerLeft,
              child: CandyPillButton(
                key: const ValueKey('period-sheet-mark'),
                label: '标记为经期',
                icon: Icons.add_rounded,
                height: 36,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                onTap: () => ref.read(periodStoreProvider.notifier).markDay(day),
              ),
            )
          else ...[
            _choice(
              c,
              '流量',
              StatsSegmented<PeriodFlow?>(
                value: detail.flow,
                items: [
                  for (final f in PeriodFlow.values) (f, f.label, ValueKey('period-flow-${f.name}')),
                ],
                // 再点一下选中的就是不填。
                onChanged: (f) =>
                    _keep(PeriodDay(flow: f == _detail.flow ? null : f, pain: _detail.pain, note: _detail.note)),
              ),
            ),
            const SizedBox(height: 10),
            _choice(
              c,
              '疼痛',
              StatsSegmented<PeriodPain?>(
                value: detail.pain,
                items: [
                  for (final p in PeriodPain.values) (p, p.label, ValueKey('period-pain-${p.name}')),
                ],
                onChanged: (p) =>
                    _keep(PeriodDay(flow: _detail.flow, pain: p == _detail.pain ? null : p, note: _detail.note)),
              ),
            ),
            const SizedBox(height: 6),
            TextField(
              key: const ValueKey('period-note-field'),
              controller: _note,
              maxLength: 50,
              style: TextStyle(fontSize: 13, color: c.text),
              decoration: const InputDecoration(hintText: '备注（可选）', counterText: ''),
              onChanged: (text) => _keep(PeriodDay(flow: _detail.flow, pain: _detail.pain, note: text.trim())),
            ),
          ],
          const SizedBox(height: 10),
          Row(
            children: [
              if (editable)
                TextButton(
                  key: const ValueKey('period-sheet-unmark'),
                  onPressed: () {
                    _note.text = '';
                    ref.read(periodStoreProvider.notifier).unmarkDay(day);
                  },
                  child: Text(
                    '取消标记',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: c.dangerInk),
                  ),
                ),
              const Spacer(),
              CandyPillButton(
                key: const ValueKey('period-sheet-done'),
                label: '完成',
                height: 36,
                padding: const EdgeInsets.symmetric(horizontal: 18),
                onTap: () => Navigator.of(context).pop(),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
