import 'package:drift/drift.dart';

import '../data/database/app_database.dart';
import '../data/database/tables.dart';
import 'ai_import_job.dart';

const _closeGap = Duration(minutes: 2);

/// 两个记账时间是不是同一会儿：相差不到 2 分钟，跨了午夜也算。
/// 零点整的记录只有日期没有钟点，不能拿它和另一天比时间。
bool isCloseInTime(DateTime a, DateTime b) {
  if (a.difference(b).abs() >= _closeGap) return false;
  if (_sameDay(a, b)) return true;
  bool dateOnly(DateTime d) => d.hour == 0 && d.minute == 0 && d.second == 0;
  return !dateOnly(a) && !dateOnly(b);
}

bool _sameDay(DateTime a, DateTime b) =>
    a.year == b.year && a.month == b.month && a.day == b.day;

/// 查时间相近的账单时，日期范围两头要多取这么多。
DateTime duplicateSearchStart(DateTime time) {
  final day = DateTime(time.year, time.month, time.day);
  final early = time.subtract(_closeGap);
  return early.isBefore(day) ? early : day;
}

/// 同上，不含这一刻。
DateTime duplicateSearchEnd(DateTime time) {
  final day = DateTime(time.year, time.month, time.day + 1);
  final late = time.add(_closeGap);
  return late.isAfter(day) ? late : day;
}

/// 在已有账单里找和草稿疑似重复的，最像的排前面，可能有好几笔。
///
/// - 强匹配（默认不保存）：草稿里有图片已经挂在某笔未删除的账单上（同一张截图记过）；
///   或者同类型、同金额、发生时间相差不到 2 分钟（见 [isCloseInTime]）。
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
  final found = <int, (Bill, bool, String)>{};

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
              ..where(
                (b) =>
                    b.id.isIn({for (final a in atts) a.ownerId}) &
                    b.id.isNotIn(ignoreBillIds) &
                    b.deletedAt.isNull(),
              )
              ..orderBy([(b) => OrderingTerm.desc(b.occurredAt)]))
            .get();
    for (final same in [true, false]) {
      for (final b in bills.where((b) => (b.amount == amountCents) == same)) {
        found[b.id] = (b, true, '同一张截图');
      }
    }
  }

  // 2) 同类型同金额、同一天或只隔着午夜一会儿，时间近的排前面。
  if (occurredAt != null) {
    final nearby =
        await (db.select(db.bills)..where(
              (b) =>
                  b.deletedAt.isNull() &
                  b.id.isNotIn(ignoreBillIds) &
                  b.type.equalsValue(type) &
                  b.amount.equals(amountCents) &
                  b.occurredAt.isBiggerOrEqualValue(
                    duplicateSearchStart(occurredAt),
                  ) &
                  b.occurredAt.isSmallerThanValue(
                    duplicateSearchEnd(occurredAt),
                  ),
            ))
            .get();
    Duration gap(Bill b) => b.occurredAt.difference(occurredAt).abs();
    nearby.sort((a, b) => gap(a).compareTo(gap(b)));
    for (final b in nearby) {
      if (found.containsKey(b.id)) continue;
      final close = isCloseInTime(b.occurredAt, occurredAt);
      if (!close && !_sameDay(b.occurredAt, occurredAt)) continue;
      found[b.id] = (b, close, close ? '金额和时间相同' : '当天金额相同');
    }
  }

  // 先按匹配优先级去重，再按需批量读取名称。名称查询不改变候选顺序。
  final categories = <int, String>{};
  final members = <int, String>{};
  final categoryIds = {
    for (final (bill, _, _) in found.values)
      if (bill.title.trim().isEmpty) ?bill.categoryId,
  }.toList();
  final memberIds = {for (final (bill, _, _) in found.values) ?bill.memberId}
      .toList();
  const batch = 500;
  for (var i = 0; i < categoryIds.length; i += batch) {
    final rows = await (db.select(
      db.categories,
    )..where((c) => c.id.isIn(categoryIds.skip(i).take(batch)))).get();
    for (final c in rows) {
      categories[c.id] = c.name;
    }
  }
  for (var i = 0; i < memberIds.length; i += batch) {
    final rows = await (db.select(
      db.members,
    )..where((m) => m.id.isIn(memberIds.skip(i).take(batch)))).get();
    for (final m in rows) {
      members[m.id] = m.name;
    }
  }

  String titleOf(Bill bill) {
    var title = bill.title.trim();
    if (title.isEmpty) title = categories[bill.categoryId] ?? '';
    if (title.isEmpty) title = bill.note.trim().split('\n').first;
    return title.isNotEmpty ? title : (type == BillType.income ? '收入' : '支出');
  }

  return [
    for (final (bill, strong, reason) in found.values)
      AiDuplicateMatch(
        billId: bill.id,
        title: titleOf(bill),
        amountCents: bill.amount,
        occurredAt: bill.occurredAt,
        strong: strong,
        reason: reason,
        memberName: members[bill.memberId],
      ),
  ];
}
