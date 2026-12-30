import '../../data/database/app_database.dart';
import '../../data/database/tables.dart';
import '../../data/repositories/models.dart';

/// 统计周期粒度：按月 / 按年。
enum StatsMode { month, year }

/// 统计口径：支出 / 收入。
enum StatsKind { expense, income }

/// 一个统计周期：[start, end)。月模式下 [anchor] 是当月 1 日，年模式下是 1 月 1 日。
class StatsPeriod {
  StatsPeriod(this.mode, DateTime anchor)
    : anchor = mode == StatsMode.month
          ? DateTime(anchor.year, anchor.month)
          : DateTime(anchor.year);

  final StatsMode mode;
  final DateTime anchor;

  DateTime get start => anchor;
  DateTime get end => mode == StatsMode.month
      ? DateTime(anchor.year, anchor.month + 1)
      : DateTime(anchor.year + 1);

  /// 当前所在周期。
  factory StatsPeriod.current(StatsMode mode, [DateTime? now]) =>
      StatsPeriod(mode, now ?? DateTime.now());

  StatsPeriod shift(int delta) => mode == StatsMode.month
      ? StatsPeriod(mode, DateTime(anchor.year, anchor.month + delta))
      : StatsPeriod(mode, DateTime(anchor.year + delta));

  StatsPeriod get previous => shift(-1);

  /// 切换粒度时尽量保持在同一时间附近。
  StatsPeriod withMode(StatsMode next, [DateTime? now]) {
    if (next == mode) return this;
    final current = StatsPeriod.current(next, now);
    if (next == StatsMode.year) return StatsPeriod(next, anchor);
    // 年 → 月：当年就落到本月，否则落到那年 12 月。
    if (anchor.year == current.anchor.year) return current;
    return StatsPeriod(next, DateTime(anchor.year, 12));
  }

  bool isCurrent([DateTime? now]) => this == StatsPeriod.current(mode, now);

  /// 本期还没过完时，上期「同期」的截止时间（不含）：上月 1 日到同一天 / 去年 1 月 1 日到同月同日。
  /// 本期已过完（翻看历史）时返回 null，表示和上期全期比。
  /// 上期没有同一天（如 3 月 31 日对 2 月）时截到上期最后一天。
  DateTime? previousSameSpanEnd([DateTime? now]) {
    final n = now ?? DateTime.now();
    if (!isCurrent(n)) return null;
    final prev = previous;
    if (mode == StatsMode.month) {
      final day = n.day.clamp(1, prev.bucketCount);
      return DateTime(prev.anchor.year, prev.anchor.month, day + 1);
    }
    final daysInMonth = DateTime(prev.anchor.year, n.month + 1, 0).day;
    return DateTime(prev.anchor.year, n.month, n.day.clamp(1, daysInMonth) + 1);
  }

  /// 能否往后翻（不能超过当前周期）。
  bool canGoNext([DateTime? now]) =>
      !shift(1).start.isAfter(StatsPeriod.current(mode, now).start);

  /// 周期内的桶数：月 = 天数，年 = 12。
  int get bucketCount => mode == StatsMode.month
      ? DateTime(anchor.year, anchor.month + 1, 0).day
      : 12;

  int bucketOf(DateTime t) => mode == StatsMode.month ? t.day - 1 : t.month - 1;

  /// 已经过去（含今天/本月）的桶数，用于算日均 / 月均。
  int elapsedBuckets([DateTime? now]) {
    final n = now ?? DateTime.now();
    if (!isCurrent(n)) return bucketCount;
    return mode == StatsMode.month ? n.day : n.month;
  }

  String label([DateTime? now]) {
    final n = now ?? DateTime.now();
    if (mode == StatsMode.year) return '${anchor.year}年';
    return anchor.year == n.year
        ? '${anchor.month}月'
        : '${anchor.year}年${anchor.month}月';
  }

  /// 「本月 / 上月 / 今年 / 去年」之类的称呼，用于对比文案。
  String get unitName => mode == StatsMode.month ? '月' : '年';

  @override
  bool operator ==(Object other) =>
      other is StatsPeriod && other.mode == mode && other.anchor == anchor;

  @override
  int get hashCode => Object.hash(mode, anchor);
}

/// 二级分类（或一级分类本身直接记账）的占比。
class SubCategoryShare {
  const SubCategoryShare({
    required this.category,
    required this.cents,
    required this.count,
  });

  /// 为 null 表示直接记在一级分类上（显示「直接记在 xx」）。
  final Category? category;
  final int cents;
  final int count;
}

/// 一级分类的占比。[topCategory] 为 null 表示「未分类」。
class CategoryShare {
  const CategoryShare({
    required this.topCategory,
    required this.cents,
    required this.count,
    required this.children,
  });

  final Category? topCategory;
  final int cents;
  final int count;

  /// 按金额降序。
  final List<SubCategoryShare> children;

  /// 稳定 id：未分类为 0。
  int get id => topCategory?.id ?? 0;
  String get name => topCategory?.name ?? '未分类';

  /// 只有一个「直接记在一级分类上」的子项时不需要展开。
  bool get hasBreakdown =>
      children.length > 1 ||
      (children.length == 1 && children.first.category != null);
}

/// 某个口径（支出 / 收入）下的分类与趋势统计。
class KindBreakdown {
  const KindBreakdown({
    required this.totalCents,
    required this.count,
    required this.categories,
    required this.buckets,
  });

  final int totalCents;
  final int count;

  /// 按金额降序（同额按笔数、名称）。
  final List<CategoryShare> categories;

  /// 每天（月模式）/ 每月（年模式）的净额。
  final List<int> buckets;

  /// 用于占比的分母：只算正数金额（扣完是 0 的分类不参与占比）。
  int get positiveTotal =>
      categories.fold(0, (sum, c) => sum + (c.cents > 0 ? c.cents : 0));

  double shareOf(CategoryShare c) {
    final total = positiveTotal;
    if (total <= 0 || c.cents <= 0) return 0;
    return c.cents / total;
  }
}

/// 成员对比：某成员本期的净支出 / 净收入。
class MemberShare {
  const MemberShare({
    required this.member,
    required this.expenseCents,
    required this.incomeCents,
    this.removed = false,
  });

  /// 为 null 表示「未指定」成员，[removed] 时是删掉的成员。
  final Member? member;

  /// 成员已经删掉的账单合成一行，分摊合计才对得上总额。
  final bool removed;
  final int expenseCents;
  final int incomeCents;
}

/// 统计页一次数据变化只算一次的完整快照。
class StatsSnapshot {
  const StatsSnapshot({
    required this.summary,
    required this.previousSummary,
    required this.expense,
    required this.income,
    required this.members,
    this.previousIsSameSpan = false,
    this.previousFailed = false,
  });

  final MonthSummary summary;

  /// 用来对比的上期汇总；[previousIsSameSpan] 为 true 时只含上期「同期」的账单。
  /// 上期未返回或读取失败时为 null，只有确实读到空列表才按零比较。
  final MonthSummary? previousSummary;
  final bool previousFailed;

  /// 本期还没过完，对比的是上期同期（而不是上期全期），文案要写「同期」。
  final bool previousIsSameSpan;
  final KindBreakdown expense;
  final KindBreakdown income;

  /// 按成员排序（与成员表顺序一致）：所有成员都列出（没账单的为 0），
  /// 另有「未指定成员」的账单时追加一行。
  final List<MemberShare> members;

  KindBreakdown of(StatsKind kind) =>
      kind == StatsKind.expense ? expense : income;
}

BillType _billTypeOf(StatsKind kind) =>
    kind == StatsKind.expense ? BillType.expense : BillType.income;

/// 账单的一级分类（分类本身就是一级时返回自己）。
Category? topCategoryOf(Category? category, Map<int, Category> byId) {
  if (category == null) return null;
  final parentId = category.parentId;
  if (parentId == null) return category;
  return byId[parentId] ?? category;
}

KindBreakdown computeKindBreakdown({
  required List<BillListItem> items,
  required StatsKind kind,
  required StatsPeriod period,
  required Map<int, Category> categoryById,
}) {
  final type = _billTypeOf(kind);
  final buckets = List<int>.filled(period.bucketCount, 0);
  final topCents = <int, int>{};
  final topCount = <int, int>{};
  final topCat = <int, Category?>{};
  // topId -> (subKey -> [cents, count])，subKey 为 -1 表示直接记在一级上。
  final subs = <int, Map<int, List<int>>>{};
  final subCat = <int, Category>{};
  var total = 0;
  var count = 0;

  for (final item in items) {
    // 不计入收支的不进分类占比和趋势。
    if (item.bill.type != type || !item.counted) continue;
    final net = item.netAmountCents;
    total += net;
    count++;
    final b = period.bucketOf(item.bill.occurredAt);
    if (b >= 0 && b < buckets.length) buckets[b] += net;

    // 优先用最新的分类表（改名/改父级后能立即反映）。
    final rawCat = item.bill.categoryId == null
        ? null
        : (categoryById[item.bill.categoryId] ?? item.category);
    final top = topCategoryOf(rawCat, categoryById);
    final topId = top?.id ?? 0;
    topCat[topId] = top;
    topCents[topId] = (topCents[topId] ?? 0) + net;
    topCount[topId] = (topCount[topId] ?? 0) + 1;
    final subKey = (rawCat == null || rawCat.id == top?.id) ? -1 : rawCat.id;
    if (subKey != -1) subCat[subKey] = rawCat!;
    final bucket = subs.putIfAbsent(topId, () => <int, List<int>>{});
    final acc = bucket.putIfAbsent(subKey, () => [0, 0]);
    acc[0] += net;
    acc[1] += 1;
  }

  final categories =
      <CategoryShare>[
        for (final topId in topCents.keys)
          CategoryShare(
            topCategory: topCat[topId],
            cents: topCents[topId]!,
            count: topCount[topId]!,
            children:
                (subs[topId]!.entries
                    .map(
                      (e) => SubCategoryShare(
                        category: e.key == -1 ? null : subCat[e.key],
                        cents: e.value[0],
                        count: e.value[1],
                      ),
                    )
                    .toList()
                  ..sort((a, b) {
                    final byCents = b.cents.compareTo(a.cents);
                    if (byCents != 0) return byCents;
                    return b.count.compareTo(a.count);
                  })),
          ),
      ]..sort((a, b) {
        final byCents = b.cents.compareTo(a.cents);
        if (byCents != 0) return byCents;
        final byCount = b.count.compareTo(a.count);
        if (byCount != 0) return byCount;
        final sortA = a.topCategory?.sort ?? 1 << 30;
        final sortB = b.topCategory?.sort ?? 1 << 30;
        return sortA.compareTo(sortB);
      });

  return KindBreakdown(
    totalCents: total,
    count: count,
    categories: categories,
    buckets: buckets,
  );
}

/// 把当前周期与上一周期的账单一次性汇总成统计快照。
/// [previousCutoff] 非空时上期只统计这个时间之前的账单（上期同期对比）。
StatsSnapshot computeStatsSnapshot({
  required List<BillListItem> current,
  required List<BillListItem>? previous,
  required StatsPeriod period,
  required List<Category> categories,
  required List<Member> members,
  DateTime? previousCutoff,
  bool previousFailed = false,
}) {
  final byId = {for (final c in categories) c.id: c};
  final memberExpense = <int, int>{};
  final memberIncome = <int, int>{};
  final seen = <int>{};
  for (final item in current) {
    if (!item.counted) continue;
    final id = item.bill.memberId ?? 0;
    switch (item.bill.type) {
      case BillType.expense:
        memberExpense[id] = (memberExpense[id] ?? 0) + item.netAmountCents;
        seen.add(id);
      case BillType.income:
        memberIncome[id] = (memberIncome[id] ?? 0) + item.netAmountCents;
        seen.add(id);
      case BillType.transfer:
        break;
    }
  }
  final removed = seen.difference({0, for (final m in members) m.id});
  int sumOf(Map<int, int> by) => removed.fold(0, (sum, id) => sum + (by[id] ?? 0));
  final memberShares = <MemberShare>[
    for (final m in members)
      MemberShare(
        member: m,
        expenseCents: memberExpense[m.id] ?? 0,
        incomeCents: memberIncome[m.id] ?? 0,
      ),
    if (seen.contains(0))
      MemberShare(
        member: null,
        expenseCents: memberExpense[0] ?? 0,
        incomeCents: memberIncome[0] ?? 0,
      ),
    if (removed.isNotEmpty)
      MemberShare(
        member: null,
        removed: true,
        expenseCents: sumOf(memberExpense),
        incomeCents: sumOf(memberIncome),
      ),
  ];

  return StatsSnapshot(
    summary: summarizeBillItems(current),
    previousSummary: previous == null ? null : summarizeBillItems(
      previousCutoff == null
          ? previous
          : previous.where((it) => it.bill.occurredAt.isBefore(previousCutoff)),
    ),
    previousIsSameSpan: previousCutoff != null,
    previousFailed: previousFailed,
    expense: computeKindBreakdown(
      items: current,
      kind: StatsKind.expense,
      period: period,
      categoryById: byId,
    ),
    income: computeKindBreakdown(
      items: current,
      kind: StatsKind.income,
      period: period,
      categoryById: byId,
    ),
    members: memberShares,
  );
}

/// 某个分类下的账单：[topCategoryId] 为 0 表示未分类；
/// [subCategoryId] 非空时只看该二级分类（等于一级 id 时表示直接记在一级上的）。
bool billMatchesCategory(
  BillListItem item, {
  required StatsKind kind,
  required int topCategoryId,
  int? subCategoryId,
  required Map<int, Category> categoryById,
}) {
  // 和 [computeKindBreakdown] 同一个口径：点进去看到的账单加起来要等于那一块的金额。
  if (item.bill.type != _billTypeOf(kind) || !item.counted) return false;
  final rawCat = item.bill.categoryId == null
      ? null
      : (categoryById[item.bill.categoryId] ?? item.category);
  final top = topCategoryOf(rawCat, categoryById);
  if ((top?.id ?? 0) != topCategoryId) return false;
  if (subCategoryId == null) return true;
  return (rawCat?.id ?? 0) == subCategoryId;
}
