import 'dart:convert';

import 'package:chengtuan_ledger/core/router/app_router.dart';
import 'package:chengtuan_ledger/core/services/app_info_service.dart';
import 'package:chengtuan_ledger/core/theme/app_themes.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/data/backup/backup_time.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_providers.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/features/period/period_log.dart';
import 'package:chengtuan_ledger/features/period/period_page.dart';
import 'package:chengtuan_ledger/features/period/period_store.dart';
import 'package:chengtuan_ledger/features/settings/settings_page.dart';
import 'package:chengtuan_ledger/sync/sync_backend.dart';
import 'package:chengtuan_ledger/sync/sync_providers.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'ledger_ui_fakes.dart';
import 'test_fonts.dart';

// 生理期记录：推算逻辑、存取、页面和「我的」里的入口。日期都是编的。

DateTime day(String iso) => DateTime.parse(iso);

/// 「2026-12-01..2026-12-05」这样写一次经期。
PeriodLog logOf(List<String> spans) => PeriodLog(
  periods: [
    for (final s in spans) PeriodSpan(day(s.split('..').first), day(s.split('..').last)),
  ],
);

List<String> shown(PeriodLog log) => [for (final p in log.periods) '$p'];

/// 从 [first] 开始，隔 [gaps] 天来一次，每次 [lengths] 天。
PeriodLog chain(String first, List<int> gaps, List<int> lengths) {
  var start = day(first);
  final spans = <PeriodSpan>[];
  for (var i = 0; i < lengths.length; i++) {
    if (i > 0) start = DateTime(start.year, start.month, start.day + gaps[i - 1]);
    spans.add(PeriodSpan(start, DateTime(start.year, start.month, start.day + lengths[i] - 1)));
  }
  return PeriodLog(periods: spans);
}

String stored(PeriodLog log) => log.encode();

void main() {
  setUpAll(() async {
    // 「我的」页的假账本各开一个内存数据库。
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    await loadTestFonts();
  });

  group('标记：合并和拆分', () {
    test('挨着的日子并成一次；中间空一天就是两次；补上空的那天又并回一次', () {
      final log = PeriodLog.empty.mark(day('2026-12-02')).mark(day('2026-12-01')).mark(day('2026-12-04'));
      expect(shown(log), ['2026-12-01..2026-12-02', '2026-12-04..2026-12-04']);
      expect(shown(log.mark(day('2026-12-03'))), ['2026-12-01..2026-12-04']);
      expect(log.mark(day('2026-12-02')), log, reason: '已经标过的再标一次不变');
      expect(shown(PeriodLog.empty.mark(DateTime(2026, 12, 1, 23, 59))), ['2026-12-01..2026-12-01'], reason: '只看日子');
    });

    test('取消中间一天拆成两次；取消两头只是变短；只有一天的整次没了', () {
      final log = logOf(['2026-12-01..2026-12-05']);
      expect(shown(log.unmark(day('2026-12-03'))), ['2026-12-01..2026-12-02', '2026-12-04..2026-12-05']);
      expect(shown(log.unmark(day('2026-12-01'))), ['2026-12-02..2026-12-05']);
      expect(shown(log.unmark(day('2026-12-05'))), ['2026-12-01..2026-12-04']);
      expect(logOf(['2026-12-01..2026-12-01']).unmark(day('2026-12-01')).isEmpty, isTrue);
      expect(log.unmark(day('2026-11-20')), log, reason: '本来就没标的日子');
    });

    test('细节只跟着经期里的日子：取消那天就没了，不在经期里的记不上，全空就是清掉', () {
      final log = logOf(['2026-12-01..2026-12-05'])
          .withDetail(day('2026-12-03'), const PeriodDay(flow: PeriodFlow.heavy, note: '累'))
          .withDetail(day('2026-12-05'), const PeriodDay(pain: PeriodPain.mild));
      expect(log.detailOf(day('2026-12-03')), const PeriodDay(flow: PeriodFlow.heavy, note: '累'));
      final split = log.unmark(day('2026-12-03'));
      expect(split.detailOf(day('2026-12-03')), isNull);
      expect(split.detailOf(day('2026-12-05'))?.pain, PeriodPain.mild);
      expect(log.withDetail(day('2026-12-09'), const PeriodDay(note: '不在经期')), log);
      expect(log.withDetail(day('2026-12-03'), const PeriodDay()).detailOf(day('2026-12-03')), isNull);
    });
  });

  group('今天来了 / 今天结束了', () {
    final today = day('2026-12-30');

    test('新开一次先按平均天数预留；昨天还在经期就接在那一次后面，只多记今天', () {
      expect(shown(PeriodLog.empty.startOn(today, days: 5)), ['2026-12-30..2027-01-03']);
      expect(shown(logOf(['2026-12-27..2026-12-29']).startOn(today, days: 5)), ['2026-12-27..2026-12-30']);
      expect(
        shown(logOf(['2026-12-26..2026-12-28']).startOn(today, days: 5)),
        ['2026-12-26..2026-12-28', '2026-12-30..2027-01-03'],
        reason: '空了一天，是新的一次',
      );
      final running = logOf(['2026-12-29..2026-12-31']);
      expect(running.startOn(today, days: 5), running, reason: '今天已经在经期里');
      expect(PeriodLog.empty.startOn(today, days: 40).periods.single.days, PeriodOutlook.maxProvisionalDays);
    });

    test('结束：预留到后面的日子去掉，这次到今天为止', () {
      final started = PeriodLog.empty.startOn(day('2026-12-28'), days: 5);
      expect(shown(started), ['2026-12-28..2027-01-01']);
      final ended = started.endOn(today);
      expect(shown(ended), ['2026-12-28..2026-12-30']);
      expect(ended.endOn(today), ended);
      expect(started.endOn(day('2027-01-05')), started, reason: '今天不在经期里');
    });

    test('只出该出的那个按钮', () {
      final started = PeriodLog.empty.startOn(day('2026-12-28'), days: 5);
      expect(PeriodOutlook(PeriodLog.empty, today).quick, PeriodQuick.start);
      expect(PeriodOutlook(started, today).quick, PeriodQuick.end);
      expect(PeriodOutlook(started.endOn(today), today).quick, PeriodQuick.none);
      expect(PeriodOutlook(started, day('2027-01-01')).quick, PeriodQuick.none, reason: '预留的最后一天');
      expect(PeriodOutlook(started, day('2027-01-02')).quick, PeriodQuick.start);
    });

    test('取消今天时，预留到后面还没到的日子不单独留下', () {
      final started = PeriodLog.empty.startOn(day('2026-12-28'), days: 5);
      expect(shown(started.unmark(today, today: today)), ['2026-12-28..2026-12-29']);
      expect(
        shown(started.unmark(day('2026-12-29'), today: today)),
        ['2026-12-28..2026-12-28', '2026-12-30..2027-01-01'],
        reason: '今天起的还在',
      );
      expect(PeriodLog.empty.startOn(today, days: 5).unmark(today, today: today).isEmpty, isTrue);
    });
  });

  group('平均周期和平均经期', () {
    final today = day('2026-12-20');

    test('没有记录、只有一次：用常见的 28 天和 5 天，并说明是默认值', () {
      for (final log in [
        PeriodLog.empty,
        logOf(['2026-12-01..2026-12-07']),
      ]) {
        final stats = PeriodOutlook(log, today).stats;
        expect((stats.cycleDays, stats.periodDays), (28, 5));
        expect((stats.cycleIsDefault, stats.periodIsDefault), (true, true));
      }
    });

    test('两次：一个周期', () {
      final stats = PeriodOutlook(logOf(['2026-11-01..2026-11-04', '2026-12-01..2026-12-06']), today).stats;
      expect((stats.cycleDays, stats.periodDays), (30, 5));
      expect((stats.cycleCount, stats.periodCount), (1, 2));
      expect(stats.cycleIsDefault, isFalse);
    });

    test('七次：六个周期全用上；八次：只看最近六个', () {
      // 周期 26 28 30 27 29 30，平均 28.3；最近六次经期 5 5 6 4 5 7，平均 5.3。
      final seven = chain('2026-01-05', [26, 28, 30, 27, 29, 30], [12, 5, 5, 6, 4, 5, 7]);
      expect(shown(seven).last, '2026-06-24..2026-06-30');
      var stats = PeriodOutlook(seven, today).stats;
      expect((stats.cycleDays, stats.periodDays), (28, 5));
      expect((stats.cycleCount, stats.periodCount), (6, 6));

      // 再往前多一次，隔了 40 天：要是算进去，平均周期就成了 30。
      final eight = chain('2025-11-26', [40, 26, 28, 30, 27, 29, 30], [3, 12, 5, 5, 6, 4, 5, 7]);
      expect(eight.periods, hasLength(8));
      stats = PeriodOutlook(eight, today).stats;
      expect((stats.cycleDays, stats.periodDays), (28, 5));
      expect(stats.cycleCount, 6);
    });

    test('隔了 60 天以上多半是漏记，不到 10 天多半是同一次断了一天，都不算进平均周期', () {
      final gap = logOf(['2026-06-01..2026-06-05', '2026-09-01..2026-09-04']);
      var stats = PeriodOutlook(gap, today).stats;
      expect((stats.cycleDays, stats.cycleIsDefault), (28, true));
      expect((stats.periodDays, stats.periodIsDefault), (5, false));
      stats = PeriodOutlook(gap.mark(day('2026-09-30')), today).stats;
      expect((stats.cycleDays, stats.cycleCount), (29, 1));
      final past = PeriodOutlook(gap, today).history;
      expect([for (final p in past) (p.cycleDays, p.cycleCounted)], [(null, false), (92, false)]);

      // 一次经期中间取消了一天，成了隔 3 天的两次：平均周期还是 28，不会变成 15 天半。
      final split = logOf(['2026-11-03..2026-11-07', '2026-12-01..2026-12-06']).unmark(day('2026-12-03'));
      expect(shown(split).skip(1), ['2026-12-01..2026-12-02', '2026-12-04..2026-12-06']);
      stats = PeriodOutlook(split, today).stats;
      expect((stats.cycleDays, stats.cycleCount), (28, 1));
    });

    test('预留天数还没过完的那一次，长度先不算进平均经期', () {
      final log = logOf(['2026-11-02..2026-11-08']).startOn(day('2026-12-01'), days: 5);
      final stats = PeriodOutlook(log, day('2026-12-02')).stats;
      expect((stats.cycleDays, stats.periodDays, stats.periodCount), (29, 7, 1));
      expect(PeriodOutlook(log, day('2026-12-05')).stats.periodDays, 6, reason: '过完了就算');
    });
  });

  group('推算', () {
    // 周期 28 天，经期 5 天。
    final log = logOf(['2026-11-03..2026-11-07', '2026-12-01..2026-12-05']);

    test('下次 = 最近一次开始 + 平均周期，往后推三次；排卵日是下次前 14 天，易孕期是排卵日前 5 天到后 1 天', () {
      final o = PeriodOutlook(log, day('2026-12-17'));
      expect(o.nextStart, day('2026-12-29'));
      expect([for (final p in o.predicted) '$p'], [
        '2026-12-29..2027-01-02',
        '2027-01-26..2027-01-30',
        '2027-02-23..2027-02-27',
      ]);
      expect(o.ovulation, [day('2026-12-15'), day('2027-01-12'), day('2027-02-09')]);
      expect([for (final p in o.fertile) '$p'], [
        '2026-12-10..2026-12-16',
        '2027-01-07..2027-01-13',
        '2027-02-04..2027-02-10',
      ]);
      expect((o.status.phase, o.status.days, o.status.date), (PeriodPhase.upcoming, 12, day('2026-12-29')));
      expect(o.status.headline, '距下次大约还有 12 天');
      expect(o.status.brief, '大约还有 12 天');
    });

    test('日历上每天画成什么：记下的、预测的、易孕期、排卵日各不一样', () {
      final o = PeriodOutlook(log, day('2026-12-17'));
      final marks = {
        '2026-12-03': PeriodMark.period,
        '2026-12-06': PeriodMark.none,
        '2026-12-09': PeriodMark.none,
        '2026-12-10': PeriodMark.fertile,
        '2026-12-15': PeriodMark.ovulation,
        '2026-12-16': PeriodMark.fertile,
        '2026-12-17': PeriodMark.none,
        '2026-12-29': PeriodMark.predicted,
        '2027-01-02': PeriodMark.predicted,
        '2027-01-03': PeriodMark.none,
        '2027-01-12': PeriodMark.ovulation,
      };
      expect({for (final d in marks.keys) d: o.markOf(day(d))}, marks);
    });

    test('「今天来了」预留的日子还没到，只画成预测的，不和记下的一样', () {
      final started = PeriodLog.empty.startOn(day('2026-12-30'), days: 5);
      final o = PeriodOutlook(started, day('2026-12-31'));
      expect(o.markOf(day('2026-12-30')), PeriodMark.period);
      expect(o.markOf(day('2026-12-31')), PeriodMark.period);
      expect(o.markOf(day('2027-01-01')), PeriodMark.predicted);
      expect(o.markOf(day('2027-01-03')), PeriodMark.predicted);
      expect((o.status.phase, o.status.days), (PeriodPhase.inPeriod, 2));
      expect(o.status.headline, '经期第 2 天');
      expect(o.status.brief, '经期第 2 天');
    });

    test('推算的日子到了：预计今天来；过了：大约晚了几天，过去的预测不再画', () {
      final due = PeriodOutlook(log, day('2026-12-29'));
      expect((due.status.phase, due.status.headline), (PeriodPhase.dueToday, '预计今天来'));
      expect(due.markOf(day('2026-12-29')), PeriodMark.predicted);

      final late = PeriodOutlook(log, day('2027-01-01'));
      expect((late.status.phase, late.status.days, late.status.date), (PeriodPhase.late, 3, day('2026-12-29')));
      expect(late.status.headline, '大约晚了 3 天');
      expect(late.status.brief, '大约晚了 3 天');
      expect(late.markOf(day('2026-12-30')), PeriodMark.none);
      expect(late.markOf(day('2027-01-01')), PeriodMark.predicted);
      expect(late.markOf(day('2027-01-26')), PeriodMark.predicted);
    });

    test('晚了两个月以上：只说有一阵没记了，不再往后推算', () {
      final o = PeriodOutlook(log, day('2027-03-15'));
      expect((o.status.phase, o.status.date), (PeriodPhase.stale, day('2026-12-01')));
      expect(o.status.headline, '有一阵没记了');
      expect(o.predicted, isEmpty);
      expect(o.fertile, isEmpty);
      expect(o.markOf(day('2027-03-20')), PeriodMark.none);
      expect(o.markOf(day('2026-12-02')), PeriodMark.period);
    });

    test('没有记录：不推算', () {
      final o = PeriodOutlook(PeriodLog.empty, day('2026-12-17'));
      expect((o.status.phase, o.nextStart), (PeriodPhase.empty, null));
      expect(o.predicted, isEmpty);
      expect(o.status.brief, '记下来，帮你推算下次');
      expect(o.history, isEmpty);
    });

    test('最近几次最多六条，新的在前，带上到下一次隔了几天', () {
      final o = PeriodOutlook(
        chain('2025-11-26', [40, 26, 28, 30, 27, 29, 30], [3, 12, 5, 5, 6, 4, 5, 7]),
        day('2026-07-01'),
      );
      expect([for (final p in o.history) ('${p.span}', p.cycleDays)], [
        ('2026-06-24..2026-06-30', null),
        ('2026-05-25..2026-05-29', 30),
        ('2026-04-26..2026-04-29', 29),
        ('2026-03-30..2026-04-04', 27),
        ('2026-02-28..2026-03-04', 30),
        ('2026-01-31..2026-02-04', 28),
      ]);
    });
  });

  group('跨月、跨年、闰年', () {
    test('一次经期跨年：天数照日历算', () {
      final span = PeriodSpan(day('2026-12-30'), day('2027-01-02'));
      expect(span.days, 4);
      expect(span.contains(day('2027-01-01')), isTrue);
      expect(shown(PeriodLog.empty.mark(day('2026-12-31')).mark(day('2027-01-01'))), ['2026-12-31..2027-01-01']);
    });

    test('2 月底：闰年有 29 日，平年 28 日挨着 3 月 1 日', () {
      final leap = PeriodLog.empty.mark(day('2028-02-28')).mark(day('2028-03-01'));
      expect(leap.periods, hasLength(2));
      expect(shown(leap.mark(day('2028-02-29'))), ['2028-02-28..2028-03-01']);
      expect(shown(PeriodLog.empty.mark(day('2027-02-28')).mark(day('2027-03-01'))), ['2027-02-28..2027-03-01']);
      expect(shown(logOf(['2028-02-27..2028-03-02']).unmark(day('2028-02-29'))), [
        '2028-02-27..2028-02-28',
        '2028-03-01..2028-03-02',
      ]);
    });

    test('周期和推算跨年', () {
      final o = PeriodOutlook(logOf(['2026-12-10..2026-12-14', '2027-01-08..2027-01-12']), day('2027-01-20'));
      expect(o.stats.cycleDays, 29);
      expect(o.nextStart, day('2027-02-06'));
      expect((o.status.phase, o.status.days), (PeriodPhase.upcoming, 17));

      // 只有一次，按 28 天算，下次落在明年。
      final single = PeriodOutlook(logOf(['2026-12-10..2026-12-14']), day('2026-12-30'));
      expect(single.nextStart, day('2027-01-07'));
      expect(single.status.days, 8);
      expect(single.ovulation.first, day('2026-12-24'));
      expect('${single.fertile.first}', '2026-12-19..2026-12-25');
      expect('${single.predicted.last}', '2027-03-04..2027-03-08');
    });
  });

  group('存盘的写法', () {
    test('写出去再读回来是一样的', () {
      final log = logOf(['2026-11-03..2026-11-07', '2026-12-30..2027-01-02'])
          .withDetail(day('2026-12-31'), const PeriodDay(flow: PeriodFlow.medium, pain: PeriodPain.strong, note: '想喝热的'))
          .withDetail(day('2026-11-03'), const PeriodDay(flow: PeriodFlow.light));
      expect(jsonDecode(log.encode()), {
        'v': 1,
        'periods': [
          {'start': '2026-11-03', 'end': '2026-11-07'},
          {'start': '2026-12-30', 'end': '2027-01-02'},
        ],
        'days': {
          '2026-11-03': {'flow': 'light'},
          '2026-12-31': {'flow': 'medium', 'pain': 'strong', 'note': '想喝热的'},
        },
      });
      final back = PeriodLog.parse(log.encode());
      expect(back, log);
      expect(back.detailOf(day('2026-12-31')), log.detailOf(day('2026-12-31')));
    });

    test('读不懂的内容不会出错，当作没有记录', () {
      for (final raw in [
        null,
        '',
        '不是 JSON',
        '{',
        '[]',
        '"x"',
        '42',
        'null',
        '{"periods":"x","days":[1]}',
        '{"periods":[1,"a",null,{"start":1},{"start":"2026-12-05"},{"start":"2026-12-05","end":"2026-12-01"},'
            '{"start":"2026-02-30","end":"2026-03-01"},{"start":"26-1-1","end":"26-1-2"}],"days":{"2026-12-05":{"flow":"light"}}}',
      ]) {
        expect(PeriodLog.parse(raw).isEmpty, isTrue, reason: '$raw');
        expect(PeriodLog.parse(raw).details, isEmpty, reason: '$raw');
      }
    });

    test('有一部分读得懂：留下读得懂的；重叠的并起来；认不出的选项当作没填', () {
      final log = PeriodLog.parse(
        jsonEncode({
          'v': 9,
          'periods': [
            {'start': '2026-12-03', 'end': '2026-12-05'},
            {'start': '坏的', 'end': '2026-12-01'},
            {'start': '2026-12-01', 'end': '2026-12-03'},
            {'start': '2026-11-01', 'end': '2026-11-01', 'extra': true},
          ],
          'days': {
            '2026-12-02': {'flow': 'flood', 'pain': 'mild', 'note': 7},
            '2026-12-20': {'flow': 'light'},
            '乱写': {'flow': 'light'},
            '2026-12-04': '不是对象',
          },
        }),
      );
      expect(shown(log), ['2026-11-01..2026-11-01', '2026-12-01..2026-12-05']);
      expect(log.details.keys, [day('2026-12-02')]);
      expect(log.detailOf(day('2026-12-02')), const PeriodDay(pain: PeriodPain.mild));
    });
  });

  group('存取', () {
    Future<(ProviderContainer, SharedPreferences)> open(Map<String, Object> values, String today) async {
      SharedPreferences.setMockInitialValues(values);
      final prefs = await SharedPreferences.getInstance();
      final container = ProviderContainer(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(prefs),
          periodTodayProvider.overrideWithValue(() => day(today).add(const Duration(hours: 9))),
        ],
      );
      addTearDown(container.dispose);
      // 页面开着的时候才留着状态，这里替页面听着。
      container.listen(periodStoreProvider, (_, _) {});
      return (container, prefs);
    }

    test('只用一个键，存在本机设置里', () async {
      final (c, prefs) = await open({}, '2026-12-30');
      await c.read(periodStoreProvider.notifier).markDay(day('2026-12-28'));
      expect(prefs.getKeys(), {'period_log_v1'});
      expect(PeriodLog.parse(prefs.getString('period_log_v1')), logOf(['2026-12-28..2026-12-28']));
    });

    test('读不懂的内容原样留着，真的记了东西才换掉', () async {
      final (c, prefs) = await open({'period_log_v1': '{坏掉的'}, '2026-12-30');
      final store = c.read(periodStoreProvider.notifier);
      expect(c.read(periodStoreProvider).isEmpty, isTrue);
      // 这些都不会真的改动记录。
      await store.unmarkDay(day('2026-12-01'));
      await store.endToday();
      await store.setDayDetail(day('2026-12-01'), const PeriodDay(note: '没标的日子'));
      await store.markDay(day('2026-12-31'));
      expect(prefs.getString('period_log_v1'), '{坏掉的');

      await store.markDay(day('2026-12-29'));
      expect(prefs.getString('period_log_v1'), stored(logOf(['2026-12-29..2026-12-29'])));
    });

    test('还没到的日子标不上', () async {
      final (c, prefs) = await open({}, '2026-12-30');
      await c.read(periodStoreProvider.notifier).markDay(day('2026-12-31'));
      expect(c.read(periodStoreProvider).isEmpty, isTrue);
      expect(prefs.getString('period_log_v1'), isNull);
      await c.read(periodStoreProvider.notifier).markDay(day('2026-12-30'));
      expect(shown(c.read(periodStoreProvider)), ['2026-12-30..2026-12-30']);
    });

    test('今天来了按自己的平均经期预留；今天结束了定下来；全取消后键也删掉', () async {
      final history = logOf(['2026-10-06..2026-10-12', '2026-11-03..2026-11-09']);
      final (c, prefs) = await open({'period_log_v1': stored(history)}, '2026-12-01');
      final store = c.read(periodStoreProvider.notifier);
      await store.startToday();
      expect(shown(c.read(periodStoreProvider)).last, '2026-12-01..2026-12-07');
      await store.endToday();
      expect(shown(c.read(periodStoreProvider)).last, '2026-12-01..2026-12-01');
      expect(PeriodLog.parse(prefs.getString('period_log_v1')), c.read(periodStoreProvider));

      await store.clearAll();
      expect(c.read(periodStoreProvider).isEmpty, isTrue);
      expect(prefs.containsKey('period_log_v1'), isFalse);

      await store.markDay(day('2026-11-30'));
      await store.unmarkDay(day('2026-11-30'));
      expect(prefs.containsKey('period_log_v1'), isFalse);
    });

    test('每本账各有一套界面状态：在另一本账里刚记的不会被盖掉', () async {
      final (a, prefs) = await open({}, '2026-12-30');
      final b = ProviderContainer(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(prefs),
          periodTodayProvider.overrideWithValue(() => day('2026-12-30')),
        ],
      );
      addTearDown(b.dispose);
      b.listen(periodStoreProvider, (_, _) {});
      expect(a.read(periodStoreProvider).isEmpty, isTrue);
      await b.read(periodStoreProvider.notifier).markDay(day('2026-12-01'));
      await a.read(periodStoreProvider.notifier).markDay(day('2026-12-20'));
      expect(shown(a.read(periodStoreProvider)), ['2026-12-01..2026-12-01', '2026-12-20..2026-12-20']);
      expect(PeriodLog.parse(prefs.getString('period_log_v1')), a.read(periodStoreProvider));
    });
  });

  /// 打开 [page]；跳去别的页面时显示「→ 路径」。
  Future<SharedPreferences> pump(
    WidgetTester tester,
    Widget page, {
    PeriodLog? log,
    String? raw,
    required String today,
    List<Override> overrides = const [],
    Size size = const Size(390, 1600),
    double textScale = 1,
    String themeId = defaultThemeId,
  }) async {
    final value = raw ?? (log == null ? null : stored(log));
    SharedPreferences.setMockInitialValues({'period_log_v1': ?value});
    final prefs = (await tester.runAsync(SharedPreferences.getInstance))!;
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final router = GoRouter(
      initialLocation: '/page',
      routes: [
        GoRoute(path: '/page', builder: (_, _) => page),
        for (final path in [AppRoutes.settings, AppRoutes.settingsPeriod])
          GoRoute(path: path, builder: (_, _) => Scaffold(body: Text('→ $path'))),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(prefs),
          periodTodayProvider.overrideWithValue(() => day(today).add(const Duration(hours: 21, minutes: 30))),
          ...overrides,
        ],
        child: MaterialApp.router(
          theme: buildAppTheme(themeSpecById(themeId)),
          routerConfig: router,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(textScale)),
            child: child!,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    return prefs;
  }

  String text(WidgetTester tester, String id) => tester.widget<Text>(key(id)).data!;
  PeriodLog saved(SharedPreferences prefs) => PeriodLog.parse(prefs.getString('period_log_v1'));

  /// 列表滚到底以后上面的已经拆掉了，从头滚到看得见 [id]。
  Future<void> reach(WidgetTester tester, String id) async {
    final list = find.byType(Scrollable).first;
    tester.state<ScrollableState>(list).position.jumpTo(0);
    await tester.pump();
    await tester.scrollUntilVisible(key(id), 120, scrollable: list);
  }

  group('生理期页面', () {
    testWidgets('还没有记录：请她记第一次；平均值说明是按常见的算；写明只是估算和记录存在哪', (tester) async {
      await pump(tester, const PeriodPage(), today: '2026-12-30');
      expect(find.text('生理期'), findsOneWidget);
      expect(text(tester, 'period-status-headline'), '还没有记录');
      expect(text(tester, 'period-status-hint'), contains('今天来了'));
      expect(key('period-start-today'), findsOneWidget);
      expect(key('period-end-today'), findsNothing);
      expect(find.text('2026年12月'), findsOneWidget);
      expect(find.descendant(of: key('period-avg-cycle'), matching: find.text('28 天')), findsOneWidget);
      expect(find.descendant(of: key('period-avg-length'), matching: find.text('5 天')), findsOneWidget);
      expect(text(tester, 'period-stats-note'), contains('按常见的 28 天算'));
      final disclaimer = text(tester, 'period-disclaimer');
      expect(disclaimer, allOf(contains('估算'), contains('不是医疗建议'), contains('不能用来避孕')));
      final privacy = text(tester, 'period-privacy');
      expect(
        privacy,
        allOf(contains('只存在这台手机上'), contains('不会同步给家人'), contains('不在账本备份里'), contains('不会发给 AI'), contains('卸载')),
      );
      for (final label in ['经期', '预测经期', '易孕期', '排卵日']) {
        expect(find.descendant(of: key('period-legend'), matching: find.text(label)), findsOneWidget);
      }
      expect(key('period-history'), findsNothing);
      expect(key('period-clear'), findsNothing);
      expect(find.bySemanticsLabel('12月30日，今天'), findsOneWidget);
    });

    testWidgets('今天来了：成了经期第 1 天，按钮换成今天结束了；结束后这次记到今天', (tester) async {
      final prefs = await pump(tester, const PeriodPage(), today: '2026-12-30');
      await tapKey(tester, 'period-start-today');
      expect(text(tester, 'period-status-headline'), '经期第 1 天');
      expect(text(tester, 'period-status-hint'), '12月30日开始，先按 5 天算（到 2027年1月3日）');
      expect(shown(saved(prefs)), ['2026-12-30..2027-01-03']);
      expect(find.textContaining('先按 5 天算，结束那天点「今天结束了」'), findsOneWidget);
      expect(key('period-start-today'), findsNothing);
      expect(key('period-end-today'), findsOneWidget);
      expect(find.bySemanticsLabel('12月30日，今天，经期'), findsOneWidget);
      expect(find.bySemanticsLabel('12月31日，预测经期'), findsOneWidget);
      expect(key('period-history-2026-12-30'), findsOneWidget);
      expect(find.text('还没结束，先按 5 天算'), findsOneWidget);

      await tapKey(tester, 'period-end-today');
      expect(shown(saved(prefs)), ['2026-12-30..2026-12-30']);
      expect(text(tester, 'period-status-hint'), '12月30日开始，记到今天');
      expect(key('period-end-today'), findsNothing);
      expect(key('period-start-today'), findsNothing);
      expect(key('period-quick-none'), findsOneWidget);
      expect(find.bySemanticsLabel('12月31日'), findsOneWidget);
    });

    testWidgets('昨天还在经期：今天来了接在那一次后面', (tester) async {
      final prefs = await pump(
        tester,
        const PeriodPage(),
        log: logOf(['2026-12-27..2026-12-29']),
        today: '2026-12-30',
      );
      expect(text(tester, 'period-status-headline'), '距下次大约还有 25 天');
      await tapKey(tester, 'period-start-today');
      expect(shown(saved(prefs)), ['2026-12-27..2026-12-30']);
      expect(text(tester, 'period-status-headline'), '经期第 4 天');
      expect(find.text('记下了，和前几天算同一次'), findsOneWidget);
    });

    testWidgets('点日历上的日子：标记、选流量和疼痛、写备注；挨着的并成一次；取消中间一天拆开', (tester) async {
      final prefs = await pump(tester, const PeriodPage(), today: '2026-12-30');
      await tapKey(tester, 'period-day-2026-12-10');
      expect(find.text('2026年12月10日 周四'), findsOneWidget);
      expect(text(tester, 'period-sheet-state'), '没有标记');
      expect(key('period-flow-heavy'), findsNothing);
      await tapKey(tester, 'period-sheet-mark');
      expect(text(tester, 'period-sheet-state'), '经期第 1 天');
      expect(shown(saved(prefs)), ['2026-12-10..2026-12-10']);

      await tapKey(tester, 'period-flow-heavy');
      await tapKey(tester, 'period-pain-mild');
      await tester.enterText(key('period-note-field'), ' 肚子疼，早点睡 ');
      await settle(tester);
      expect(
        saved(prefs).detailOf(day('2026-12-10')),
        const PeriodDay(flow: PeriodFlow.heavy, pain: PeriodPain.mild, note: '肚子疼，早点睡'),
      );
      // 再点一下选中的就是不填。
      await tapKey(tester, 'period-pain-mild');
      expect(saved(prefs).detailOf(day('2026-12-10'))?.pain, isNull);
      await tapKey(tester, 'period-sheet-done');
      expect(key('period-day-sheet'), findsNothing);
      expect(find.bySemanticsLabel('12月10日，经期，有记录'), findsOneWidget);

      for (final d in ['2026-12-12', '2026-12-11']) {
        await tapKey(tester, 'period-day-$d');
        await tapKey(tester, 'period-sheet-mark');
        await tapKey(tester, 'period-sheet-done');
      }
      expect(shown(saved(prefs)), ['2026-12-10..2026-12-12']);

      // 再打开看得到上次填的，取消后细节也没了。
      await tapKey(tester, 'period-day-2026-12-11');
      expect(text(tester, 'period-sheet-state'), '经期第 2 天');
      await tapKey(tester, 'period-sheet-unmark');
      expect(text(tester, 'period-sheet-state'), '没有标记');
      await tapKey(tester, 'period-sheet-done');
      expect(shown(saved(prefs)), ['2026-12-10..2026-12-10', '2026-12-12..2026-12-12']);

      await tapKey(tester, 'period-day-2026-12-10');
      expect(tester.widget<TextField>(key('period-note-field')).controller!.text, '肚子疼，早点睡');
      await tapKey(tester, 'period-sheet-unmark');
      await tapKey(tester, 'period-sheet-done');
      expect(shown(saved(prefs)), ['2026-12-12..2026-12-12']);
      expect(saved(prefs).details, isEmpty);
    });

    testWidgets('还没到的日子不能标记', (tester) async {
      final prefs = await pump(tester, const PeriodPage(), today: '2026-12-30');
      await tapKey(tester, 'period-day-2026-12-31');
      expect(key('period-sheet-future'), findsOneWidget);
      expect(key('period-sheet-mark'), findsNothing);
      expect(key('period-sheet-unmark'), findsNothing);
      await tapKey(tester, 'period-sheet-done');
      expect(prefs.getString('period_log_v1'), isNull);
    });

    testWidgets('有记录时：状态带上推算的日子，平均值按自己的算，最近几次列出来，日历上分得清', (tester) async {
      await pump(
        tester,
        const PeriodPage(),
        log: logOf(['2026-10-06..2026-10-09', '2026-11-03..2026-11-07', '2026-12-01..2026-12-05']),
        today: '2026-12-17',
      );
      expect(text(tester, 'period-status-headline'), '距下次大约还有 12 天');
      expect(text(tester, 'period-status-hint'), '预计 12月29日 周二 前后');
      expect(find.descendant(of: key('period-avg-cycle'), matching: find.text('28 天')), findsOneWidget);
      expect(find.descendant(of: key('period-avg-length'), matching: find.text('5 天')), findsOneWidget);
      expect(text(tester, 'period-stats-note'), '按最近 2 个周期算的。');
      expect(find.text('12月1日 – 12月5日'), findsOneWidget);
      expect(find.descendant(of: key('period-history-2026-12-01'), matching: find.text('5 天')), findsOneWidget);
      expect(find.text('5 天 · 隔 28 天到下一次'), findsOneWidget);
      expect(find.text('4 天 · 隔 28 天到下一次'), findsOneWidget);
      expect(find.bySemanticsLabel('12月3日，经期'), findsOneWidget);
      expect(find.bySemanticsLabel('12月10日，易孕期'), findsOneWidget);
      expect(find.bySemanticsLabel('12月15日，排卵日'), findsOneWidget);
      expect(find.bySemanticsLabel('12月17日，今天'), findsOneWidget);
      expect(find.bySemanticsLabel('12月29日，预测经期'), findsOneWidget);
      expect(key('period-clear'), findsOneWidget);
    });

    testWidgets('过了推算的日子：说大约晚了几天', (tester) async {
      await pump(
        tester,
        const PeriodPage(),
        log: logOf(['2026-11-03..2026-11-07', '2026-12-01..2026-12-05']),
        today: '2027-01-01',
      );
      expect(text(tester, 'period-status-headline'), '大约晚了 3 天');
      expect(text(tester, 'period-status-hint'), '原先预计 2026年12月29日 周二 前后');
      expect(key('period-start-today'), findsOneWidget);
    });

    testWidgets('翻月份：上个月、下个月；点月份回到本月', (tester) async {
      await pump(tester, const PeriodPage(), log: logOf(['2026-12-01..2026-12-05']), today: '2026-12-17');
      expect(find.text('回到本月'), findsNothing);
      await tapKey(tester, 'period-prev-month');
      expect(find.text('2026年11月'), findsOneWidget);
      expect(find.text('回到本月'), findsOneWidget);
      expect(key('period-day-2026-11-30'), findsOneWidget);
      expect(key('period-day-2026-12-01'), findsNothing);
      await tapKey(tester, 'period-next-month');
      await tapKey(tester, 'period-next-month');
      expect(find.text('2027年1月'), findsOneWidget);
      expect(find.bySemanticsLabel('1月12日，排卵日'), findsOneWidget);
      await tapKey(tester, 'period-month-label');
      expect(find.text('2026年12月'), findsOneWidget);
      expect(find.text('回到本月'), findsNothing);
    });

    testWidgets('清空全部记录：先问一句；取消不动，确认后回到没有记录，存的也删掉', (tester) async {
      final log = logOf(['2026-11-03..2026-11-07', '2026-12-01..2026-12-05']);
      final prefs = await pump(tester, const PeriodPage(), log: log, today: '2026-12-17');
      await tapKey(tester, 'period-clear');
      expect(key('period-clear-dialog'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await settle(tester);
      expect(saved(prefs), log);

      await tapKey(tester, 'period-clear');
      await tapKey(tester, 'period-clear-confirm');
      expect(prefs.containsKey('period_log_v1'), isFalse);
      expect(text(tester, 'period-status-headline'), '还没有记录');
      expect(key('period-history'), findsNothing);
      expect(key('period-clear'), findsNothing);
      expect(find.text('已清空生理期记录'), findsOneWidget);
    });

    testWidgets('存着的内容读不懂：照常打开，当作没有记录', (tester) async {
      final prefs = await pump(tester, const PeriodPage(), raw: '<<坏掉的>>', today: '2026-12-30');
      expect(tester.takeException(), isNull);
      expect(text(tester, 'period-status-headline'), '还没有记录');
      expect(prefs.getString('period_log_v1'), '<<坏掉的>>');
    });

    for (final (name, theme, scale) in [
      ('小屏、字放大到 1.3 倍', defaultThemeId, 1.3),
      ('小屏、深色、字放大到 2 倍', darkThemeId, 2.0),
    ]) {
      testWidgets('$name：页面和弹层都不溢出', (tester) async {
        // 状态卡片、按钮、最近几次都是字最多的样子。
        final log = chain('2025-11-26', [40, 26, 28, 30, 27, 29, 90], [3, 12, 5, 5, 6, 4, 5, 7])
            .withDetail(day('2026-01-10'), const PeriodDay(flow: PeriodFlow.heavy, pain: PeriodPain.strong, note: '累'))
            .startOn(day('2026-12-30'), days: 5);
        await pump(
          tester,
          const PeriodPage(),
          log: log,
          today: '2026-12-30',
          size: const Size(320, 568),
          textScale: scale,
          themeId: theme,
        );
        await expectScrollsClean(tester);
        await reach(tester, 'period-day-2026-12-30');
        await tapKey(tester, 'period-day-2026-12-30');
        expect(key('period-note-field'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tapKey(tester, 'period-sheet-done');
        await tapKey(tester, 'period-prev-month');
        await reach(tester, 'period-day-2026-11-30');
        await tapKey(tester, 'period-day-2026-11-30');
        expect(key('period-sheet-mark'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tapKey(tester, 'period-sheet-done');

        // 没有记录、已经记到今天这两种样子。
        await tester.pumpWidget(const SizedBox());
        await pump(
          tester,
          const PeriodPage(),
          today: '2026-12-30',
          size: const Size(320, 568),
          textScale: scale,
          themeId: theme,
        );
        await expectScrollsClean(tester);
        await tester.pumpWidget(const SizedBox());
        await pump(
          tester,
          const PeriodPage(),
          log: logOf(['2025-12-28..2025-12-30']),
          today: '2025-12-30',
          size: const Size(320, 568),
          textScale: scale,
          themeId: theme,
        );
        expect(key('period-quick-none'), findsOneWidget);
        await expectScrollsClean(tester);
      });
    }
  });

  group('「我的」里的入口', () {
    Future<void> open(WidgetTester tester, {PeriodLog? log, required String today}) => pump(
      tester,
      const SettingsPage(),
      log: log,
      today: today,
      size: const Size(390, 2400),
      overrides: [
        ledgerIdentityProvider.overrideWithValue(
          const LedgerIdentity(memberUuid: 'm-me', ownerKey: 'm-me', displayName: '小明'),
        ),
        membersProvider.overrideWith((ref) => Stream.value(const [])),
        categoriesProvider.overrideWith((ref) => Stream.value(const [])),
        tagsProvider.overrideWith((ref) => Stream.value(const [])),
        itemTypesProvider.overrideWith((ref) => Stream.value(const [])),
        lastFullBackupProvider.overrideWith((ref) async => null),
        ledgerManagerProvider.overrideWithValue(FakeLedgerManager([testLedger('a', '日常')])),
        syncBackendProvider.overrideWithValue(
          FakeBackend(LedgerMode.local, status: const SyncStatus(phase: SyncPhase.idle)),
        ),
        p2pLedgerServiceProvider.overrideWithValue(null),
        serverAccountProvider.overrideWithValue(signedOutAccount()),
        migrationReadyProvider.overrideWith((ref) async => false),
      ],
    );

    Finder subtitle(String value) => find.descendant(of: key('settings-period'), matching: find.text(value));

    testWidgets('在通用配置里，排在主题后面；没记过时请她记下来；点进去是生理期页面', (tester) async {
      await open(tester, today: '2026-12-30');
      expect(find.descendant(of: key('settings-period'), matching: find.text('生理期')), findsOneWidget);
      expect(subtitle('记下来，帮你推算下次'), findsOneWidget);
      final y = tester.getTopLeft(key('settings-period')).dy;
      expect(y, greaterThan(tester.getTopLeft(find.text('主题与外观')).dy));
      expect(y, greaterThan(tester.getTopLeft(find.text('通用配置')).dy));
      expect(y, lessThan(tester.getTopLeft(key('settings-import-legacy')).dy));
      await tapKey(tester, 'settings-period');
      expect(find.text('→ ${AppRoutes.settingsPeriod}'), findsOneWidget);
    });

    testWidgets('小字跟着状态变', (tester) async {
      final log = logOf(['2026-11-03..2026-11-07', '2026-12-01..2026-12-05']);
      for (final (today, brief) in [
        ('2026-12-02', '经期第 2 天'),
        ('2026-12-17', '大约还有 12 天'),
        ('2026-12-29', '预计今天来'),
        ('2027-01-01', '大约晚了 3 天'),
        ('2027-03-15', '有一阵没记了'),
      ]) {
        await open(tester, log: log, today: today);
        expect(subtitle(brief), findsOneWidget, reason: today);
        await tester.pumpWidget(const SizedBox());
      }
    });

    testWidgets('路由表里有这一页', (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final router = container.read(appRouterProvider);
      addTearDown(router.dispose);
      expect(AppRoutes.settingsPeriod, '/settings/period');
      expect(
        router.configuration.routes.whereType<GoRoute>().map((r) => r.path),
        contains(AppRoutes.settingsPeriod),
      );
    });
  });
}
