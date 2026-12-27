import 'dart:convert';

import 'package:drift/drift.dart';

import '../database/app_database.dart';
import '../database/write_marks.dart';
import 'recurring_schedule.dart';

class RecurringGenerationResult {
  const RecurringGenerationResult({
    required this.generatedCount,
    required this.generatedBillIds,
  });

  final int generatedCount;
  final List<int> generatedBillIds;

  static const empty = RecurringGenerationResult(
    generatedCount: 0,
    generatedBillIds: [],
  );
}

class _DueOccurrence {
  const _DueOccurrence(this.key, this.date, this.uuid);

  final String key;
  final DateTime date;
  final String uuid;
}

/// 按周期规则补齐所有到期还没生成的账单。
///
/// 去重靠协议 3.6 的确定性 UUIDv5：生成前先查本地是否已有同 uuid 的账单，
/// **已软删除的也算存在**并跳过，避免被别的设备或本机重新生成。
class RecurringGenerator {
  RecurringGenerator(this.db);

  final AppDatabase db;

  /// 每本账最后一次补齐成功的日子，按数据库实例记；关库重开自然清空。
  /// 启动、同步、直连和回到前台都看这一份，失败当天回前台才会重试。
  static final Expando<DateTime> _doneDay = Expando<DateTime>('recurringDueDone');

  /// 这本账最后一次补齐成功的日子；没成功过是 null。
  static DateTime? doneDayFor(AppDatabase db) => _doneDay[db];

  Future<RecurringGenerationResult> generateDue({DateTime? now}) async {
    final timestamp = now ?? DateTime.now();
    final today = dateOnly(timestamp);
    try {
      final result = await _generateDue(timestamp, today);
      _doneDay[db] = today;
      return result;
    } catch (_) {
      _doneDay[db] = null;
      rethrow;
    }
  }

  Future<RecurringGenerationResult> _generateDue(DateTime timestamp, DateTime today) async {
    await _removeDuplicateTags(timestamp);
    final rules = await (db.select(db.recurringRules)
          ..where((r) => r.deletedAt.isNull() & r.enabled.equals(true)))
        .get();
    if (rules.isEmpty) return RecurringGenerationResult.empty;

    // 分类、账户一次查出来：别的手机删掉后同步过来的规则可能还指着它们，
    // 新生成的账单按恢复账单的规则处理，不挂回已删的分类和账户。
    final activeCategoryIds = {
      for (final c in await (db.select(db.categories)..where((c) => c.deletedAt.isNull())).get()) c.id,
    };
    final activeAccountIds = {
      for (final a in await (db.select(db.accounts)..where((a) => a.deletedAt.isNull())).get()) a.id,
    };

    final generatedIds = <int>[];
    // 自动生成的账单不能盖掉别的设备上已经改过的同一期。
    await db.stampingOrigin(() async {
      for (final rule in rules) {
        if (rule.amount <= 0 || rule.everyN < 1) continue;
        final start = dateOnly(rule.startDate);
        final end = rule.endDate == null ? null : dateOnly(rule.endDate!);

        // 只读索引中的有效期次，避免为已有账单重复计算 UUID 和加载整行。
        // 空缺仍走下方的 UUID、软删除和直连删除记录检查。
        final bills = db.bills;
        final active = await (db.selectOnly(bills)
              ..addColumns([bills.recurringOccurrence])
              ..where(bills.recurringRuleId.equals(rule.id) &
                  bills.deletedAt.isNull() &
                  bills.recurringOccurrence.isNotNull()))
            .get();
        final covered = {for (final row in active) row.read(bills.recurringOccurrence)};
        final last = rule.lastOccurrence?.trim() ?? '';
        final due = <_DueOccurrence>[];
        // 上限保护：每天一期的规则也覆盖 270 年。
        for (var index = 0; index < 100000; index++) {
          final occ = recurringOccurrenceAt(
            frequency: rule.frequency,
            everyN: rule.everyN,
            startDate: start,
            index: index,
          );
          if (occ.isAfter(today)) break;
          if (end != null && occ.isAfter(end)) break;
          final key = occurrenceDateKey(occ);
          // last_occurrence 只是优化：它之前的期次不再重复扫描。
          if (covered.contains(key)) continue;
          if (last.isNotEmpty && key.compareTo(last) <= 0) continue;
          due.add(_DueOccurrence(key, occ, recurringBillUuid(rule.uuid, key)));
        }
        if (due.isEmpty) continue;

        // 一次性查出所有候选期次是否已存在（包含已软删除的账单）。
        final existingUuids = <String>{};
        final existingOccurrences = <String>{};
        for (var i = 0; i < due.length; i += 300) {
          final endIndex = i + 300 > due.length ? due.length : i + 300;
          final chunk = due.sublist(i, endIndex);
          final uuids = [for (final d in chunk) d.uuid];
          final keys = [for (final d in chunk) d.key];
          final rows = await (db.select(db.bills)
                ..where(
                  (b) =>
                      b.uuid.isIn(uuids) |
                      (b.recurringRuleId.equals(rule.id) &
                          b.recurringOccurrence.isIn(keys)),
                ))
              .get();
          for (final bill in rows) {
            existingUuids.add(bill.uuid);
            if (bill.recurringRuleId == rule.id &&
                bill.recurringOccurrence != null) {
              existingOccurrences.add(bill.recurringOccurrence!);
            }
          }
        }

        // 直连账本里可能只收到删除记录、没有内容，同样算「已删除」。
        existingUuids.addAll(await db.deletedInVersions('bills', [for (final d in due) d.uuid]));

        // 模板标签：tag_uuids 里记录的是标签 uuid，映射到本机 tag id。
        final templateTagUuids = <String>[];
        try {
          final decoded = jsonDecode(rule.tagUuids);
          if (decoded is List) {
            for (final item in decoded) {
              final value = item?.toString() ?? '';
              if (value.isNotEmpty) templateTagUuids.add(value);
            }
          }
        } catch (_) {
          // 模板标签损坏时按无标签生成，不影响账单本身。
        }
        final tagIdsByUuid = <String, int>{};
        if (templateTagUuids.isNotEmpty) {
          final tags = await (db.select(db.tags)
                ..where(
                  (t) =>
                      t.uuid.isIn(templateTagUuids) & t.deletedAt.isNull(),
                ))
              .get();
          for (final tag in tags) {
            tagIdsByUuid[tag.uuid] = tag.id;
          }
        }

        for (final item in due) {
          if (existingUuids.contains(item.uuid) ||
              existingOccurrences.contains(item.key)) {
            continue;
          }
          // 自动生成的数据，更新时间记那一期的日子：别的手机后来的删改一定比它新，
          // 这台晚打开也不会把删掉的账又推回去。
          final stamp = item.date.isBefore(timestamp) ? item.date : timestamp;
          // 分类已删就归为未分类；账户已删就只留名字。成员归属和标签照旧。
          final categoryId = rule.categoryId != null && activeCategoryIds.contains(rule.categoryId)
              ? rule.categoryId
              : null;
          final accountId = rule.accountId != null && activeAccountIds.contains(rule.accountId)
              ? rule.accountId
              : null;
          final billId = await db.into(db.bills).insert(
                BillsCompanion.insert(
                  uuid: item.uuid,
                  ledgerId: rule.ledgerId,
                  type: rule.type,
                  amount: rule.amount,
                  categoryId: Value(categoryId),
                  account: Value(rule.account),
                  accountId: Value(accountId),
                  occurredAt: item.date,
                  note: Value(rule.note),
                  merchant: Value(rule.merchant),
                  title: Value(rule.title),
                  memberId: Value(rule.memberId),
                  recurringRuleId: Value(rule.id),
                  recurringOccurrence: Value(item.key),
                  createdAt: timestamp,
                  updatedAt: stamp,
                  deviceId: Value(db.deviceId),
                ),
              );
          for (final tagUuid in templateTagUuids.toSet()) {
            final tagId = tagIdsByUuid[tagUuid];
            if (tagId == null) continue;
            await db.into(db.billTags).insert(
                  BillTagsCompanion.insert(
                    uuid: recurringBillTagUuid(item.uuid, tagUuid),
                    billId: billId,
                    tagId: tagId,
                    createdAt: timestamp,
                    updatedAt: stamp,
                    deviceId: Value(db.deviceId),
                  ),
                );
          }
          generatedIds.add(billId);
          existingUuids.add(item.uuid);
          existingOccurrences.add(item.key);
        }
      }
    });
    return RecurringGenerationResult(
      generatedCount: generatedIds.length,
      generatedBillIds: generatedIds,
    );
  }

  /// 旧版本给周期账单的标签关联用随机编号，两台手机各生成一次就有两份。
  /// 留哪一条只由内容决定，每台手机清理的结果才一样。
  Future<void> _removeDuplicateTags(DateTime now) => db.transaction(() async {
    final rows = await db.customSelect(
      'SELECT bt.id, bt.uuid, bt.updated_at, bt.bill_id, bt.tag_id, b.uuid AS bill_uuid, t.uuid AS tag_uuid '
      'FROM bill_tags bt JOIN bills b ON b.id = bt.bill_id JOIN tags t ON t.id = bt.tag_id '
      'WHERE bt.deleted_at IS NULL AND b.recurring_occurrence IS NOT NULL '
      'AND EXISTS (SELECT 1 FROM bill_tags o WHERE o.bill_id = bt.bill_id AND o.tag_id = bt.tag_id '
      'AND o.id <> bt.id AND o.deleted_at IS NULL) '
      'ORDER BY bt.bill_id, bt.tag_id, bt.uuid',
    ).get();
    final groups = <(int, int), List<QueryRow>>{};
    for (final r in rows) {
      groups.putIfAbsent((r.read<int>('bill_id'), r.read<int>('tag_id')), () => []).add(r);
    }
    for (final group in groups.values) {
      final fixed = recurringBillTagUuid(
        group.first.read<String>('bill_uuid'),
        group.first.read<String>('tag_uuid'),
      );
      final keep = group.firstWhere(
        (r) => r.read<String>('uuid') == fixed,
        orElse: () => group.first,
      );
      for (final r in group) {
        if (identical(r, keep)) continue;
        // 删除必须比原记录新：对方手机时间快时，按本机时间写会被服务器退回，
        // 下一轮又清理一次，同步就停不下来。
        final after = r.read<DateTime>('updated_at').add(const Duration(seconds: 1));
        final at = now.isAfter(after) ? now : after;
        await (db.update(db.billTags)..where((t) => t.id.equals(r.read<int>('id')))).write(
          BillTagsCompanion.custom(
            deletedAt: Variable(at),
            updatedAt: Variable(at),
            rev: db.billTags.rev + const Constant(1),
          ),
        );
      }
    }
  });
}
