import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../database/app_database.dart';
import '../database/tables.dart';
import '../recurring/recurring_schedule.dart';

/// 周期记账规则读写。规则表与账单表之间不做级联删除：
/// 删除规则时已经生成的账单保留，暂停规则只是停止生成。
class RecurringRepository {
  RecurringRepository(this.db);

  final AppDatabase db;
  static const _uuid = Uuid();

  Future<List<RecurringRule>> getRules() {
    final query = db.select(db.recurringRules)
      ..where((r) => r.deletedAt.isNull())
      ..orderBy([
        (r) => OrderingTerm.asc(r.createdAt),
        (r) => OrderingTerm.asc(r.id),
      ]);
    return query.get();
  }

  Stream<List<RecurringRule>> watchRules() {
    final query = db.select(db.recurringRules)
      ..where((r) => r.deletedAt.isNull())
      ..orderBy([
        (r) => OrderingTerm.asc(r.createdAt),
        (r) => OrderingTerm.asc(r.id),
      ]);
    return query.watch();
  }

  Future<RecurringRule?> getRule(int id) {
    return (db.select(db.recurringRules)
          ..where((r) => r.id.equals(id) & r.deletedAt.isNull()))
        .getSingleOrNull();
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

  Future<int?> _accountIdByName(int ledgerId, String name) async {
    final row = await (db.select(db.accounts)
          ..where(
            (a) =>
                a.ledgerId.equals(ledgerId) &
                a.name.equals(name.trim()) &
                a.deletedAt.isNull(),
          )
          ..limit(1))
        .getSingleOrNull();
    return row?.id;
  }

  Future<List<String>> _resolveTagUuids(List<int> tagIds) async {
    if (tagIds.isEmpty) return const [];
    final tags = await (db.select(db.tags)
          ..where((t) => t.id.isIn(tagIds.toList()) & t.deletedAt.isNull()))
        .get();
    return [for (final tag in tags) tag.uuid];
  }

  void _validate({
    required int everyN,
    required DateTime startDate,
    DateTime? endDate,
    required int amountCents,
  }) {
    if (everyN < 1) {
      throw ArgumentError.value(everyN, 'everyN', '间隔至少为 1');
    }
    if (amountCents <= 0) {
      throw ArgumentError.value(amountCents, 'amountCents', '金额必须大于 0');
    }
    if (endDate != null && dateOnly(endDate).isBefore(dateOnly(startDate))) {
      throw ArgumentError.value(endDate, 'endDate', '结束日期不能早于开始日期');
    }
  }

  Future<RecurringRule> createRule({
    required int ledgerId,
    required RecurringFrequency frequency,
    int everyN = 1,
    required DateTime startDate,
    DateTime? endDate,
    required BillType type,
    required int amountCents,
    int? categoryId,
    String account = '',
    int? accountId,
    String note = '',
    String merchant = '',
    String title = '',
    int? memberId,
    List<int> tagIds = const [],
    String? uuid,
  }) => db.transaction(() async {
    _validate(
      everyN: everyN,
      startDate: startDate,
      endDate: endDate,
      amountCents: amountCents,
    );
    final accountText = await _resolveAccountText(
      accountId: accountId,
      account: account,
    );
    final tagUuids = await _resolveTagUuids(tagIds);
    final now = DateTime.now();
    final id = await db.into(db.recurringRules).insert(
          RecurringRulesCompanion.insert(
            uuid: uuid ?? _uuid.v4(),
            ledgerId: ledgerId,
            enabled: const Value(true),
            frequency: frequency,
            everyN: Value(everyN),
            startDate: dateOnly(startDate),
            endDate: Value(endDate == null ? null : dateOnly(endDate)),
            type: type,
            amount: amountCents,
            categoryId: Value(categoryId),
            account: Value(accountText),
            accountId: Value(accountId),
            note: Value(note),
            merchant: Value(merchant),
            title: Value(title.trim()),
            memberId: Value(memberId),
            tagUuids: Value(jsonEncode(tagUuids)),
            createdAt: now,
            updatedAt: now,
            deviceId: Value(db.deviceId),
          ),
        );
    final rule = await getRule(id);
    if (rule == null) {
      throw StateError('创建周期规则失败');
    }
    return rule;
  });

  /// 编辑规则。[tagIds] 为空表示保持原有标签模板不变。
  Future<void> updateRule({
    required int id,
    bool? enabled,
    required RecurringFrequency frequency,
    required int everyN,
    required DateTime startDate,
    DateTime? endDate,
    required BillType type,
    required int amountCents,
    int? categoryId,
    required String account,
    int? accountId,
    required String note,
    required String merchant,
    String? title,
    int? memberId,
    List<int>? tagIds,
  }) => db.transaction(() async {
    _validate(
      everyN: everyN,
      startDate: startDate,
      endDate: endDate,
      amountCents: amountCents,
    );
    final current = await getRule(id);
    if (current == null) {
      throw StateError('周期规则不存在或已删除');
    }
    var resolvedAccountId = accountId;
    var accountText = account;
    if (resolvedAccountId == null) {
      if (accountText.trim().isEmpty) {
        // 账户留空 = 不指定账户（清空原来的账户）。
        resolvedAccountId = null;
      } else if (accountText.trim() != current.account.trim()) {
        resolvedAccountId = await _accountIdByName(current.ledgerId, accountText);
      } else {
        resolvedAccountId = current.accountId;
      }
    }
    accountText = await _resolveAccountText(
      accountId: resolvedAccountId,
      account: accountText,
    );
    final now = DateTime.now();
    final tagUuidsJson = tagIds == null
        ? current.tagUuids
        : jsonEncode(await _resolveTagUuids(tagIds));
    await (db.update(db.recurringRules)..where((r) => r.id.equals(id))).write(
      RecurringRulesCompanion(
        enabled: enabled == null ? const Value.absent() : Value(enabled),
        frequency: Value(frequency),
        everyN: Value(everyN),
        startDate: Value(dateOnly(startDate)),
        endDate: Value(endDate == null ? null : dateOnly(endDate)),
        type: Value(type),
        amount: Value(amountCents),
        categoryId: Value(categoryId),
        account: Value(accountText),
        accountId: Value(resolvedAccountId),
        note: Value(note),
        merchant: Value(merchant),
        title: Value(title == null ? current.title : title.trim()),
        memberId: Value(memberId),
        tagUuids: Value(tagUuidsJson),
        updatedAt: Value(now),
        rev: Value(current.rev + 1),
      ),
    );
  });

  Future<void> setRuleEnabled(int id, bool enabled) => db.transaction(() async {
    final current = await getRule(id);
    if (current == null) {
      throw StateError('周期规则不存在或已删除');
    }
    await (db.update(db.recurringRules)..where((r) => r.id.equals(id))).write(
      RecurringRulesCompanion(
        enabled: Value(enabled),
        updatedAt: Value(DateTime.now()),
        rev: Value(current.rev + 1),
      ),
    );
  });

  /// 删除规则（软删除）；已经生成的账单保留。
  Future<void> softDeleteRule(int id) => db.transaction(() async {
    final current = await getRule(id);
    if (current == null) return;
    final now = DateTime.now();
    await (db.update(db.recurringRules)..where((r) => r.id.equals(id))).write(
      RecurringRulesCompanion(
        deletedAt: Value(now),
        updatedAt: Value(now),
        rev: Value(current.rev + 1),
      ),
    );
  });
}
