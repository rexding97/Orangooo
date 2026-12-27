import 'package:chengtuan_ledger/ai/agent_actions.dart';
import 'package:chengtuan_ledger/ai/ai_duplicate_checker.dart';
import 'package:chengtuan_ledger/ai/assistant_api.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/recurring/recurring_generator.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/budget_repository.dart';
import 'package:chengtuan_ledger/data/repositories/recurring_repository.dart';
import 'package:chengtuan_ledger/data/repositories/refund_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';

void main() {
  late AppDatabase db;
  late int ledger;
  late BillRepository bills;
  late RefundRepository refunds;
  final at = DateTime(2026, 12, 18, 23, 59, 30);
  setUp(() async {
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'local');
    addTearDown(db.close);
    await seedIfNeeded(db, now: at);
    ledger = (await db.select(db.ledgers).get()).single.id;
    bills = BillRepository(db);
    refunds = RefundRepository(db);
  });
  Future<int> create() => bills.createBill(
    ledgerId: ledger,
    type: BillType.expense,
    amountCents: 10000,
    occurredAt: at,
  );
  Future<int> refund(int id, int cents) =>
      refunds.addRefund(billId: id, amountCents: cents, occurredAt: at);
  test('S05 跨午夜相差一分钟应识别为强重复', () async {
    await create();
    final hits = await findDuplicateBills(
      db,
      type: BillType.expense,
      amountCents: 10000,
      occurredAt: at.add(const Duration(minutes: 1)),
    );
    expect(hits.any((m) => m.strong), isTrue);
  });
  test('A01 两次并发退款不应超过原金额', () async {
    final id = await create();
    Future<bool> attempt() async {
      try {
        await refund(id, 6000);
        return true;
      } on RefundLimitError {
        return false;
      }
    }

    final accepted = await Future.wait([attempt(), attempt()]);
    final items = await bills.getBillList(
      start: DateTime(2026, 12),
      end: DateTime(2027),
    );
    final total = budgetSpentCents(items, null, []);
    debugPrint('A01 accepted=$accepted budget cents=$total');
    expect(accepted.where((v) => v), hasLength(1));
    expect(total, 4000);
  });
  test('A03 助手撤销旧操作不能覆盖之后的人工修改', () async {
    final id = await create();
    final rid = await refund(id, 1000);
    final executor = AgentActionExecutor(db);
    const name = 'refund.update';
    final action = AgentAction(
      id: 'change',
      name: name,
      risk: agentActionRisk(name),
      arguments: {'refund_id': rid, 'amount_cents': 2000},
    );
    final result = await executor.execute(await executor.prepare(action));
    expect((await refunds.getRefunds(id)).single.amount, 2000);
    await refunds.updateRefund(
      id: rid,
      amountCents: 3000,
      occurredAt: at,
      reason: '手动核对',
    );
    try {
      await executor.undo(result.undo);
    } on AgentActionException {
      // 明确提示记录已修改也符合预期。
    }
    final now = (await refunds.getRefunds(id)).single;
    expect(now.amount, 3000);
    expect(now.reason, '手动核对');
  });
  test('A04 并发生成周期账单后删除，重跑不重记', () async {
    await RecurringRepository(db).createRule(
      ledgerId: ledger,
      frequency: RecurringFrequency.monthly,
      startDate: DateTime(2024, 1, 31),
      type: BillType.expense,
      amountCents: 100,
    );
    final generator = RecurringGenerator(db);
    final now = DateTime(2024, 3, 31);
    await Future.wait([
      generator.generateDue(now: now),
      generator.generateDue(now: now),
    ]);
    final all = await db.select(db.bills).get();
    expect(
      all.map((b) => b.recurringOccurrence),
      unorderedEquals(['2024-01-31', '2024-02-29', '2024-03-31']),
    );
    await bills.softDeleteBill(all.first.id);
    expect((await generator.generateDue(now: now)).generatedCount, 0);
    expect(
      (await db.select(db.bills).get()).where((b) => b.deletedAt == null),
      hasLength(2),
    );
  });

  test('A05 并发报销和退款不能同时占用同一笔余额', () async {
    final id = await create();
    Future<void> submitRefund() async {
      try {
        await refund(id, 6000);
      } on RefundLimitError {
        return;
      }
    }

    Future<void> submitReimbursement() async {
      try {
        await bills.updateReimbursement(
          billId: id,
          status: ReimburseStatus.done,
          reimbursedCents: 7000,
        );
      } on ArgumentError {
        return;
      }
    }

    await Future.wait([submitRefund(), submitReimbursement()]);
    final detail = await bills.getBillDetail(id);
    expect(detail!.netAmountCents, anyOf(3000, 4000));
  });
}
