import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../core/utils/money.dart';
import '../database/app_database.dart';
import '../database/tables.dart';
import 'models.dart';
import 'stream_utils.dart';

/// 账单读写。净额统一通过 [computeNetAmountCents] 计算：原金额 − 累计退款 − 已报销金额。
class BillRepository {
  BillRepository(this.db);

  final AppDatabase db;
  static const _uuid = Uuid();

  // ---------------------------------------------------------------------------
  // 写入
  // ---------------------------------------------------------------------------

  Future<int> createBill({
    required int ledgerId,
    required BillType type,
    required int amountCents,
    int? categoryId,
    String account = '',
    int? accountId,
    required DateTime occurredAt,
    String note = '',
    String merchant = '',
    String title = '',
    int? memberId,
    List<int> tagIds = const [],
    String? uuid,
    int? recurringRuleId,
    String? recurringOccurrence,
    int originalAmountCents = 0,
    int discountAmountCents = 0,
  }) async {
    if (amountCents <= 0) {
      throw ArgumentError.value(amountCents, 'amountCents', '金额必须大于 0');
    }
    final discount = discountAmountCents < 0
        ? 0
        : (discountAmountCents > originalAmountCents && originalAmountCents > 0
            ? originalAmountCents
            : discountAmountCents);
    final original = discount > 0
        ? (originalAmountCents > amountCents
            ? originalAmountCents
            : amountCents + discount)
        : 0;
    final accountText = await _resolveAccountText(
      accountId: accountId,
      account: account,
    );
    final now = DateTime.now();
    return db.transaction(() async {
      final id = await db.into(db.bills).insert(
            BillsCompanion.insert(
              uuid: uuid ?? _uuid.v4(),
              ledgerId: ledgerId,
              type: type,
              amount: amountCents,
              categoryId: Value(categoryId),
              account: Value(accountText),
              accountId: Value(accountId),
              occurredAt: occurredAt,
              note: Value(note),
              merchant: Value(merchant),
              title: Value(title.trim()),
              memberId: Value(memberId),
              recurringRuleId: Value(recurringRuleId),
              recurringOccurrence: Value(recurringOccurrence),
              originalAmount: Value(original),
              discountAmount: Value(discount),
              createdAt: now,
              updatedAt: now,
              deviceId: Value(db.deviceId),
            ),
          );
      for (final tagId in tagIds.toSet()) {
        await db.into(db.billTags).insert(
              BillTagsCompanion.insert(
                uuid: _uuid.v4(),
                billId: id,
                tagId: tagId,
                createdAt: now,
                updatedAt: now,
                deviceId: Value(db.deviceId),
              ),
            );
      }
      return id;
    });
  }

  Future<String> _resolveAccountText({
    required int? accountId,
    required String account,
  }) async {
    if (accountId == null || account.trim().isNotEmpty) return account;
    final row = await (db.select(db.accounts)
          ..where((a) => a.id.equals(accountId)))
        .getSingleOrNull();
    return row?.name ?? '';
  }

  Future<void> updateBill({
    required int id,
    required BillType type,
    required int amountCents,
    int? categoryId,
    required String account,
    int? accountId,
    required DateTime occurredAt,
    required String note,
    required String merchant,
    String? title,
    int? memberId,
    List<int>? tagIds,
    int? originalAmountCents,
    int? discountAmountCents,
  }) async {
    if (amountCents <= 0) {
      throw ArgumentError.value(amountCents, 'amountCents', '金额必须大于 0');
    }
    final current = await getBill(id);
    if (current == null) {
      throw StateError('账单不存在或已删除');
    }
    final rawDiscount = discountAmountCents ?? current.discountAmount;
    final rawOriginal = originalAmountCents ?? current.originalAmount;
    final discount = rawDiscount < 0 ? 0 : rawDiscount;
    final original = discount > 0
        ? (rawOriginal > amountCents ? rawOriginal : amountCents + discount)
        : 0;
    final accountText = await _resolveAccountText(
      accountId: accountId,
      account: account,
    );
    final now = DateTime.now();
    await db.transaction(() async {
      await (db.update(db.bills)..where((b) => b.id.equals(id))).write(
        BillsCompanion(
          type: Value(type),
          amount: Value(amountCents),
          categoryId: Value(categoryId),
          account: Value(accountText),
          accountId: Value(accountId),
          occurredAt: Value(occurredAt),
          note: Value(note),
          merchant: Value(merchant),
          title: Value(title == null ? current.title : title.trim()),
          memberId: Value(memberId),
          originalAmount: Value(original),
          discountAmount: Value(discount),
          updatedAt: Value(now),
          rev: Value(current.rev + 1),
        ),
      );
      if (tagIds != null) {
        await _replaceBillTags(id, tagIds, now);
      }
    });
  }

  /// 设置账单的报销状态。已报销时可填报销金额（默认等于账单金额，可只报一部分）、
  /// 日期和备注；不报销 / 待报销会清空已报销金额、日期和备注。
  Future<void> updateReimbursement({
    required int billId,
    required ReimburseStatus status,
    int? reimbursedCents,
    DateTime? reimbursedAt,
    String reimburseNote = '',
  }) async {
    final current = await getBill(billId);
    if (current == null) {
      throw StateError('账单不存在或已删除');
    }
    var amount = 0;
    DateTime? at;
    var note = '';
    if (status == ReimburseStatus.done) {
      final refunded = await _refundedCents(billId);
      // 不填金额时默认报销「账单金额 − 已退款」。
      amount = reimbursedCents ?? (current.amount - refunded);
      if (amount <= 0) {
        throw ArgumentError.value(amount, 'reimbursedCents', '报销金额必须大于 0');
      }
      if (amount > current.amount - refunded) {
        throw ArgumentError.value(
          amount,
          'reimbursedCents',
          refunded > 0 ? '报销金额不能超过账单金额扣掉退款后的部分' : '报销金额不能超过账单金额',
        );
      }
      at = reimbursedAt ?? DateTime.now();
      note = reimburseNote.trim();
    }
    final now = DateTime.now();
    await (db.update(db.bills)..where((b) => b.id.equals(billId))).write(
      BillsCompanion(
        reimburseStatus: Value(status),
        reimbursedAmount: Value(amount),
        reimbursedAt: Value(at),
        reimburseNote: Value(note),
        updatedAt: Value(now),
        rev: Value(current.rev + 1),
      ),
    );
  }

  int _reimbursedOf(Bill bill) =>
      bill.reimburseStatus == ReimburseStatus.done ? bill.reimbursedAmount : 0;

  Future<void> setBillTags(int billId, List<int> tagIds) async {
    final current = await getBill(billId);
    if (current == null) {
      throw StateError('账单不存在或已删除');
    }
    final now = DateTime.now();
    await db.transaction(() async {
      await _replaceBillTags(billId, tagIds, now);
      await (db.update(db.bills)..where((b) => b.id.equals(billId))).write(
        BillsCompanion(
          updatedAt: Value(now),
          rev: Value(current.rev + 1),
        ),
      );
    });
  }

  Future<void> _replaceBillTags(int billId, List<int> tagIds, DateTime now) async {
    final activeLinks = await (db.select(db.billTags)
          ..where((bt) => bt.billId.equals(billId) & bt.deletedAt.isNull()))
        .get();
    for (final link in activeLinks) {
      await (db.update(db.billTags)..where((bt) => bt.id.equals(link.id))).write(
        BillTagsCompanion(
          deletedAt: Value(now),
          updatedAt: Value(now),
          rev: Value(link.rev + 1),
        ),
      );
    }
    for (final tagId in tagIds.toSet()) {
      await db.into(db.billTags).insert(
            BillTagsCompanion.insert(
              uuid: _uuid.v4(),
              billId: billId,
              tagId: tagId,
              createdAt: now,
              updatedAt: now,
              deviceId: Value(db.deviceId),
            ),
          );
    }
  }

  /// 软删除账单，并级联软删除它的退款与全部图片附件（同步时作为墓碑推送）。
  Future<void> softDeleteBill(int id) async {
    final current = await getBill(id);
    if (current == null) return;
    await db.transaction(() => _softDeleteBillInTx(current));
  }

  Future<void> _softDeleteBillInTx(Bill current) async {
    final id = current.id;
    final now = DateTime.now();
    final refunds = await (db.select(db.refunds)
          ..where((r) => r.billId.equals(id) & r.deletedAt.isNull()))
        .get();
    final refundIds = refunds.map((r) => r.id).toList();
    final billAttachments = await (db.select(db.attachments)
          ..where(
            (a) =>
                a.deletedAt.isNull() &
                a.ownerType.equalsValue(AttachmentOwnerType.bill) &
                a.ownerId.equals(id),
          ))
        .get();
    final refundAttachments = refundIds.isEmpty
        ? const <Attachment>[]
        : await (db.select(db.attachments)
              ..where(
                (a) =>
                    a.deletedAt.isNull() &
                    a.ownerType.equalsValue(AttachmentOwnerType.refund) &
                    a.ownerId.isIn(refundIds),
              ))
            .get();
    // 账单-标签关联也一并软删除，否则新设备同步时会出现“指向已删除账单的孤立关联”，
    // 客户端反复延迟重试并显示缺少依赖。
    final tagLinks = await (db.select(db.billTags)
          ..where((bt) => bt.billId.equals(id) & bt.deletedAt.isNull()))
        .get();
    for (final link in tagLinks) {
      await (db.update(db.billTags)..where((bt) => bt.id.equals(link.id))).write(
        BillTagsCompanion(
          deletedAt: Value(now),
          updatedAt: Value(now),
          rev: Value(link.rev + 1),
        ),
      );
    }
    for (final r in refunds) {
      await (db.update(db.refunds)..where((t) => t.id.equals(r.id))).write(
        RefundsCompanion(
          deletedAt: Value(now),
          updatedAt: Value(now),
          rev: Value(r.rev + 1),
        ),
      );
    }
    for (final a in [...billAttachments, ...refundAttachments]) {
      await (db.update(db.attachments)..where((t) => t.id.equals(a.id))).write(
        AttachmentsCompanion(
          deletedAt: Value(now),
          updatedAt: Value(now),
          rev: Value(a.rev + 1),
        ),
      );
    }
    await (db.update(db.bills)..where((b) => b.id.equals(id))).write(
      BillsCompanion(
        deletedAt: Value(now),
        updatedAt: Value(now),
        rev: Value(current.rev + 1),
      ),
    );
  }

  /// 撤销 [softDeleteBill] / [batchDeleteBills]，返回恢复了几笔。
  ///
  /// 跟着账单一起删的退款、图片、标签用的是同一个删除时间，照这个找回来；
  /// 删账单之前就单独删掉的不动，标签本身已经删掉的也不再挂上。
  Future<int> restoreBills(Iterable<int> billIds) => db.transaction(() async {
    var restored = 0;
    for (final id in billIds.toSet()) {
      final bill = await (db.select(db.bills)..where((b) => b.id.equals(id))).getSingleOrNull();
      final deletedAt = bill?.deletedAt;
      if (bill == null || deletedAt == null) continue;
      final now = DateTime.now();
      final refunds = await (db.select(db.refunds)
            ..where((r) => r.billId.equals(id) & r.deletedAt.equals(deletedAt)))
          .get();
      for (final r in refunds) {
        await (db.update(db.refunds)..where((t) => t.id.equals(r.id))).write(
          RefundsCompanion(deletedAt: const Value(null), updatedAt: Value(now), rev: Value(r.rev + 1)),
        );
      }
      final attachments = await (db.select(db.attachments)
            ..where(
              (a) =>
                  a.deletedAt.equals(deletedAt) &
                  ((a.ownerType.equalsValue(AttachmentOwnerType.bill) & a.ownerId.equals(id)) |
                      (a.ownerType.equalsValue(AttachmentOwnerType.refund) &
                          a.ownerId.isIn([for (final r in refunds) r.id]))),
            ))
          .get();
      for (final a in attachments) {
        await (db.update(db.attachments)..where((t) => t.id.equals(a.id))).write(
          AttachmentsCompanion(deletedAt: const Value(null), updatedAt: Value(now), rev: Value(a.rev + 1)),
        );
      }
      final links = await (db.select(db.billTags).join([
        innerJoin(db.tags, db.tags.id.equalsExp(db.billTags.tagId)),
      ])
            ..where(
              db.billTags.billId.equals(id) & db.billTags.deletedAt.equals(deletedAt) & db.tags.deletedAt.isNull(),
            ))
          .get();
      for (final row in links) {
        final link = row.readTable(db.billTags);
        await (db.update(db.billTags)..where((t) => t.id.equals(link.id))).write(
          BillTagsCompanion(deletedAt: const Value(null), updatedAt: Value(now), rev: Value(link.rev + 1)),
        );
      }
      await (db.update(db.bills)..where((b) => b.id.equals(id))).write(
        BillsCompanion(deletedAt: const Value(null), updatedAt: Value(now), rev: Value(bill.rev + 1)),
      );
      restored++;
    }
    return restored;
  });

  // ---------------------------------------------------------------------------
  // 批量编辑：都在同一个事务里完成，所有写入自动进入同步队列
  // ---------------------------------------------------------------------------

  /// 按 id 取未删除的账单（批量操作前用来判断收支类型等）。
  /// 只改文字，不碰其他字段。
  Future<void> updateTexts(int id, {String? note, String? merchant}) async {
    final current = await getBill(id);
    if (current == null) throw StateError('账单不存在或已删除');
    await (db.update(db.bills)..where((b) => b.id.equals(id))).write(
      BillsCompanion(
        note: note == null ? const Value.absent() : Value(note),
        merchant: merchant == null ? const Value.absent() : Value(merchant),
        updatedAt: Value(DateTime.now()),
        rev: Value(current.rev + 1),
      ),
    );
  }

  Future<List<Bill>> getBillsByIds(Iterable<int> billIds) => _activeBills(billIds);

  Future<List<Bill>> _activeBills(Iterable<int> billIds) async {
    final ids = billIds.toSet().toList();
    if (ids.isEmpty) return const [];
    return (db.select(db.bills)
          ..where((b) => b.id.isIn(ids) & b.deletedAt.isNull()))
        .get();
  }

  Future<void> batchAddTags(Iterable<int> billIds, List<int> tagIds) async {
    final wanted = tagIds.toSet().toList();
    if (wanted.isEmpty) return;
    final now = DateTime.now();
    await db.transaction(() async {
      final bills = await _activeBills(billIds);
      for (final bill in bills) {
        final links = await (db.select(db.billTags)
              ..where((bt) => bt.billId.equals(bill.id) & bt.deletedAt.isNull()))
            .get();
        final existing = {for (final l in links) l.tagId};
        var changed = false;
        for (final tagId in wanted) {
          if (existing.contains(tagId)) continue;
          await db.into(db.billTags).insert(
                BillTagsCompanion.insert(
                  uuid: _uuid.v4(),
                  billId: bill.id,
                  tagId: tagId,
                  createdAt: now,
                  updatedAt: now,
                  deviceId: Value(db.deviceId),
                ),
              );
          changed = true;
        }
        if (changed) {
          await (db.update(db.bills)..where((b) => b.id.equals(bill.id))).write(
            BillsCompanion(updatedAt: Value(now), rev: Value(bill.rev + 1)),
          );
        }
      }
    });
  }

  Future<void> batchRemoveTags(Iterable<int> billIds, List<int> tagIds) async {
    final unwanted = tagIds.toSet().toList();
    if (unwanted.isEmpty) return;
    final now = DateTime.now();
    await db.transaction(() async {
      final bills = await _activeBills(billIds);
      for (final bill in bills) {
        final links = await (db.select(db.billTags)
              ..where(
                (bt) =>
                    bt.billId.equals(bill.id) &
                    bt.tagId.isIn(unwanted) &
                    bt.deletedAt.isNull(),
              ))
            .get();
        if (links.isEmpty) continue;
        for (final link in links) {
          await (db.update(db.billTags)..where((bt) => bt.id.equals(link.id))).write(
            BillTagsCompanion(
              deletedAt: Value(now),
              updatedAt: Value(now),
              rev: Value(link.rev + 1),
            ),
          );
        }
        await (db.update(db.bills)..where((b) => b.id.equals(bill.id))).write(
          BillsCompanion(updatedAt: Value(now), rev: Value(bill.rev + 1)),
        );
      }
    });
  }

  Future<void> batchSetCategory(Iterable<int> billIds, int? categoryId) async {
    final now = DateTime.now();
    await db.transaction(() async {
      final bills = await _activeBills(billIds);
      for (final bill in bills) {
        await (db.update(db.bills)..where((b) => b.id.equals(bill.id))).write(
          BillsCompanion(
            categoryId: Value(categoryId),
            updatedAt: Value(now),
            rev: Value(bill.rev + 1),
          ),
        );
      }
    });
  }

  Future<void> batchSetAccount(Iterable<int> billIds, int? accountId) async {
    final accountText = await _resolveAccountText(accountId: accountId, account: '');
    final now = DateTime.now();
    await db.transaction(() async {
      final bills = await _activeBills(billIds);
      for (final bill in bills) {
        await (db.update(db.bills)..where((b) => b.id.equals(bill.id))).write(
          BillsCompanion(
            accountId: Value(accountId),
            account: Value(accountText),
            updatedAt: Value(now),
            rev: Value(bill.rev + 1),
          ),
        );
      }
    });
  }

  Future<void> batchSetMember(Iterable<int> billIds, int? memberId) async {
    final now = DateTime.now();
    await db.transaction(() async {
      final bills = await _activeBills(billIds);
      for (final bill in bills) {
        await (db.update(db.bills)..where((b) => b.id.equals(bill.id))).write(
          BillsCompanion(
            memberId: Value(memberId),
            updatedAt: Value(now),
            rev: Value(bill.rev + 1),
          ),
        );
      }
    });
  }

  Future<int> _refundedCents(int billId) async {
    final refunds = await (db.select(db.refunds)
          ..where((r) => r.billId.equals(billId) & r.deletedAt.isNull()))
        .get();
    return refunds.fold<int>(0, (sum, r) => sum + r.amount);
  }

  Future<void> batchSetReimbursement(
    Iterable<int> billIds,
    ReimburseStatus status,
  ) async {
    final now = DateTime.now();
    await db.transaction(() async {
      final bills = await _activeBills(billIds);
      for (final bill in bills) {
        if (status == ReimburseStatus.done) {
          if (bill.reimburseStatus == ReimburseStatus.done &&
              bill.reimbursedAmount > 0) {
            continue;
          }
          // 报销金额 = 账单金额 − 已退款；已经全额退款的账单不用报销，跳过。
          final reimbursable = bill.amount - await _refundedCents(bill.id);
          if (reimbursable <= 0) continue;
          await (db.update(db.bills)..where((b) => b.id.equals(bill.id))).write(
            BillsCompanion(
              reimburseStatus: const Value(ReimburseStatus.done),
              reimbursedAmount: Value(reimbursable),
              reimbursedAt: Value(now),
              reimburseNote: const Value(''),
              updatedAt: Value(now),
              rev: Value(bill.rev + 1),
            ),
          );
        } else {
          await (db.update(db.bills)..where((b) => b.id.equals(bill.id))).write(
            BillsCompanion(
              reimburseStatus: Value(status),
              reimbursedAmount: const Value(0),
              reimbursedAt: const Value(null),
              reimburseNote: const Value(''),
              updatedAt: Value(now),
              rev: Value(bill.rev + 1),
            ),
          );
        }
      }
    });
  }

  Future<void> batchDeleteBills(Iterable<int> billIds) async {
    final ids = billIds.toSet().toList();
    if (ids.isEmpty) return;
    await db.transaction(() async {
      for (final id in ids) {
        final current = await getBill(id);
        if (current == null) continue;
        await _softDeleteBillInTx(current);
      }
    });
  }

  // ---------------------------------------------------------------------------
  // 读取
  // ---------------------------------------------------------------------------

  Future<Bill?> getBill(int id) {
    return (db.select(db.bills)
          ..where((b) => b.id.equals(id) & b.deletedAt.isNull()))
        .getSingleOrNull();
  }

  Expression<bool> _billFilter(
    Bills b, {
    DateTime? start,
    DateTime? end,
    int? memberId,
  }) {
    Expression<bool> expr = b.deletedAt.isNull();
    if (start != null) {
      expr = expr & b.occurredAt.isBiggerOrEqualValue(start);
    }
    if (end != null) {
      expr = expr & b.occurredAt.isSmallerThanValue(end);
    }
    if (memberId != null) {
      expr = expr & b.memberId.equals(memberId);
    }
    return expr;
  }

  Future<List<Bill>> getBills({
    DateTime? start,
    DateTime? end,
    int? memberId,
  }) {
    final query = db.select(db.bills)
      ..where((b) => _billFilter(b, start: start, end: end, memberId: memberId))
      ..orderBy([
        (b) => OrderingTerm.desc(b.occurredAt),
        (b) => OrderingTerm.desc(b.id),
      ]);
    return query.get();
  }

  /// 默认账本里有没有账单，不管哪个月。
  Stream<bool> watchHasBills() {
    final query = db.selectOnly(db.bills)
      ..addColumns([db.bills.id])
      ..where(db.bills.deletedAt.isNull())
      ..limit(1);
    return query.watch().map((rows) => rows.isNotEmpty).distinct();
  }

  /// 最早一笔账单的时间；没有账单时为空。
  Future<DateTime?> getFirstBillDate() async {
    final first = db.bills.occurredAt.min();
    final row = await (db.selectOnly(db.bills)
          ..addColumns([first])
          ..where(db.bills.deletedAt.isNull()))
        .getSingle();
    return row.read(first);
  }

  Stream<List<Bill>> watchBills({
    DateTime? start,
    DateTime? end,
    int? memberId,
  }) {
    final query = db.select(db.bills)
      ..where((b) => _billFilter(b, start: start, end: end, memberId: memberId))
      ..orderBy([
        (b) => OrderingTerm.desc(b.occurredAt),
        (b) => OrderingTerm.desc(b.id),
      ]);
    return query.watch();
  }

  Future<List<Bill>> _filterByAccount(List<Bill> bills, int? accountId) async {
    if (accountId == null) return bills;
    final account = await (db.select(db.accounts)
          ..where((a) => a.id.equals(accountId)))
        .getSingleOrNull();
    if (account == null) return const [];
    return bills
        .where(
          (b) =>
              b.accountId == accountId ||
              (b.accountId == null && b.account.trim() == account.name),
        )
        .toList();
  }

  /// 只取 [ids] 里的。太多时不筛：SQLite 一条语句最多带三万多个参数，
  /// 而且那时差不多就是整张表，多读的几行后面用不上就是了。
  Expression<bool> _among(Expression<int> column, List<int> ids) =>
      ids.length > 10000 ? const Constant(true) : column.isIn(ids);

  Future<List<BillListItem>> _buildItems(List<Bill> bills) async {
    if (bills.isEmpty) return const [];
    final ids = bills.map((b) => b.id).toList();
    final categories = await db.select(db.categories).get();
    final categoryById = {for (final c in categories) c.id: c};
    final members = await db.select(db.members).get();
    final memberById = {for (final m in members) m.id: m};
    final tagsByBill = await _tagsByBill(ids);
    final attachmentsByBill = await _attachmentsByOwner(AttachmentOwnerType.bill, ids);

    final refunds = await (db.select(db.refunds)
          ..where((r) => r.deletedAt.isNull() & _among(r.billId, ids)))
        .get();
    final refundedByBill = <int, int>{};
    for (final refund in refunds) {
      refundedByBill[refund.billId] =
          (refundedByBill[refund.billId] ?? 0) + refund.amount;
    }

    return bills.map((bill) {
      final refunded = refundedByBill[bill.id] ?? 0;
      return BillListItem(
        bill: bill,
        category: bill.categoryId == null ? null : categoryById[bill.categoryId],
        member: bill.memberId == null ? null : memberById[bill.memberId],
        tags: tagsByBill[bill.id] ?? const [],
        attachments: attachmentsByBill[bill.id] ?? const [],
        refundedCents: refunded,
        netAmountCents: computeNetAmountCents(
          amountCents: bill.amount,
          refundedCents: refunded,
          reimbursedCents: _reimbursedOf(bill),
        ),
      );
    }).toList();
  }

  /// 主页列表：账单 + 分类/成员/标签/附件 + 退款合计 + 净额。
  ///
  /// [tagId] 为标签筛选：选一级标签时包含它下面所有二级标签的账单；
  /// [accountId] 为账户筛选（兼容尚未关联 accountId 的老账单按账户名匹配）。
  Future<List<BillListItem>> getBillList({
    required DateTime start,
    required DateTime end,
    int? memberId,
    int? tagId,
    int? accountId,
  }) async {
    var bills = await getBills(start: start, end: end, memberId: memberId);
    if (tagId != null) {
      final allowed = await _billIdsHavingTag(tagId);
      bills = bills.where((b) => allowed.contains(b.id)).toList();
    }
    bills = await _filterByAccount(bills, accountId);
    return _buildItems(bills);
  }

  Stream<List<BillListItem>> watchBillList({
    required DateTime start,
    required DateTime end,
    int? memberId,
    int? tagId,
    int? accountId,
  }) {
    return watchWithTableUpdates(
      db,
      () => getBillList(
        start: start,
        end: end,
        memberId: memberId,
        tagId: tagId,
        accountId: accountId,
      ),
    );
  }

  /// 整本账，搜索页和选原账单时一次读好，再用 [filterBills] 边输边找。
  Future<List<BillListItem>> getAllItems() async => _buildItems(await getBills());

  Stream<List<BillListItem>> watchAllItems() => watchWithTableUpdates(db, getAllItems);

  /// 标签筛选命中的账单 id：一级标签自动带上它的二级标签。
  Future<Set<int>> _billIdsHavingTag(int tagId) async {
    final tags = await (db.select(db.tags)..where((t) => t.deletedAt.isNull())).get();
    Tag? selected;
    for (final tag in tags) {
      if (tag.id == tagId) {
        selected = tag;
        break;
      }
    }
    if (selected == null) return const <int>{};
    final tagIds = <int>{tagId};
    if (selected.parentId == null) {
      for (final tag in tags) {
        if (tag.parentId == tagId) tagIds.add(tag.id);
      }
    }
    final links = await (db.select(db.billTags)
          ..where((bt) => bt.deletedAt.isNull() & bt.tagId.isIn(tagIds)))
        .get();
    return {for (final link in links) link.billId};
  }

  /// 账单详情（含退款及各自图片）。
  /// 报销管理：所有设置了「待报销 / 已报销」的账单（不限月份），按发生时间倒序。
  Future<List<BillListItem>> getReimbursementItems() async {
    final query = db.select(db.bills)
      ..where((b) => b.deletedAt.isNull() & b.reimburseStatus.equalsValue(ReimburseStatus.none).not())
      ..orderBy([(b) => OrderingTerm.desc(b.occurredAt), (b) => OrderingTerm.desc(b.id)]);
    return _buildItems(await query.get());
  }

  Stream<List<BillListItem>> watchReimbursementItems() =>
      watchWithTableUpdates(db, getReimbursementItems);

  Future<BillDetail?> getBillDetail(int billId) async {
    final bill = await getBill(billId);
    if (bill == null) return null;

    final category = bill.categoryId == null
        ? null
        : await (db.select(db.categories)
              ..where((c) => c.id.equals(bill.categoryId!)))
            .getSingleOrNull();
    final member = bill.memberId == null
        ? null
        : await (db.select(db.members)
              ..where((m) => m.id.equals(bill.memberId!)))
            .getSingleOrNull();
    final tagsByBill = await _tagsByBill([billId]);
    final attachmentsByBill =
        await _attachmentsByOwner(AttachmentOwnerType.bill, [billId]);

    final refunds = await (db.select(db.refunds)
          ..where((r) => r.billId.equals(billId) & r.deletedAt.isNull())
          ..orderBy([
            (r) => OrderingTerm.asc(r.occurredAt),
            (r) => OrderingTerm.asc(r.id),
          ]))
        .get();
    final refundIds = refunds.map((r) => r.id).toList();
    final refundAttachments =
        await _attachmentsByOwner(AttachmentOwnerType.refund, refundIds);

    var refunded = 0;
    final refundItems = <RefundWithAttachments>[];
    for (final refund in refunds) {
      refunded += refund.amount;
      refundItems.add(
        RefundWithAttachments(
          refund: refund,
          attachments: refundAttachments[refund.id] ?? const [],
        ),
      );
    }

    return BillDetail(
      bill: bill,
      category: category,
      member: member,
      tags: tagsByBill[billId] ?? const [],
      attachments: attachmentsByBill[billId] ?? const [],
      refunds: refundItems,
      refundedCents: refunded,
      netAmountCents: computeNetAmountCents(
        amountCents: bill.amount,
        refundedCents: refunded,
        reimbursedCents: _reimbursedOf(bill),
      ),
    );
  }

  Stream<BillDetail?> watchBillDetail(int billId) {
    return watchWithTableUpdates(db, () => getBillDetail(billId));
  }

  /// 月度汇总。[start] 含，[end] 不含。
  Future<MonthSummary> getMonthSummary({
    required DateTime start,
    required DateTime end,
    int? memberId,
    int? tagId,
  }) async {
    final items = await getBillList(
      start: start,
      end: end,
      memberId: memberId,
      tagId: tagId,
    );
    return summarizeBillItems(items);
  }

  Stream<MonthSummary> watchMonthSummary({
    required DateTime start,
    required DateTime end,
    int? memberId,
    int? tagId,
  }) {
    return watchBillList(
      start: start,
      end: end,
      memberId: memberId,
      tagId: tagId,
    ).map(summarizeBillItems);
  }

  Future<Map<int, List<Tag>>> _tagsByBill(List<int> billIds) async {
    if (billIds.isEmpty) return const {};
    final rows = await (db.select(db.billTags).join([
      innerJoin(db.tags, db.tags.id.equalsExp(db.billTags.tagId)),
    ])
          ..where(
            _among(db.billTags.billId, billIds) &
                db.billTags.deletedAt.isNull() &
                db.tags.deletedAt.isNull(),
          ))
        .get();
    final result = <int, List<Tag>>{};
    for (final row in rows) {
      final link = row.readTable(db.billTags);
      final tag = row.readTable(db.tags);
      result.putIfAbsent(link.billId, () => []).add(tag);
    }
    for (final list in result.values) {
      list.sort((a, b) {
        final cmp = a.sort.compareTo(b.sort);
        return cmp != 0 ? cmp : a.id.compareTo(b.id);
      });
    }
    return result;
  }

  Future<Map<int, List<Attachment>>> _attachmentsByOwner(
    AttachmentOwnerType ownerType,
    List<int> ownerIds,
  ) async {
    if (ownerIds.isEmpty) return const {};
    final rows = await (db.select(db.attachments)
          ..where(
            (a) =>
                a.ownerType.equalsValue(ownerType) &
                _among(a.ownerId, ownerIds) &
                a.deletedAt.isNull(),
          )
          ..orderBy([
            (a) => OrderingTerm.asc(a.sortKey),
            (a) => OrderingTerm.asc(a.id),
          ]))
        .get();
    final result = <int, List<Attachment>>{};
    for (final attachment in rows) {
      result.putIfAbsent(attachment.ownerId, () => []).add(attachment);
    }
    return result;
  }
}

int? _parseAmountQuery(String raw) {
  var s = raw
      .trim()
      .replaceAll('¥', '')
      .replaceAll('￥', '')
      .replaceAll(',', '')
      .replaceAll('，', '');
  if (s.endsWith('元')) s = s.substring(0, s.length - 1);
  s = s.trim();
  if (!RegExp(r'^\d+(\.\d{0,2})?$').hasMatch(s)) return null;
  return parseYuanToCents(s);
}

/// 在已经读好的 [items] 里找账单：按标题、备注、商户、分类名、标签名、账户名、成员名、金额匹配，
/// 金额 `23.5` / `¥23.50` 都能对上 ¥23.50。空格隔开的几个词都要对得上，
/// 不要求在同一个地方，比如「瑞幸 23.5」。[start] 含，[end] 不含。
List<BillListItem> filterBills(
  List<BillListItem> items,
  List<Category> categories, {
  String query = '',
  DateTime? start,
  DateTime? end,
  BillType? type,
}) {
  final words = [
    for (final w in query.trim().toLowerCase().split(RegExp(r'\s+')))
      if (w.isNotEmpty) (text: w, amount: _parseAmountQuery(w)),
  ];
  if (words.isEmpty && start == null && end == null && type == null) return items;
  final catName = {for (final c in categories) c.id: c.name.toLowerCase()};
  // 分类、成员、标签、账户就那么几个，几万笔账单里反复出现，换成小写只做一次。
  final lowered = <String, String>{};
  String low(String s) => s.isEmpty ? '' : lowered[s] ??= s.toLowerCase();

  bool hit(BillListItem item, String w, int? amount) {
    final b = item.bill;
    if (b.title.toLowerCase().contains(w)) return true;
    if (b.note.isNotEmpty && b.note.toLowerCase().contains(w)) return true;
    if (b.merchant.isNotEmpty && b.merchant.toLowerCase().contains(w)) return true;
    if (low(b.account).contains(w)) return true;
    if (low(item.member?.name ?? '').contains(w)) return true;
    final cat = item.category;
    if (cat != null) {
      if (low(cat.name).contains(w)) return true;
      if (cat.parentId != null && (catName[cat.parentId] ?? '').contains(w)) return true;
    }
    for (final t in item.tags) {
      if (low(t.name).contains(w)) return true;
    }
    return amount != null && (b.amount == amount || item.netAmountCents.abs() == amount);
  }

  return [
    for (final item in items)
      if ((type == null || item.bill.type == type) &&
          (start == null || !item.bill.occurredAt.isBefore(start)) &&
          (end == null || item.bill.occurredAt.isBefore(end)) &&
          words.every((w) => hit(item, w.text, w.amount)))
        item,
  ];
}
