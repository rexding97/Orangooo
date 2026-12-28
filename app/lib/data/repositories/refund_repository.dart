import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../database/app_database.dart';
import '../database/tables.dart';
import 'edit_conflict.dart';
import 'models.dart';

/// 退款超过原账单可退金额时抛出（可退 = 原金额 − 其他退款 − 已报销）。
class RefundLimitError extends StateError {
  RefundLimitError(this.maxCents)
      : super(maxCents <= 0 ? '这笔账单已经没有可退的金额了' : '退款不能超过可退金额');

  /// 还能退的金额（分），≤ 0 表示已经退完/报销完。
  final int maxCents;
}

/// 退款挂在原账单下，可多次部分退款；图片附件通过 [AttachmentRepository]
/// 以 `ownerType: AttachmentOwnerType.refund` 挂到退款记录上。
class RefundRepository {
  RefundRepository(this.db);

  final AppDatabase db;
  static const _uuid = Uuid();

  Future<List<Refund>> getRefunds(int billId) {
    final query = db.select(db.refunds)
      ..where((r) => r.billId.equals(billId) & r.deletedAt.isNull())
      ..orderBy([
        (r) => OrderingTerm.asc(r.occurredAt),
        (r) => OrderingTerm.asc(r.id),
      ]);
    return query.get();
  }

  Stream<List<Refund>> watchRefunds(int billId) {
    final query = db.select(db.refunds)
      ..where((r) => r.billId.equals(billId) & r.deletedAt.isNull())
      ..orderBy([
        (r) => OrderingTerm.asc(r.occurredAt),
        (r) => OrderingTerm.asc(r.id),
      ]);
    return query.watch();
  }

  /// 这笔账单还能退多少（分）：原金额 − 其他未删除退款 − 已报销金额。
  /// [excludeRefundId] 用于编辑某笔退款时不把它自己算进去。
  Future<int> refundableCents(int billId, {int? excludeRefundId}) async {
    final bill = await (db.select(db.bills)
          ..where((b) => b.id.equals(billId) & b.deletedAt.isNull()))
        .getSingleOrNull();
    if (bill == null) return 0;
    final refunds = await getRefunds(billId);
    final others = refunds
        .where((r) => r.id != excludeRefundId)
        .fold<int>(0, (sum, r) => sum + r.amount);
    final reimbursed = bill.reimburseStatus == ReimburseStatus.done
        ? bill.reimbursedAmount
        : 0;
    return bill.amount - others - reimbursed;
  }

  Future<int> addRefund({
    required int billId,
    required int amountCents,
    required DateTime occurredAt,
    String reason = '',
    String? uuid,
  }) async {
    if (amountCents <= 0) {
      throw ArgumentError.value(amountCents, 'amountCents', '退款金额必须大于 0');
    }
    // 查余额和写入在同一个事务里，否则两次并发都能通过校验（下面两个写入口同理）。
    return db.transaction(() => _addRefundInTx(billId, amountCents, occurredAt, reason, uuid));
  }

  Future<int> _addRefundInTx(int billId, int amountCents, DateTime occurredAt, String reason, String? uuid) async {
    final bill = await (db.select(db.bills)
          ..where((b) => b.id.equals(billId) & b.deletedAt.isNull()))
        .getSingleOrNull();
    if (bill == null) {
      throw StateError('原账单不存在或已删除');
    }
    final max = await refundableCents(billId);
    if (amountCents > max) throw RefundLimitError(max);
    final now = DateTime.now();
    return db.into(db.refunds).insert(
          RefundsCompanion.insert(
            uuid: uuid ?? _uuid.v4(),
            billId: billId,
            amount: amountCents,
            occurredAt: occurredAt,
            reason: Value(reason),
            createdAt: now,
            updatedAt: now,
            deviceId: Value(db.deviceId),
          ),
        );
  }

  Future<void> updateRefund({
    required int id,
    Refund? expected,
    required int amountCents,
    required DateTime occurredAt,
    required String reason,
  }) async {
    if (amountCents <= 0) {
      throw ArgumentError.value(amountCents, 'amountCents', '退款金额必须大于 0');
    }
    await db.transaction(() => _updateRefundInTx(id, amountCents, occurredAt, reason, expected));
  }

  Future<void> _updateRefundInTx(int id, int amountCents, DateTime occurredAt, String reason, Refund? expected) async {
    final current = await (db.select(db.refunds)
          ..where((r) => r.id.equals(id) & r.deletedAt.isNull()))
        .getSingleOrNull();
    if (expected != null && !sameContent(current, expected)) throw const EditConflict('退款');
    if (current == null) {
      throw StateError('退款记录不存在或已删除');
    }
    final max = await refundableCents(current.billId, excludeRefundId: id);
    // 只拦改高后超额的：同步留下的超额账单要能改低退款、改备注和日期。
    if (amountCents > max && amountCents > current.amount) {
      throw RefundLimitError(max > current.amount ? max : current.amount);
    }
    final now = DateTime.now();
    await (db.update(db.refunds)..where((r) => r.id.equals(id))).write(
      RefundsCompanion(
        amount: Value(amountCents),
        occurredAt: Value(occurredAt),
        reason: Value(reason),
        updatedAt: Value(now),
        rev: Value(current.rev + 1),
      ),
    );
  }

  /// 撤销删除；期间又记了别的退款、加起来超过可退金额时不恢复。
  Future<void> restoreRefund(int id) => db.transaction(() async {
    final row = await (db.select(db.refunds)..where((r) => r.id.equals(id))).getSingleOrNull();
    if (row == null || row.deletedAt == null) return;
    final max = await refundableCents(row.billId);
    if (row.amount > max) throw RefundLimitError(max);
    await (db.update(db.refunds)..where((r) => r.id.equals(id))).write(
      RefundsCompanion(
        deletedAt: const Value(null),
        updatedAt: Value(DateTime.now()),
        rev: Value(row.rev + 1),
      ),
    );
  });

  Future<void> softDeleteRefund(int id, {RefundWithAttachments? expected, BillDetail? expectedBill}) async {
    await db.transaction(() async {
      final current = await (db.select(db.refunds)
            ..where((r) => r.id.equals(id) & r.deletedAt.isNull()))
          .getSingleOrNull();
      if (expected != null && !sameContent(current, expected.refund)) throw const EditConflict('退款');
      if (current == null) return;
      // 确认框展示的净额也取决于报销和其他退款。新增退款不一定改变原账单的版本。
      if (expectedBill != null) {
        final bill = await (db.select(db.bills)..where((b) => b.id.equals(current.billId))).getSingleOrNull();
        final refunds = await getRefunds(current.billId);
        if (!sameContent(bill, expectedBill.bill) ||
            refunds.fold<int>(0, (sum, r) => sum + r.amount) != expectedBill.refundedCents) {
          throw const EditConflict('账单或退款');
        }
      }
      final now = DateTime.now();
      // 退款的图片一起软删除（与删除账单时一致），避免残留并继续同步。
      final atts = await (db.select(db.attachments)
            ..where((a) =>
                a.ownerType.equalsValue(AttachmentOwnerType.refund) &
                a.ownerId.equals(id) &
                a.deletedAt.isNull()))
          .get();
      if (expected != null && !sameContentSet(atts, expected.attachments)) {
        throw const EditConflict('退款图片');
      }
      for (final a in atts) {
        await (db.update(db.attachments)..where((t) => t.id.equals(a.id)))
            .write(
          AttachmentsCompanion(
            deletedAt: Value(now),
            updatedAt: Value(now),
            rev: Value(a.rev + 1),
          ),
        );
      }
      await (db.update(db.refunds)..where((r) => r.id.equals(id))).write(
        RefundsCompanion(
          deletedAt: Value(now),
          updatedAt: Value(now),
          rev: Value(current.rev + 1),
        ),
      );
    });
  }
}
