import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/theme/theme_controller.dart';
import 'period_log.dart';

/// 「今天」从这里取；测试里换成固定的日子。
final periodTodayProvider = Provider<DateTime Function()>((ref) => DateTime.now);

/// 生理期记录的存取。
///
/// 这是私人健康记录：只放在这台手机的本机设置里，一个键，所有账本共用。
/// 不进账本数据库，所以不会同步给家人，也不在账本备份里；AI 助手读不到，也改不了。
class PeriodStore extends Notifier<PeriodLog> {
  static const prefsKey = 'period_log_v1';

  /// 存着的内容读不懂时当作没有记录，原样留着不动，等用户真的记了东西才换掉。
  @override
  PeriodLog build() => PeriodLog.parse(ref.watch(sharedPreferencesProvider).getString(prefsKey));

  DateTime get _today => periodDay(ref.read(periodTodayProvider)());

  /// 把 [day] 记成经期；还没到的日子不能记。
  Future<void> markDay(DateTime day) async {
    if (periodDay(day).isAfter(_today)) return;
    await _change((log) => log.mark(day));
  }

  Future<void> unmarkDay(DateTime day) {
    final today = _today;
    return _change((log) => log.unmark(day, today: today));
  }

  /// 「今天来了」：新开的一次先按平均经期天数预留。
  Future<void> startToday() {
    final today = _today;
    return _change((log) => log.startOn(today, days: PeriodOutlook(log, today).stats.periodDays));
  }

  /// 「今天结束了」。
  Future<void> endToday() {
    final today = _today;
    return _change((log) => log.endOn(today));
  }

  Future<void> setDayDetail(DateTime day, PeriodDay detail) => _change((log) => log.withDetail(day, detail));

  Future<void> clearAll() async {
    final prefs = ref.read(sharedPreferencesProvider);
    state = PeriodLog.empty;
    await prefs.remove(prefsKey);
  }

  Future<void> _change(PeriodLog Function(PeriodLog log) edit) async {
    final prefs = ref.read(sharedPreferencesProvider);
    // 每本账各有一套界面状态，这份记录却是共用的：改之前以存着的为准，免得盖掉在另一本账里刚记的。
    final before = PeriodLog.parse(prefs.getString(prefsKey));
    final next = edit(before);
    state = next;
    if (next == before) return;
    if (next.isEmpty) {
      await prefs.remove(prefsKey);
    } else {
      await prefs.setString(prefsKey, next.encode());
    }
  }
}

/// 没人看的时候不留着，下次打开重新读：换到另一本账再回来，看到的也是最新的。
final periodStoreProvider = NotifierProvider.autoDispose<PeriodStore, PeriodLog>(PeriodStore.new);

/// 「我的」里那一行的小字：几个字说现在的状态。
String periodBrief(PeriodLog log, DateTime now) => PeriodOutlook(log, now).status.brief;
