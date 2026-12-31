import 'package:material_ui/material_ui.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../stats/stats_widgets.dart';
import 'period_log.dart';

/// 一种标记的样子：底色、描边、字色，以及是圆的还是圆角方的。
///
/// 不只靠颜色区分：记下的经期是实心圆，预测的是空心圆，易孕期是圆角方块，排卵日再加一圈边。
({Color? fill, Color? line, Color ink, bool round}) _look(AppColors c, PeriodMark mark) => switch (mark) {
  PeriodMark.period => (fill: c.danger, line: null, ink: c.surface, round: true),
  PeriodMark.predicted => (fill: c.dangerTint, line: c.tint(c.danger, 0.6), ink: c.dangerInk, round: true),
  PeriodMark.fertile => (fill: c.tint(c.warning, 0.22), line: null, ink: c.text, round: false),
  PeriodMark.ovulation => (fill: c.tint(c.warning, 0.22), line: c.warningInk, ink: c.warningInk, round: false),
  PeriodMark.none => (fill: null, line: null, ink: c.text, round: true),
};

BoxDecoration _decoration(({Color? fill, Color? line, Color ink, bool round}) look, {double corner = 9}) =>
    BoxDecoration(
      color: look.fill,
      shape: look.round ? BoxShape.circle : BoxShape.rectangle,
      borderRadius: look.round ? null : BorderRadius.circular(corner),
      border: look.line == null ? null : Border.all(color: look.line!, width: 1.3),
    );

String _markLabel(PeriodMark mark) => switch (mark) {
  PeriodMark.period => '经期',
  PeriodMark.predicted => '预测经期',
  PeriodMark.fertile => '易孕期',
  PeriodMark.ovulation => '排卵日',
  PeriodMark.none => '',
};

/// 月历：周一开头，一格一天，点一天回调 [onDayTap]。
class PeriodCalendar extends StatelessWidget {
  const PeriodCalendar({
    super.key,
    required this.month,
    required this.outlook,
    required this.onMonthChanged,
    required this.onDayTap,
  });

  /// 正在看的月份，取当月 1 号。
  final DateTime month;
  final PeriodOutlook outlook;
  final ValueChanged<DateTime> onMonthChanged;
  final ValueChanged<DateTime> onDayTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final today = outlook.today;
    final thisMonth = DateTime(today.year, today.month);
    final away = month.year != thisMonth.year || month.month != thisMonth.month;
    final daysInMonth = DateTime(month.year, month.month + 1, 0).day;
    // 1 号前面空几格。
    final lead = DateTime(month.year, month.month).weekday - 1;
    final weeks = ((lead + daysInMonth) / 7).ceil();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            StatsArrow(
              key: const ValueKey('period-prev-month'),
              icon: Icons.chevron_left_rounded,
              onTap: () => onMonthChanged(DateTime(month.year, month.month - 1)),
            ),
            Expanded(
              child: Semantics(
                button: away,
                hint: away ? '回到本月' : null,
                child: GestureDetector(
                  key: const ValueKey('period-month-label'),
                  behavior: HitTestBehavior.opaque,
                  onTap: away ? () => onMonthChanged(thisMonth) : null,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Column(
                      children: [
                        Text(
                          '${month.year}年${month.month}月',
                          textAlign: TextAlign.center,
                          style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800, color: c.text),
                        ),
                        if (away)
                          Text(
                            '回到本月',
                            style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w700, color: c.pInk),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            StatsArrow(
              key: const ValueKey('period-next-month'),
              icon: Icons.chevron_right_rounded,
              onTap: () => onMonthChanged(DateTime(month.year, month.month + 1)),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Row(
          children: [
            for (final name in const ['一', '二', '三', '四', '五', '六', '日'])
              Expanded(
                child: Text(
                  name,
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: c.text2),
                ),
              ),
          ],
        ),
        const SizedBox(height: 2),
        for (var week = 0; week < weeks; week++)
          Row(
            children: [
              for (var i = week * 7 - lead + 1; i <= week * 7 - lead + 7; i++)
                Expanded(
                  child: AspectRatio(
                    aspectRatio: 1,
                    child: i < 1 || i > daysInMonth
                        ? const SizedBox()
                        : _DayCell(
                            day: DateTime(month.year, month.month, i),
                            outlook: outlook,
                            onTap: onDayTap,
                          ),
                  ),
                ),
            ],
          ),
        const SizedBox(height: 8),
        const PeriodLegend(),
      ],
    );
  }
}

class _DayCell extends StatelessWidget {
  const _DayCell({required this.day, required this.outlook, required this.onTap});

  final DateTime day;
  final PeriodOutlook outlook;
  final ValueChanged<DateTime> onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final mark = outlook.markOf(day);
    final look = _look(c, mark);
    final isToday = day == outlook.today;
    final hasDetail = outlook.log.detailOf(day) != null;
    final marked = mark != PeriodMark.none;
    return Semantics(
      button: true,
      excludeSemantics: true,
      label: [
        '${day.month}月${day.day}日',
        if (isToday) '今天',
        if (marked) _markLabel(mark),
        if (hasDetail) '有记录',
      ].join('，'),
      child: GestureDetector(
        key: ValueKey('period-day-${periodDayKey(day)}'),
        behavior: HitTestBehavior.opaque,
        onTap: () => onTap(day),
        child: Padding(
          padding: const EdgeInsets.all(2.5),
          child: DecoratedBox(
            decoration: _decoration(look),
            child: Stack(
              alignment: Alignment.center,
              children: [
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 3),
                    child: Text(
                      // 今天写成「今」，不靠颜色也认得出。
                      isToday ? '今' : '${day.day}',
                      style: TextStyle(
                        fontSize: 12.5,
                        height: 1.1,
                        fontWeight: marked || isToday ? FontWeight.w800 : FontWeight.w600,
                        color: isToday && !marked ? c.pInk : look.ink,
                      ),
                    ),
                  ),
                ),
                if (hasDetail)
                  Align(
                    alignment: const Alignment(0, 0.78),
                    child: Container(
                      width: 3.5,
                      height: 3.5,
                      decoration: BoxDecoration(color: look.ink, shape: BoxShape.circle),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 日历下面的图例。
class PeriodLegend extends StatelessWidget {
  const PeriodLegend({super.key});

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Wrap(
      key: const ValueKey('period-legend'),
      spacing: 12,
      runSpacing: 6,
      children: [
        for (final mark in const [
          PeriodMark.period,
          PeriodMark.predicted,
          PeriodMark.fertile,
          PeriodMark.ovulation,
        ])
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(width: 13, height: 13, decoration: _decoration(_look(c, mark), corner: 3.5)),
              const SizedBox(width: 4),
              Text(
                _markLabel(mark),
                style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: c.text2),
              ),
            ],
          ),
      ],
    );
  }
}
