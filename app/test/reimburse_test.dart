import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:chengtuan_ledger/core/utils/money.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/ledger_repository.dart';
import 'package:chengtuan_ledger/data/repositories/models.dart';
import 'package:chengtuan_ledger/data/repositories/refund_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';

void main() {
  late AppDatabase db;
  late int ledgerId;
  late BillRepository bills;
  late RefundRepository refunds;

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'reimburse-test');
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    ledgerId = (await LedgerRepository(db).getDefaultLedger()).id;
    bills = BillRepository(db);
    refunds = RefundRepository(db);
  });

  tearDown(() async {
    await db.close();
  });

  group('报销与净额', () {
    test('纯函数：净额 = 原金额 − 累计退款 − 已报销金额', () {
      expect(computeNetAmountCents(amountCents: 10000, refundedCents: 0), 10000);
      expect(
        computeNetAmountCents(
          amountCents: 10000,
          refundedCents: 2000,
          reimbursedCents: 3000,
        ),
        5000,
      );
      expect(
        computeNetAmountCents(
          amountCents: 10000,
          refundedCents: 0,
          reimbursedCents: 10000,
        ),
        0,
      );
    });

    test('多次退款 + 部分报销：卡片、详情、月度汇总净额一致', () async {
      final billId = await bills.createBill(
        ledgerId: ledgerId,
        type: BillType.expense,
        amountCents: 10000,
        occurredAt: DateTime(2026, 12, 18, 10),
        note: '出差住宿',
        merchant: '酒店',
      );
      await refunds.addRefund(
        billId: billId,
        amountCents: 2000,
        occurredAt: DateTime(2026, 12, 19),
        reason: '房型降级',
      );
      final reimbursedAt = DateTime(2026, 12, 20);
      await bills.updateReimbursement(
        billId: billId,
        status: ReimburseStatus.done,
        reimbursedCents: 3000,
        reimbursedAt: reimbursedAt,
        reimburseNote: '公司报销 30 元',
      );

      final detail = await bills.getBillDetail(billId);
      expect(detail, isNotNull);
      expect(detail!.bill.reimburseStatus, ReimburseStatus.done);
      expect(detail.bill.reimbursedAmount, 3000);
      expect(detail.bill.reimbursedAt, reimbursedAt);
      expect(detail.bill.reimburseNote, '公司报销 30 元');
      expect(detail.hasRefund, isTrue);
      expect(detail.hasReimbursement, isTrue);
      expect(detail.refundedCents, 2000);
      expect(detail.reimbursedCents, 3000);
      expect(detail.netAmountCents, 5000);
      expect(detail.hasDeductions, isTrue);

      final list = await bills.getBillList(
        start: DateTime(2026, 12, 1),
        end: DateTime(2027, 1, 1),
      );
      expect(list.single.reimbursedCents, 3000);
      expect(list.single.netAmountCents, 5000);
      expect(list.single.hasReimbursement, isTrue);

      final summary = await bills.getMonthSummary(
        start: DateTime(2026, 12, 1),
        end: DateTime(2027, 1, 1),
      );
      expect(summary.expenseNetCents, 5000);
      expect(summary.refundedCents, 2000);
      expect(summary.reimbursedCents, 3000);

      // 月内当日支出口径（主页按天汇总用 netAmountCents）也是 50 元。
      expect(
        summarizeBillItems(list).expenseNetCents,
        5000,
      );
    });

    test('默认报销金额等于账单金额；待报销/不报销不扣减净额', () async {
      final billId = await bills.createBill(
        ledgerId: ledgerId,
        type: BillType.expense,
        amountCents: 4500,
        occurredAt: DateTime(2026, 12, 18),
      );
      // 不传金额时默认等于账单金额。
      await bills.updateReimbursement(
        billId: billId,
        status: ReimburseStatus.done,
        reimbursedAt: DateTime(2026, 12, 21),
      );
      var detail = await bills.getBillDetail(billId);
      expect(detail!.bill.reimbursedAmount, 4500);
      expect(detail.netAmountCents, 0);
      expect(detail.hasReimbursement, isTrue);

      // 改成待报销：不扣净额，字段清空。
      await bills.updateReimbursement(billId: billId, status: ReimburseStatus.pending);
      detail = await bills.getBillDetail(billId);
      expect(detail!.bill.reimburseStatus, ReimburseStatus.pending);
      expect(detail.bill.reimbursedAmount, 0);
      expect(detail.bill.reimbursedAt, isNull);
      expect(detail.reimbursedCents, 0);
      expect(detail.netAmountCents, 4500);
      expect(detail.isReimbursePending, isTrue);

      var list = await bills.getBillList(
        start: DateTime(2026, 12, 1),
        end: DateTime(2027, 1, 1),
      );
      expect(list.single.isReimbursePending, isTrue);
      expect(list.single.netAmountCents, 4500);

      // 恢复不报销。
      await bills.updateReimbursement(billId: billId, status: ReimburseStatus.none);
      detail = await bills.getBillDetail(billId);
      expect(detail!.bill.reimburseStatus, ReimburseStatus.none);
      expect(detail.netAmountCents, 4500);
    });

    test('报销金额超过账单金额或 <=0 会被拒绝；编辑账单不丢失报销字段', () async {
      final billId = await bills.createBill(
        ledgerId: ledgerId,
        type: BillType.expense,
        amountCents: 5000,
        occurredAt: DateTime(2026, 12, 18),
        merchant: '餐厅',
      );
      await expectLater(
        bills.updateReimbursement(
          billId: billId,
          status: ReimburseStatus.done,
          reimbursedCents: 5001,
        ),
        throwsArgumentError,
      );
      await expectLater(
        bills.updateReimbursement(
          billId: billId,
          status: ReimburseStatus.done,
          reimbursedCents: 0,
        ),
        throwsArgumentError,
      );

      await bills.updateReimbursement(
        billId: billId,
        status: ReimburseStatus.done,
        reimbursedCents: 2000,
        reimbursedAt: DateTime(2026, 12, 22),
        reimburseNote: '部分报销',
      );
      // 编辑其他字段（金额/备注）后报销字段保留，净额相应重算。
      await bills.updateBill(
        id: billId,
        type: BillType.expense,
        amountCents: 6000,
        account: '微信支付',
        occurredAt: DateTime(2026, 12, 18),
        note: '改过备注',
        merchant: '餐厅',
      );
      final detail = await bills.getBillDetail(billId);
      expect(detail!.bill.note, '改过备注');
      expect(detail.bill.reimburseStatus, ReimburseStatus.done);
      expect(detail.reimbursedCents, 2000);
      expect(detail.netAmountCents, 4000);
    });
  });
}
