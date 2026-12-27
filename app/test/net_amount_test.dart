import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/core/utils/money.dart';
import 'package:chengtuan_ledger/data/repositories/attachment_repository.dart';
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
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'test-device');
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    ledgerId = (await LedgerRepository(db).getDefaultLedger()).id;
    bills = BillRepository(db);
    refunds = RefundRepository(db);
  });

  tearDown(() async {
    await db.close();
  });

  group('净额计算', () {
    test('删除退款时，退款的图片一起软删除', () async {
      final billId = await bills.createBill(
        ledgerId: ledgerId,
        type: BillType.expense,
        amountCents: 1000,
        occurredAt: DateTime(2026, 12, 18),
      );
      final refundId = await refunds.addRefund(
        billId: billId,
        amountCents: 300,
        occurredAt: DateTime(2026, 12, 18, 12),
      );
      final atts = AttachmentRepository(db);
      await atts.addAttachments(
        ownerType: AttachmentOwnerType.refund,
        ownerId: refundId,
        items: const [
          NewAttachment(sha256: 'aa', originalPath: 'o/aa.jpg', thumbPath: 't/aa.jpg'),
        ],
      );
      expect(await atts.getAttachments(AttachmentOwnerType.refund, refundId), hasLength(1));
      await refunds.softDeleteRefund(refundId);
      expect(await atts.getAttachments(AttachmentOwnerType.refund, refundId), isEmpty);
      final raw = await db.select(db.attachments).get();
      expect(raw.single.deletedAt, isNotNull, reason: '软删除（同步给另一台）而不是物理删除');
    });

    test('金额显示：带 ¥ 时加千位分隔、负号在前；不带 ¥ 时保持可回填的纯数字', () {
      expect(formatCents(12345678, withSymbol: true), '¥123,456.78');
      expect(formatCents(-1800, withSymbol: true), '-¥18.00');
      expect(formatCents(5, withSymbol: true), '¥0.05');
      expect(formatCents(100000, withSymbol: true), '¥1,000.00');
      expect(formatCents(12345678), '123456.78');
      expect(formatCents(-1800), '-18.00');
    });

    test('纯函数：净额 = 原金额 − 累计退款', () {
      expect(computeNetAmountCents(amountCents: 1800, refundedCents: 0), 1800);
      expect(computeNetAmountCents(amountCents: 1800, refundedCents: 500), 1300);
      expect(computeNetAmountCents(amountCents: 1800, refundedCents: 1800), 0);
      expect(computeNetAmountCents(amountCents: 1800, refundedCents: 2000), 0);
      // 2026-12-27 规则变更：扣超了按 0 计（原来是 -200），超出部分另行标「待核对」。
    });

    test('多次部分退款后，详情、列表和月度汇总的净额一致', () async {
      final billId = await bills.createBill(
        ledgerId: ledgerId,
        type: BillType.expense,
        amountCents: 1800,
        occurredAt: DateTime(2026, 12, 18, 14, 20),
        note: '奶茶',
      );
      await refunds.addRefund(
        billId: billId,
        amountCents: 500,
        occurredAt: DateTime(2026, 12, 19, 10),
        reason: '少送一杯',
      );
      await refunds.addRefund(
        billId: billId,
        amountCents: 300,
        occurredAt: DateTime(2026, 12, 20, 9),
        reason: '运费',
      );

      final detail = await bills.getBillDetail(billId);
      expect(detail, isNotNull);
      expect(detail!.refundedCents, 800);
      expect(detail.netAmountCents, 1000);
      expect(detail.refundStatus, RefundStatus.partial);
      expect(detail.refunds.map((r) => r.refund.amount), [500, 300]);

      final list = await bills.getBillList(
        start: DateTime(2026, 12, 1),
        end: DateTime(2027, 1, 1),
      );
      expect(list.single.refundedCents, 800);
      expect(list.single.netAmountCents, 1000);
      expect(list.single.refundStatus, RefundStatus.partial);

      final summary = await bills.getMonthSummary(
        start: DateTime(2026, 12, 1),
        end: DateTime(2027, 1, 1),
      );
      expect(summary.expenseNetCents, 1000);
      expect(summary.refundedCents, 800);
      expect(summary.billCount, 1);
    });

    test('退款删除后净额回滚；退款不能超过可退金额（扣掉其他退款和已报销）', () async {
      final billId = await bills.createBill(
        ledgerId: ledgerId,
        type: BillType.expense,
        amountCents: 1000,
        occurredAt: DateTime(2026, 12, 18),
      );
      final r1 = await refunds.addRefund(
        billId: billId,
        amountCents: 400,
        occurredAt: DateTime(2026, 12, 18, 12),
      );
      final r2 = await refunds.addRefund(
        billId: billId,
        amountCents: 600,
        occurredAt: DateTime(2026, 12, 18, 13),
      );

      var detail = await bills.getBillDetail(billId);
      expect(detail!.netAmountCents, 0);
      expect(detail.refundStatus, RefundStatus.full);

      await refunds.softDeleteRefund(r2);
      detail = await bills.getBillDetail(billId);
      expect(detail!.netAmountCents, 600);
      expect(detail.refundStatus, RefundStatus.partial);

      // 还能退 600，退 900 被拦下，不写入。
      await expectLater(
        refunds.addRefund(
          billId: billId,
          amountCents: 900,
          occurredAt: DateTime(2026, 12, 18, 14),
        ),
        throwsA(isA<RefundLimitError>().having((e) => e.maxCents, 'maxCents', 600)),
      );
      detail = await bills.getBillDetail(billId);
      expect(detail!.refundedCents, 400);

      // 已报销 200 后，可退只剩 400；编辑退款同样受限（不算它自己）。
      await bills.updateReimbursement(
        billId: billId,
        status: ReimburseStatus.done,
        reimbursedCents: 200,
      );
      expect(await refunds.refundableCents(billId), 400);
      await expectLater(
        refunds.updateRefund(id: r1, amountCents: 900, occurredAt: DateTime(2026, 12, 18, 12), reason: ''),
        throwsA(isA<RefundLimitError>().having((e) => e.maxCents, 'maxCents', 800)),
      );
      await refunds.updateRefund(id: r1, amountCents: 800, occurredAt: DateTime(2026, 12, 18, 12), reason: '');
      detail = await bills.getBillDetail(billId);
      expect(detail!.netAmountCents, 0);
      expect(detail.refundStatus, RefundStatus.partial);
      await expectLater(
        refunds.addRefund(billId: billId, amountCents: 1, occurredAt: DateTime(2026, 12, 18, 15)),
        throwsA(isA<RefundLimitError>().having((e) => e.maxCents, 'maxCents', 0)),
      );
      // 超额状态仍保留给同步来的老数据显示用。
      expect(refundStatusFor(amountCents: 1000, refundedCents: 1300), RefundStatus.over);
    });

    test('报销金额不能超过「账单金额 − 已退款」', () async {
      final billId = await bills.createBill(
        ledgerId: ledgerId,
        type: BillType.expense,
        amountCents: 1000,
        occurredAt: DateTime(2026, 12, 18),
      );
      await refunds.addRefund(billId: billId, amountCents: 300, occurredAt: DateTime(2026, 12, 18, 12));
      await expectLater(
        bills.updateReimbursement(billId: billId, status: ReimburseStatus.done, reimbursedCents: 800),
        throwsArgumentError,
      );
      await bills.updateReimbursement(billId: billId, status: ReimburseStatus.done, reimbursedCents: 700);
      var detail = await bills.getBillDetail(billId);
      expect(detail!.netAmountCents, 0);

      // 不填金额 / 批量标记已报销：默认「账单金额 − 已退款」；全额退款的跳过。
      await bills.updateReimbursement(billId: billId, status: ReimburseStatus.none);
      await bills.updateReimbursement(billId: billId, status: ReimburseStatus.done);
      detail = await bills.getBillDetail(billId);
      expect(detail!.bill.reimbursedAmount, 700);
      final full = await bills.createBill(ledgerId: ledgerId, type: BillType.expense, amountCents: 500, occurredAt: DateTime(2026, 12, 18));
      await refunds.addRefund(billId: full, amountCents: 500, occurredAt: DateTime(2026, 12, 18, 12));
      await bills.updateReimbursement(billId: billId, status: ReimburseStatus.none);
      await bills.batchSetReimbursement([billId, full], ReimburseStatus.done);
      expect((await bills.getBillDetail(billId))!.bill.reimbursedAmount, 700);
      final fullDetail = await bills.getBillDetail(full);
      expect(fullDetail!.bill.reimburseStatus, ReimburseStatus.none);
      expect(fullDetail.netAmountCents, 0);
    });

    test('收入计入收入；已删除账单不计入汇总', () async {
      final expenseId = await bills.createBill(
        ledgerId: ledgerId,
        type: BillType.expense,
        amountCents: 2000,
        occurredAt: DateTime(2026, 12, 10),
      );
      await bills.createBill(
        ledgerId: ledgerId,
        type: BillType.income,
        amountCents: 800000,
        occurredAt: DateTime(2026, 12, 10),
      );
      final deletedId = await bills.createBill(
        ledgerId: ledgerId,
        type: BillType.expense,
        amountCents: 500,
        occurredAt: DateTime(2026, 12, 11),
      );
      await bills.softDeleteBill(deletedId);

      var summary = await bills.getMonthSummary(
        start: DateTime(2026, 12, 1),
        end: DateTime(2027, 1, 1),
      );
      expect(summary.expenseNetCents, 2000);
      expect(summary.incomeCents, 800000);
      expect(summary.billCount, 2);

      await bills.softDeleteBill(expenseId);
      summary = await bills.getMonthSummary(
        start: DateTime(2026, 12, 1),
        end: DateTime(2027, 1, 1),
      );
      expect(summary.expenseNetCents, 0);
      expect(summary.incomeCents, 800000);
    });
  });
}
