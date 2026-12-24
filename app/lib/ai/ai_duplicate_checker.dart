import 'package:drift/drift.dart';

import '../data/database/app_database.dart';
import '../data/database/tables.dart';
import 'ai_import_job.dart';

/// 在已有账单里找和草稿疑似重复的一笔。
///
/// - 强匹配（默认不保存）：草稿里有图片已经挂在某笔未删除的账单上（同一张截图记过）；
///   或者同类型、同金额、发生时间相差不到 2 分钟。
/// - 弱匹配（只提醒）：同类型、同金额、同一天。
///
/// [occurredAt] 为空（截图上没识别到时间）时只按图片判断。
Future<AiDuplicateMatch?> findDuplicateBill(
  AppDatabase db, {
  required BillType type,
  required int amountCents,
  required DateTime? occurredAt,
  List<String> imageShas = const [],
}) async {
  Future<AiDuplicateMatch> describe(
    Bill bill, {
    required bool strong,
    required String reason,
  }) async {
    var title = bill.title.trim();
    if (title.isEmpty && bill.categoryId != null) {
      final cat = await (db.select(
        db.categories,
      )..where((c) => c.id.equals(bill.categoryId!))).getSingleOrNull();
      title = cat?.name ?? '';
    }
    if (title.isEmpty) title = bill.note.trim().split('\n').first;
    if (title.isEmpty) title = type == BillType.income ? '收入' : '支出';
    String? memberName;
    if (bill.memberId != null) {
      final m = await (db.select(
        db.members,
      )..where((t) => t.id.equals(bill.memberId!))).getSingleOrNull();
      memberName = m?.name;
    }
    return AiDuplicateMatch(
      billId: bill.id,
      title: title,
      amountCents: bill.amount,
      occurredAt: bill.occurredAt,
      strong: strong,
      reason: reason,
      memberName: memberName,
    );
  }

  // 1) 同一张截图已经挂在别的账单上。
  final shas = imageShas.where((s) => s.isNotEmpty).toSet().toList();
  if (shas.isNotEmpty) {
    final atts =
        await (db.select(db.attachments)..where(
              (a) =>
                  a.sha256.isIn(shas) &
                  a.deletedAt.isNull() &
                  a.ownerType.equalsValue(AttachmentOwnerType.bill),
            ))
            .get();
    final ownerIds = atts.map((a) => a.ownerId).toSet().toList();
    if (ownerIds.isNotEmpty) {
      final bills =
          await (db.select(db.bills)
                ..where((b) => b.id.isIn(ownerIds) & b.deletedAt.isNull())
                ..orderBy([(b) => OrderingTerm.desc(b.occurredAt)]))
              .get();
      if (bills.isNotEmpty) {
        // 金额一样的优先。
        final best = bills.firstWhere(
          (b) => b.amount == amountCents,
          orElse: () => bills.first,
        );
        return describe(best, strong: true, reason: '同一张截图已经记过');
      }
    }
  }

  // 2) 同类型同金额、同一天。
  if (occurredAt == null) return null;
  final dayStart = DateTime(occurredAt.year, occurredAt.month, occurredAt.day);
  final dayEnd = dayStart.add(const Duration(days: 1));
  final sameDay =
      await (db.select(db.bills)..where(
            (b) =>
                b.deletedAt.isNull() &
                b.type.equalsValue(type) &
                b.amount.equals(amountCents) &
                b.occurredAt.isBiggerOrEqualValue(dayStart) &
                b.occurredAt.isSmallerThanValue(dayEnd),
          ))
          .get();
  if (sameDay.isEmpty) return null;
  sameDay.sort(
    (a, b) => a.occurredAt
        .difference(occurredAt)
        .abs()
        .compareTo(b.occurredAt.difference(occurredAt).abs()),
  );
  final nearest = sameDay.first;
  final gap = nearest.occurredAt.difference(occurredAt).abs();
  if (gap < const Duration(minutes: 2)) {
    return describe(nearest, strong: true, reason: '金额和时间都一样');
  }
  return describe(nearest, strong: false, reason: '同一天有一笔金额相同的账单');
}
