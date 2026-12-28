import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/database/app_database.dart';
import '../../data/providers.dart';
import '../../data/repositories/models.dart';
import 'stats_models.dart';

/// 统计页的查询条件（周期 + 筛选）。record 自带值相等，可直接做 family 参数。
typedef StatsQuery = ({
  StatsPeriod period,
  int? memberId,
  int? tagId,
  int? accountId,
});

typedef _RangeQuery = ({
  DateTime start,
  DateTime end,
  int? memberId,
  int? tagId,
  int? accountId,
});

/// 某个时间段内（已按筛选条件过滤）的账单；同步/编辑后自动刷新。
final _statsBillsProvider =
    StreamProvider.autoDispose.family<List<BillListItem>, _RangeQuery>(
  (ref, q) => ref.watch(billRepositoryProvider).watchBillList(
        start: q.start,
        end: q.end,
        memberId: q.memberId,
        tagId: q.tagId,
        accountId: q.accountId,
      ),
);

_RangeQuery _rangeOf(StatsQuery q, StatsPeriod p) => (
      start: p.start,
      end: p.end,
      memberId: q.memberId,
      tagId: q.tagId,
      accountId: q.accountId,
    );

/// 只重新订阅失败的时间段，保留筛选条件。
void retryStatsPeriod(WidgetRef ref, StatsQuery query, StatsPeriod period) {
  ref.invalidate(_statsBillsProvider(_rangeOf(query, period)));
}

/// 当前周期的账单（分类下钻列表也用它，保证和统计数字一致）。
final statsPeriodBillsProvider = Provider.autoDispose
    .family<AsyncValue<List<BillListItem>>, StatsQuery>(
  (ref, q) => ref.watch(_statsBillsProvider(_rangeOf(q, q.period))),
);

/// 统计快照：只在账单 / 分类 / 成员数据变化时重新汇总一次，build 里直接读结果。
final statsSnapshotProvider =
    Provider.autoDispose.family<AsyncValue<StatsSnapshot>, StatsQuery>((ref, q) {
  final current = ref.watch(_statsBillsProvider(_rangeOf(q, q.period)));
  final previous =
      ref.watch(_statsBillsProvider(_rangeOf(q, q.period.previous)));
  final categories = ref.watch(categoriesProvider).value ?? const <Category>[];
  final members = ref.watch(membersProvider).value ?? const <Member>[];
  if (current.hasError) {
    return AsyncValue.error(current.error!, current.stackTrace ?? StackTrace.current);
  }
  final cur = current.value;
  // 本期可用就先显示，环比单独区分加载、失败和真实空列表。
  if (cur == null) {
    return const AsyncValue.loading();
  }
  return AsyncValue.data(
    computeStatsSnapshot(
      current: cur,
      previous: previous.hasError ? null : previous.value,
      previousFailed: previous.hasError && !previous.isLoading,
      period: q.period,
      categories: categories,
      members: members,
      // 本期没过完时只和上期同期比（见 StatsPeriod.previousSameSpanEnd）。
      previousCutoff: q.period.previousSameSpanEnd(),
    ),
  );
});
