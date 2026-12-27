// 按日历算天，不按 24 小时算：有夏令时的地方，一天可能是 23 或 25 小时。

/// 第二天零点，用作「到这天为止」的排他终点。
DateTime nextDay(DateTime day) => DateTime(day.year, day.month, day.day + 1);

/// 从 [from] 那天到 [to] 那天差几天，同一天是 0。
int calendarDaysBetween(DateTime from, DateTime to) =>
    DateTime.utc(to.year, to.month, to.day).difference(DateTime.utc(from.year, from.month, from.day)).inDays;
