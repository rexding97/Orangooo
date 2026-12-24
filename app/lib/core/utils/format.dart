// 中文日期/时间展示工具。

const List<String> weekdaysZh = ['周一', '周二', '周三', '周四', '周五', '周六', '周日'];

String two(int n) => n.toString().padLeft(2, '0');

String timeLabel(DateTime d) => '${two(d.hour)}:${two(d.minute)}';

String dayLabel(DateTime d) => '${d.month}月${d.day}日 ${weekdaysZh[d.weekday - 1]}';

String monthDayLabel(DateTime d) => '${d.month}月${d.day}日 ${weekdaysZh[d.weekday - 1]}';

String shortDateTime(DateTime d) => '${d.month}-${d.day} ${timeLabel(d)}';

String dateTimeLabel(DateTime d) =>
    '${d.month}月${d.day}日 ${weekdaysZh[d.weekday - 1]} ${timeLabel(d)}';

String fullDateLabel(DateTime d) =>
    '${d.year}年${d.month}月${d.day}日 ${weekdaysZh[d.weekday - 1]}';

/// 当前自然月的 [start, end)，end 不含。
(DateTime, DateTime) monthRange(DateTime now) => (
      DateTime(now.year, now.month, 1),
      DateTime(now.year, now.month + 1, 1),
    );

String friendlyDate(DateTime now) =>
    '${now.month}月${now.day}日 · ${weekdaysZh[now.weekday - 1]}';
