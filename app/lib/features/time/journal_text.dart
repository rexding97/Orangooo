import '../../core/utils/format.dart';

/// 手账上的日期和时间，照人随手写的说法，不写成表格里的格式。

const _numerals = ['十二', '一', '两', '三', '四', '五', '六', '七', '八', '九', '十', '十一'];

String _period(int hour) => switch (hour) {
  < 5 => '凌晨',
  < 9 => '早上',
  < 11 => '上午',
  < 13 => '中午',
  < 17 => '下午',
  < 19 => '傍晚',
  _ => '晚上',
};

/// 「下午三点多」「晚上快十二点」。分钟只说个大概。
String casualTime(DateTime at) {
  final period = _period(at.hour);
  final hour = _numerals[at.hour % 12];
  return switch (at.minute) {
    < 8 => '$period$hour点',
    < 23 => '$period$hour点多',
    < 38 => '$period$hour点半',
    _ => '$period快${_numerals[(at.hour + 1) % 12]}点',
  };
}

/// 日期标签上的两行字：大的那行是最顺口的叫法，小的那行补上其余的。
///
/// 今天、昨天、前天直接这么叫；一周内的叫周几；再早的写几月几号；不是今年的带上年份。
(String main, String sub) casualDay(DateTime day, DateTime today) {
  final weekday = weekdaysZh[day.weekday - 1];
  final short = '${day.month}.${day.day}';
  final ago = DateTime(today.year, today.month, today.day)
      .difference(DateTime(day.year, day.month, day.day))
      .inDays;
  return switch (ago) {
    0 => ('今天', '$short $weekday'),
    1 => ('昨天', '$short $weekday'),
    2 => ('前天', '$short $weekday'),
    > 2 && < 7 => (weekday, short),
    _ when day.year == today.year => ('${day.month}月${day.day}日', weekday),
    _ => ('${day.year}.$short', weekday),
  };
}
