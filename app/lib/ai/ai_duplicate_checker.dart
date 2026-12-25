import 'package:drift/drift.dart';

import '../data/database/app_database.dart';
import '../data/database/tables.dart';
import 'ai_import_job.dart';

/// 在已有账单里找和草稿疑似重复的，最像的排前面，可能有好几笔。
///
/// - 强匹配（默认不保存）：草稿里有图片已经挂在某笔未删除的账单上（同一张截图记过）；
///   或者同类型、同金额、发生时间相差不到 2 分钟。
/// - 弱匹配（只提醒）：同类型、同金额、同一天。
///
/// [ignoreBillIds]：同一次识别里先存下的几笔，不算重复。
/// [occurredAt] 为空（截图上没识别到时间）时只按图片判断。
Future<List<AiDuplicateMatch>> findDuplicateBills(
  AppDatabase db, {
  required BillType type,
  required int amountCents,
  required DateTime? occurredAt,
  List<String> imageShas = const [],
  Set<int> ignoreBillIds = const {},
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

  final found = <int, AiDuplicateMatch>{};

  // 1) 同一张截图已经挂在别的账单上，金额一样的排前面。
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
    final bills =
          await (db.select(db.bills)
                ..where((b) => b.id.isIn({for (final a in atts) a.ownerId}) & b.id.isNotIn(ignoreBillIds) &
                    b.deletedAt.isNull())
                ..orderBy([(b) => OrderingTerm.desc(b.occurredAt)]))
              .get();
    for (final same in [true, false]) {
      for (final b in bills.where(
          (b) => (b.amount == amountCents) == same)) {
        found[b.id] = await describe(b, strong: true, reason: '同一张截图');
      }
    }
  }

  // 2) 同类型同金额、同一天，时间近的排前面。
  if (occurredAt == null) return [...found.values];
  final dayStart = DateTime(occurredAt.year, occurredAt.month, occurredAt.day);
  final dayEnd = DateTime(occurredAt.year, occurredAt.month, occurredAt.day + 1);
  final sameDay =
      await (db.select(db.bills)..where(
            (b) =>
                b.deletedAt.isNull() &
                b.id.isNotIn(ignoreBillIds) &
                b.type.equalsValue(type) &
                b.amount.equals(amountCents) &
                b.occurredAt.isBiggerOrEqualValue(dayStart) &
                b.occurredAt.isSmallerThanValue(dayEnd),
          ))
          .get();
  Duration gap(Bill b) => b.occurredAt
        .difference(occurredAt)
        .abs();
  sameDay.sort((a, b) => gap(a).compareTo(gap(b)),
  );
  for (final b in sameDay) {
    if (found.containsKey(b.id)) continue;
    final close = gap(b) < const Duration(minutes: 2);
    found[b.id] = await describe(b, strong: close, reason: close ? '金额和时间相同' : '当天金额相同');
  }
  return [...found.values];
}
