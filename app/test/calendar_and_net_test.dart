// 按日历算天；净额、类型在助手汇总和导出里口径一致；很多编号一起读。
import 'package:chengtuan_ledger/ai/assistant_api.dart';
import 'package:chengtuan_ledger/ai/assistant_query_runner.dart';
import 'package:chengtuan_ledger/ai/bill_export.dart';
import 'package:chengtuan_ledger/core/utils/dates.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/refund_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late AppDatabase db;
  late BillRepository repo;
  late int ledger;
  final day = DateTime(2026, 12, 18);

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'net');
    addTearDown(db.close);
    await seedIfNeeded(db, now: day);
    repo = BillRepository(db);
    ledger = (await db.select(db.ledgers).get()).single.id;
  });

  Future<int> bill(int cents, {BillType type = BillType.expense}) =>
      repo.createBill(ledgerId: ledger, type: type, amountCents: cents, occurredAt: day);

  test('下一天、相差几天不受 23 或 25 小时的日子影响', () {
    // 纽约 3 月 8 日只有 23 小时，11 月 1 日有 25 小时；其他时区这两天就是普通日子。
    for (final d in [DateTime(2026, 3, 8), DateTime(2026, 11, 1), DateTime(2026, 12, 31), DateTime(2028, 2, 28)]) {
      final next = nextDay(d);
      expect((next.hour, next.minute), (0, 0));
      expect(calendarDaysBetween(d, next), 1);
      expect(calendarDaysBetween(next, d), -1);
      expect(calendarDaysBetween(d, d.add(const Duration(hours: 5))), 0);
    }
    expect(nextDay(DateTime(2028, 2, 28, 23, 59)), DateTime(2028, 2, 29));
  });

  test('收入退款后助手按净额算；转账不算收支，导出时写明', () async {
    final income = await bill(10000, type: BillType.income);
    await RefundRepository(db).addRefund(billId: income, amountCents: 2500, occurredAt: day);
    await bill(999);
    await bill(700, type: BillType.transfer);
    final result = await runAssistantQuery(
      db,
      AssistantQuery(type: 'all', ranges: [AssistantRange(label: '这天', start: day, end: day)]),
    );
    expect((result.ranges.single.income, result.ranges.single.expenseNet), (7500, 999));
    final range = (result.payload['ranges'] as List).single as Map;
    expect({for (final b in range['bills'] as List) b['type']: b['net']}, {
      'income': '75.00',
      'expense': null,
    });
    final csv = billsToCsv(await repo.getAllItems(), await AssistantBillMatcher.load(db));
    for (final part in [',收入,100.00,25.00,,75.00,', ',支出,9.99,', ',转账,7.00,']) {
      expect(csv, contains(part));
    }
  });

  test('一次读几万个编号不报错，也不多读出没要的账单', () async {
    final wanted = await bill(100);
    await bill(200);
    final gone = await bill(300);
    await repo.softDeleteBill(gone);
    final ids = [wanted, gone, for (var i = 0; i < 40000; i++) 100000 + i];
    expect([for (final b in await repo.getBillsByIds(ids)) b.id], [wanted]);
  });
}
