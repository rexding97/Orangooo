import 'dart:io';

import 'package:chengtuan_ledger/ai/assistant_api.dart';
import 'package:chengtuan_ledger/ai/assistant_query_runner.dart';
import 'package:chengtuan_ledger/ai/bill_export.dart';
import 'package:chengtuan_ledger/core/utils/money.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_manager.dart';
import 'package:chengtuan_ledger/data/recurring/recurring_generator.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/recurring_repository.dart';
import 'package:chengtuan_ledger/data/repositories/refund_repository.dart';
import 'package:chengtuan_ledger/features/stats/stats_models.dart';
import 'package:chengtuan_ledger/sync/sync_backend.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../test/ledger_test_storage.dart';
import 'fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late AppDatabase db;
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('calendar');
    addTearDown(() => tmp.delete(recursive: true));
    db = (await ScenarioPhone.create(tmp, 'phone')).db;
  });
  Future<int> add(
    DateTime at,
    int cents, {
    BillType type = BillType.expense,
    String title = 'test',
  }) async => BillRepository(db).createBill(
    ledgerId: (await db.select(db.ledgers).get()).single.id,
    type: type,
    amountCents: cents,
    occurredAt: at,
    title: title,
  );
  Future<AssistantQueryResult> query(DateTime start, DateTime end) =>
      runAssistantQuery(
        db,
        AssistantQuery(
          type: 'all',
          ranges: [AssistantRange(label: 'period', start: start, end: end)],
        ),
      );
  for (final day in [DateTime(2026, 3, 8), DateTime(2026, 11, 1)]) {
    test('T01 本地自然日只包含当天账单 $day', () async {
      final next = DateTime(day.year, day.month, day.day + 1);
      debugPrint(
        'T01 hours=${next.difference(day).inHours} zone=${day.timeZoneName}',
      );
      await add(DateTime(day.year, day.month, day.day, 23, 30), 100);
      await add(DateTime(next.year, next.month, next.day, 0, 30), 200);
      final repo = BillRepository(db);
      final expected = filterBills(
        await repo.getAllItems(),
        [],
        start: day,
        end: next,
      );
      expect(expected.single.bill.amount, 100);
      expect((await query(day, day)).ranges.single.expenseNet, 100);
    });
  }
  test('T02 跨春季换时的两个自然日仍按两天计算日均', () async {
    final start = DateTime(2026, 3, 8);
    await add(start, 200);
    final result = await query(start, DateTime(2026, 3, 9));
    final range = (result.payload['ranges'] as List).single;
    expect(range['summary']['days'], 2, reason: range['summary'].toString());
  });
  for (final (start, end) in [
    ('2026-02-29', '2026-03-02'),
    ('2026-12-31', '2026-12-01'),
  ]) {
    test('T03 助手日期范围拒绝无效输入 $start 到 $end', () {
      final range = AssistantRange.fromJson({'start': start, 'end': end});
      expect(range?.toJson(), isNull);
    });
  }
  for (final type in [BillType.income, BillType.expense]) {
    test('H01 跨月退款后统计、搜索、导出与助手一致 $type', () async {
      final at = DateTime(2024, 2, 29, 23, 59, 59);
      final id = await add(at, 10000, type: type);
      await RefundRepository(db).addRefund(
        billId: id,
        amountCents: 2500,
        occurredAt: DateTime(2024, 3, 1),
      );
      await add(DateTime(2024, 3, 1), 999);
      final period = StatsPeriod(StatsMode.month, at);
      final repo = BillRepository(db);
      final rows = await repo.getBillList(start: period.start, end: period.end);
      expect(rows.single.netAmountCents, 7500);
      final snap = computeStatsSnapshot(
        current: rows,
        previous: [],
        period: period,
        categories: [],
        members: [],
      );
      final income = type == BillType.income;
      expect(income ? snap.income.totalCents : snap.expense.totalCents, 7500);
      expect(
        income ? snap.summary.incomeCents : snap.summary.expenseNetCents,
        7500,
      );
      expect(
        filterBills(
          await repo.getAllItems(),
          [],
          start: period.start,
          end: period.end,
          query: '75.00',
        ).single.bill.id,
        id,
      );
      expect(
        billsToCsv(rows, await AssistantBillMatcher.load(db)),
        contains(',100.00,25.00,,75.00,'),
      );
      final r = (await query(
        period.start,
        DateTime(2024, 2, 29),
      )).ranges.single;
      expect(income ? r.income : r.expenseNet, 7500);
    });
  }
  test('H02 成员软删除后成员分摊仍与总额一致', () async {
    final member = (await db.select(db.members).get()).first;
    final id = await add(DateTime(2026, 1, 1), 300);
    await BillRepository(db).batchSetMember([id], member.id);
    await db.customStatement(
      'UPDATE members SET deleted_at=123456 WHERE id=?',
      [member.id],
    );
    final snapshot = computeStatsSnapshot(
      current: await BillRepository(db).getAllItems(),
      previous: [],
      period: StatsPeriod(StatsMode.month, DateTime(2026)),
      categories: [],
      members: (await db.select(db.members).get())
          .where((m) => m.deletedAt == null)
          .toList(),
    );
    expect(
      snapshot.members.fold<int>(0, (sum, m) => sum + m.expenseCents),
      snapshot.summary.expenseNetCents,
    );
  });
  for (final text in ['184467440737095516.17', '99999999999999999999']) {
    test('Q01 搜索超长数字不崩溃也不命中一分钱 $text', () async {
      await add(DateTime(2026), 1);
      expect(
        filterBills(await BillRepository(db).getAllItems(), [], query: text),
        isEmpty,
      );
    });
  }
  for (final cents in [12345, 9007199254740993]) {
    test('E01 CSV 精确到分并保留引号和换行 $cents', () async {
      await add(DateTime(2026), cents, title: '茶,"热"\n杯');
      final csv = billsToCsv(
        await BillRepository(db).getAllItems(),
        await AssistantBillMatcher.load(db),
      );
      expect(csv, contains('"茶,""热""\n杯"'));
      final amount = formatCents(cents);
      expect(csv, contains(',$amount,,,$amount,'));
    });
  }
  test('R01 并发补齐月末规则只生成一次，闰日包含在内', () async {
    final ledger = (await db.select(db.ledgers).get()).single;
    await RecurringRepository(db).createRule(
      ledgerId: ledger.id,
      frequency: RecurringFrequency.monthly,
      startDate: DateTime(2024, 1, 31),
      endDate: DateTime(2024, 3, 31),
      type: BillType.expense,
      amountCents: 100,
    );
    final runs = await Future.wait([
      for (int i = 0; i < 3; i++)
        RecurringGenerator(db).generateDue(now: DateTime(2024, 4, 1)),
    ]);
    expect(runs.fold<int>(0, (n, r) => n + r.generatedCount), 3);
    expect(
      (await db.select(db.bills).get()).map((b) => b.recurringOccurrence),
      unorderedEquals(['2024-01-31', '2024-02-29', '2024-03-31']),
    );
  });
  test('R02 前台补账写入中断，回滚后再次调用可恢复', () async {
    // ignore: invalid_use_of_visible_for_testing_member
    SharedPreferences.setMockInitialValues({'device.id': 'local'});
    final m = await bootstrapLedgers(
      prefs: await SharedPreferences.getInstance(),
      storage: TestStorage(tmp),
      backendFactory: (r, mode) => LocalBackend(),
    );
    addTearDown(m.close);
    final active = m.active.db;
    final ledger = (await active.select(active.ledgers).get()).single;
    await RecurringRepository(active).createRule(
      ledgerId: ledger.id,
      frequency: RecurringFrequency.daily,
      startDate: DateTime(2024, 2, 28),
      endDate: DateTime(2024, 3, 1),
      type: BillType.expense,
      amountCents: 100,
    );
    await active.customStatement(
      """CREATE TRIGGER fail_second BEFORE INSERT ON bills WHEN NEW.recurring_occurrence='2024-02-29' BEGIN SELECT RAISE(ABORT,'stop'); END""",
    );
    await m.generateDue();
    expect(await active.select(active.bills).get(), isEmpty);
    expect(
      await active
          .customSelect("SELECT * FROM sync_meta WHERE key='stamp_origin'")
          .get(),
      isEmpty,
    );
    await active.customStatement('DROP TRIGGER fail_second');
    await m.generateDue();
    await m.generateDue();
    expect(await active.select(active.bills).get(), hasLength(3));
  });

  test('P13 补历史空缺时保留已软删期次', () async {
    final ledger = (await db.select(db.ledgers).get()).single;
    await RecurringRepository(db).createRule(
      ledgerId: ledger.id,
      frequency: RecurringFrequency.daily,
      startDate: DateTime(2024, 2, 28),
      type: BillType.expense,
      amountCents: 100,
    );
    final generator = RecurringGenerator(db);
    final now = DateTime(2024, 3, 2);
    await generator.generateDue(now: now);
    await db.customStatement("DELETE FROM bills WHERE recurring_occurrence='2024-02-29'");
    await db.customStatement("UPDATE bills SET deleted_at=1 WHERE recurring_occurrence='2024-03-01'");
    expect((await generator.generateDue(now: now)).generatedCount, 1);
    final rows = await db.select(db.bills).get();
    expect(rows, hasLength(4));
    expect(rows.singleWhere((b) => b.recurringOccurrence == '2024-02-29').deletedAt, isNull);
    expect(rows.singleWhere((b) => b.recurringOccurrence == '2024-03-01').deletedAt, isNotNull);
    expect((await generator.generateDue(now: now)).generatedCount, 0);
  });

  test('P13 日规则已全部生成后重复补账', () async {
    final ledger = (await db.select(db.ledgers).get()).single;
    final start = DateTime(2015, 1, 1);
    await RecurringRepository(db).createRule(
      ledgerId: ledger.id,
      frequency: RecurringFrequency.daily,
      startDate: start,
      type: BillType.expense,
      amountCents: 100,
    );
    final generator = RecurringGenerator(db);
    for (final n in [365, 3650]) {
      final now = DateTime(2015, 1, n);
      await generator.generateDue(now: now);
      expect(await db.select(db.bills).get(), hasLength(n));
      final samples = <int>[];
      for (int i = 0; i < 5; i++) {
        final sw = Stopwatch()..start();
        final run = await generator.generateDue(now: now);
        samples.add(sw.elapsedMicroseconds);
        expect(run.generatedCount, 0);
      }
      samples.sort();
      debugPrint('P13 days=$n median_ms=${samples[2] / 1000}');
    }
  });
}
