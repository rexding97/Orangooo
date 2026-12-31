import 'dart:convert';

import '../../core/utils/dates.dart';

// 生理期记录的数据和推算。不依赖界面，也不自己去取「今天」：要用的地方把日子传进来，方便单独测试。

/// 只留年月日。记录里的日子都是这样的。
DateTime periodDay(DateTime d) => DateTime(d.year, d.month, d.day);

/// 存盘和界面 key 用的写法：2026-12-30。
String periodDayKey(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

/// 按日历往后（负数往前）数几天，不按 24 小时算。
DateTime _plus(DateTime day, int days) => DateTime(day.year, day.month, day.day + days);

final _dayPattern = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$');

DateTime? _parseDay(Object? raw) {
  if (raw is! String) return null;
  final m = _dayPattern.firstMatch(raw);
  if (m == null) return null;
  final y = int.parse(m[1]!), month = int.parse(m[2]!), d = int.parse(m[3]!);
  final day = DateTime(y, month, d);
  // 2 月 30 日这种会被悄悄进位成 3 月，不认。
  return day.year == y && day.month == month && day.day == d ? day : null;
}

/// 流量。
enum PeriodFlow {
  light('少'),
  medium('中'),
  heavy('多');

  const PeriodFlow(this.label);
  final String label;
}

/// 疼痛。
enum PeriodPain {
  none('无'),
  mild('轻'),
  strong('重');

  const PeriodPain(this.label);
  final String label;
}

/// 经期里某一天顺手记的：流量、疼痛、一句备注，都可以不填。
class PeriodDay {
  const PeriodDay({this.flow, this.pain, this.note = ''});

  final PeriodFlow? flow;
  final PeriodPain? pain;
  final String note;

  bool get isEmpty => flow == null && pain == null && note.isEmpty;

  Map<String, dynamic> toJson() => {
    if (flow != null) 'flow': flow!.name,
    if (pain != null) 'pain': pain!.name,
    if (note.isNotEmpty) 'note': note,
  };

  /// 认不出的选项当作没填。
  static PeriodDay? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final note = raw['note'];
    return PeriodDay(
      flow: PeriodFlow.values.where((e) => e.name == raw['flow']).firstOrNull,
      pain: PeriodPain.values.where((e) => e.name == raw['pain']).firstOrNull,
      note: note is String ? note : '',
    );
  }

  @override
  bool operator ==(Object other) =>
      other is PeriodDay && other.flow == flow && other.pain == pain && other.note == note;

  @override
  int get hashCode => Object.hash(flow, pain, note);
}

/// 一次经期：从 [start] 到 [end]，两头都算，只到天。
class PeriodSpan {
  PeriodSpan(DateTime start, DateTime end) : start = periodDay(start), end = periodDay(end);

  final DateTime start;
  final DateTime end;

  /// 一共几天。
  int get days => calendarDaysBetween(start, end) + 1;

  bool contains(DateTime day) {
    final d = periodDay(day);
    return !d.isBefore(start) && !d.isAfter(end);
  }

  @override
  bool operator ==(Object other) => other is PeriodSpan && other.start == start && other.end == end;

  @override
  int get hashCode => Object.hash(start, end);

  @override
  String toString() => '${periodDayKey(start)}..${periodDayKey(end)}';
}

/// 全部生理期记录。改动都返回新的一份，原来那份不变。
class PeriodLog {
  PeriodLog._(this.periods, this.details);

  /// 经期按开始日排好，连着的（中间一天都没空）并成一次；细节只留经期里的那些天。
  factory PeriodLog({
    Iterable<PeriodSpan> periods = const [],
    Map<DateTime, PeriodDay> details = const {},
  }) {
    final sorted = [
      for (final p in periods)
        if (!p.end.isBefore(p.start)) p,
    ]..sort((a, b) => a.start.compareTo(b.start));
    final merged = <PeriodSpan>[];
    for (final p in sorted) {
      final last = merged.lastOrNull;
      if (last != null && !p.start.isAfter(_plus(last.end, 1))) {
        if (p.end.isAfter(last.end)) merged[merged.length - 1] = PeriodSpan(last.start, p.end);
      } else {
        merged.add(p);
      }
    }
    final kept = <DateTime, PeriodDay>{
      for (final e in details.entries)
        if (!e.value.isEmpty && merged.any((p) => p.contains(e.key))) periodDay(e.key): e.value,
    };
    return PeriodLog._(List.unmodifiable(merged), Map.unmodifiable(kept));
  }

  static final PeriodLog empty = PeriodLog._(const [], const {});

  /// 从早到晚，互不相连。
  final List<PeriodSpan> periods;

  /// 某一天的细节，只有经期里的日子才有。
  final Map<DateTime, PeriodDay> details;

  bool get isEmpty => periods.isEmpty;

  /// [day] 在哪一次经期里；不在就是空。
  PeriodSpan? spanOf(DateTime day) {
    for (final p in periods) {
      if (p.contains(day)) return p;
    }
    return null;
  }

  bool has(DateTime day) => spanOf(day) != null;

  PeriodDay? detailOf(DateTime day) => details[periodDay(day)];

  /// 把 [day] 记成经期。和前后的日子挨着就并成同一次；中间空一天以上就是另一次。
  PeriodLog mark(DateTime day) =>
      has(day) ? this : PeriodLog(periods: [...periods, PeriodSpan(day, day)], details: details);

  /// 取消 [day]。夹在一次经期中间，就把那次拆成两次；这一天的细节一起去掉。
  ///
  /// 给了 [today] 时，「今天来了」先预留到后面、还没到的那几天不单独留下。
  PeriodLog unmark(DateTime day, {DateTime? today}) {
    final d = periodDay(day);
    final hit = spanOf(d);
    if (hit == null) return this;
    final after = _plus(d, 1);
    final keepAfter = hit.end.isAfter(d) && (today == null || !after.isAfter(periodDay(today)));
    return PeriodLog(
      periods: [
        for (final p in periods)
          if (p != hit) p,
        if (hit.start.isBefore(d)) PeriodSpan(hit.start, _plus(d, -1)),
        if (keepAfter) PeriodSpan(after, hit.end),
      ],
      details: details,
    );
  }

  /// 「今天来了」。昨天还在经期，就是同一次，只多记今天；
  /// 否则从今天新开一次，先按 [days] 天预留，等「今天结束了」再定下来。
  PeriodLog startOn(DateTime today, {required int days}) {
    final t = periodDay(today);
    if (has(t)) return this;
    final length = has(_plus(t, -1)) ? 1 : days.clamp(1, PeriodOutlook.maxProvisionalDays);
    return PeriodLog(periods: [...periods, PeriodSpan(t, _plus(t, length - 1))], details: details);
  }

  /// 「今天结束了」：今天所在的这次经期到今天为止。今天不在经期里就不变。
  PeriodLog endOn(DateTime today) {
    final t = periodDay(today);
    final hit = spanOf(t);
    if (hit == null || hit.end == t) return this;
    return PeriodLog(
      periods: [
        for (final p in periods)
          if (p != hit) p,
        PeriodSpan(hit.start, t),
      ],
      details: details,
    );
  }

  /// 记下经期里某一天的细节；全空就是清掉。不在经期里的日子不记。
  PeriodLog withDetail(DateTime day, PeriodDay detail) =>
      has(day) ? PeriodLog(periods: periods, details: {...details, periodDay(day): detail}) : this;

  Map<String, dynamic> toJson() => {
    'v': 1,
    'periods': [
      for (final p in periods) {'start': periodDayKey(p.start), 'end': periodDayKey(p.end)},
    ],
    'days': {
      for (final d in details.keys.toList()..sort()) periodDayKey(d): details[d]!.toJson(),
    },
  };

  String encode() => jsonEncode(toJson());

  /// 读存下来的记录。整份读不懂就当作没有记录，某一条读不懂就跳过那一条，不会抛错。
  static PeriodLog parse(String? raw) {
    if (raw == null || raw.isEmpty) return empty;
    final Object? json;
    try {
      json = jsonDecode(raw);
    } on FormatException {
      return empty;
    }
    if (json is! Map) return empty;
    final periods = <PeriodSpan>[];
    if (json['periods'] case final List list) {
      for (final item in list) {
        if (item is! Map) continue;
        final start = _parseDay(item['start']);
        final end = _parseDay(item['end']);
        if (start == null || end == null || end.isBefore(start)) continue;
        periods.add(PeriodSpan(start, end));
      }
    }
    final details = <DateTime, PeriodDay>{};
    if (json['days'] case final Map days) {
      for (final e in days.entries) {
        final day = _parseDay(e.key);
        final detail = PeriodDay.fromJson(e.value);
        if (day != null && detail != null) details[day] = detail;
      }
    }
    return PeriodLog(periods: periods, details: details);
  }

  @override
  bool operator ==(Object other) => other is PeriodLog && other.encode() == encode();

  @override
  int get hashCode => encode().hashCode;
}

/// 平均周期和平均经期。
class PeriodStats {
  const PeriodStats({
    required this.cycleDays,
    required this.periodDays,
    required this.cycleCount,
    required this.periodCount,
  });

  /// 两次开始之间隔几天。
  final int cycleDays;

  /// 一次经期几天。
  final int periodDays;

  /// 各用了几个算出来的；0 表示记录不够，用的是常见值。
  final int cycleCount;
  final int periodCount;

  bool get cycleIsDefault => cycleCount == 0;
  bool get periodIsDefault => periodCount == 0;
}

enum PeriodPhase { empty, inPeriod, upcoming, dueToday, late, stale }

/// 今天的状态。
class PeriodStatus {
  const PeriodStatus(this.phase, {this.days = 0, this.date});

  final PeriodPhase phase;

  /// 经期第几天 / 还有几天 / 晚了几天。
  final int days;

  /// 经期中是这次的开始日，有一阵没记是最近一次的开始日，其余是推算的下次开始日。
  final DateTime? date;

  /// 页面顶上的大字。
  String get headline => switch (phase) {
    PeriodPhase.empty => '还没有记录',
    PeriodPhase.inPeriod => '经期第 $days 天',
    PeriodPhase.upcoming => '距下次大约还有 $days 天',
    PeriodPhase.dueToday => '预计今天来',
    PeriodPhase.late => '大约晚了 $days 天',
    PeriodPhase.stale => '有一阵没记了',
  };

  /// 「我的」里那一行的小字。
  String get brief => switch (phase) {
    PeriodPhase.empty => '记下来，帮你推算下次',
    PeriodPhase.upcoming => '大约还有 $days 天',
    _ => headline,
  };
}

/// 日历上一天画成什么。
enum PeriodMark { none, period, predicted, fertile, ovulation }

/// 页面上的快捷按钮该出哪一个。
enum PeriodQuick { start, end, none }

/// 「最近几次」里的一行。
class PeriodPast {
  const PeriodPast({required this.span, required this.cycleDays, required this.unfinished});

  final PeriodSpan span;

  /// 到下一次开始隔了几天；最近一次还没有下一次，是空。
  final int? cycleDays;

  /// 「今天来了」预留的天数还没过完，结束日还不算数。
  final bool unfinished;

  /// 隔太久的多半是中间漏记了，隔太近的多半是同一次中间断了一天，都不算进平均周期。
  bool get cycleCounted => cycleDays != null && PeriodOutlook.countsAsCycle(cycleDays!);
}

/// 站在 [today] 这一天看一份记录：平均值、状态、往后的推算。都是估算。
class PeriodOutlook {
  PeriodOutlook._({
    required this.log,
    required this.today,
    required this.stats,
    required this.status,
    required this.nextStart,
    required this.predicted,
    required this.fertile,
    required this.ovulation,
  });

  /// 记录不到两次时用的常见值。
  static const defaultCycleDays = 28;
  static const defaultPeriodDays = 5;

  /// 平均值最多看最近几个周期。
  static const sampleCycles = 6;

  /// 往后推算几次。
  static const forecastCycles = 3;

  /// 排卵日估在下次开始前第 14 天，易孕期是排卵日前 5 天到后 1 天。
  static const ovulationBeforeNext = 14;
  static const fertileBefore = 5;
  static const fertileAfter = 1;

  /// 两次开始隔了这么多天以上，多半是中间漏记了；不到这么多天，多半是同一次中间断了一天。
  /// 这两种都不算进平均周期，免得把推算带偏。
  static const maxCycleDays = 60;
  static const minCycleDays = 10;

  static bool countsAsCycle(int days) => days >= minCycleDays && days <= maxCycleDays;

  /// 比推算的晚了这么多天以上，不再说「晚了几天」，也不再往后推算。
  static const staleAfterDays = 60;

  /// 「今天来了」最多先预留这么多天。
  static const maxProvisionalDays = 14;

  factory PeriodOutlook(PeriodLog log, DateTime now) {
    final today = periodDay(now);
    final stats = _statsOf(log, today);
    if (log.isEmpty) {
      return PeriodOutlook._(
        log: log,
        today: today,
        stats: stats,
        status: const PeriodStatus(PeriodPhase.empty),
        nextStart: null,
        predicted: const [],
        fertile: const [],
        ovulation: const [],
      );
    }
    final lastStart = log.periods.last.start;
    final next = _plus(lastStart, stats.cycleDays);
    final late = calendarDaysBetween(next, today);
    final stale = late > staleAfterDays;
    final current = log.spanOf(today);
    final status = current != null
        ? PeriodStatus(
            PeriodPhase.inPeriod,
            days: calendarDaysBetween(current.start, today) + 1,
            date: current.start,
          )
        : stale
        ? PeriodStatus(PeriodPhase.stale, days: late, date: lastStart)
        : late > 0
        ? PeriodStatus(PeriodPhase.late, days: late, date: next)
        : late == 0
        ? PeriodStatus(PeriodPhase.dueToday, date: next)
        : PeriodStatus(PeriodPhase.upcoming, days: -late, date: next);
    final starts = [
      if (!stale)
        for (var k = 1; k <= forecastCycles; k++) _plus(lastStart, stats.cycleDays * k),
    ];
    final ovulation = [for (final s in starts) _plus(s, -ovulationBeforeNext)];
    return PeriodOutlook._(
      log: log,
      today: today,
      stats: stats,
      status: status,
      nextStart: next,
      predicted: [for (final s in starts) PeriodSpan(s, _plus(s, stats.periodDays - 1))],
      fertile: [for (final o in ovulation) PeriodSpan(_plus(o, -fertileBefore), _plus(o, fertileAfter))],
      ovulation: ovulation,
    );
  }

  final PeriodLog log;
  final DateTime today;
  final PeriodStats stats;
  final PeriodStatus status;

  /// 最近一次开始日加平均周期；可能已经过了（晚了）。没有记录时是空。
  final DateTime? nextStart;

  /// 往后几次推算的经期，以及对应的易孕期和排卵日。
  final List<PeriodSpan> predicted;
  final List<PeriodSpan> fertile;
  final List<DateTime> ovulation;

  static PeriodStats _statsOf(PeriodLog log, DateTime today) {
    final all = log.periods;
    if (all.length < 2) {
      return const PeriodStats(
        cycleDays: defaultCycleDays,
        periodDays: defaultPeriodDays,
        cycleCount: 0,
        periodCount: 0,
      );
    }
    // 6 个周期要 7 次记录。
    final recent = all.length > sampleCycles + 1 ? all.sublist(all.length - sampleCycles - 1) : all;
    final cycles = [
      for (var i = 1; i < recent.length; i++) calendarDaysBetween(recent[i - 1].start, recent[i].start),
    ].where(countsAsCycle).toList();
    // 「今天来了」预留的天数还没过完的那次，长度还不算数。
    final lengths = [
      for (final p in all.reversed.take(sampleCycles))
        if (!p.end.isAfter(today)) p.days,
    ];
    return PeriodStats(
      cycleDays: cycles.isEmpty ? defaultCycleDays : _mean(cycles),
      periodDays: lengths.isEmpty ? defaultPeriodDays : _mean(lengths),
      cycleCount: cycles.length,
      periodCount: lengths.length,
    );
  }

  static int _mean(List<int> values) => (values.reduce((a, b) => a + b) / values.length).round();

  /// 今天不在经期里：出「今天来了」。在经期里而且预留到了后面：出「今天结束了」。
  /// 已经记到今天为止：两个都不用出。
  PeriodQuick get quick {
    final current = log.spanOf(today);
    if (current == null) return PeriodQuick.start;
    return current.end.isAfter(today) ? PeriodQuick.end : PeriodQuick.none;
  }

  /// 日历上 [day] 怎么画。记下的经期优先；还没到的日子（包括预留的那几天）只算预测。
  PeriodMark markOf(DateTime day) {
    final d = periodDay(day);
    if (log.has(d)) return d.isAfter(today) ? PeriodMark.predicted : PeriodMark.period;
    if (!d.isBefore(today) && predicted.any((p) => p.contains(d))) return PeriodMark.predicted;
    if (ovulation.contains(d)) return PeriodMark.ovulation;
    if (fertile.any((p) => p.contains(d))) return PeriodMark.fertile;
    return PeriodMark.none;
  }

  /// 最近几次，新的在前。
  List<PeriodPast> get history {
    final all = log.periods;
    return [
      for (var i = all.length - 1; i >= 0 && i >= all.length - sampleCycles; i--)
        PeriodPast(
          span: all[i],
          cycleDays: i + 1 < all.length ? calendarDaysBetween(all[i].start, all[i + 1].start) : null,
          unfinished: all[i].end.isAfter(today),
        ),
    ];
  }
}
