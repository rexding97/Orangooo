import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../database/app_database.dart';
import '../database/tables.dart';

/// 资产账户读写。改名时按协议 3.7 同步更新关联账单和周期规则的 `account` 文本；
/// 有账单/规则引用的账户只能停用或先迁移，不能直接删除。
class AccountRepository {
  AccountRepository(this.db);

  final AppDatabase db;
  static const _uuid = Uuid();

  Future<List<Account>> getAccounts({bool includeArchived = true}) {
    final query = db.select(db.accounts)
      ..where((a) {
        Expression<bool> e = a.deletedAt.isNull();
        if (!includeArchived) e = e & a.archived.equals(false);
        return e;
      })
      ..orderBy([
        (a) => OrderingTerm.asc(a.sort),
        (a) => OrderingTerm.asc(a.id),
      ]);
    return query.get();
  }

  Stream<List<Account>> watchAccounts({bool includeArchived = true}) {
    final query = db.select(db.accounts)
      ..where((a) {
        Expression<bool> e = a.deletedAt.isNull();
        if (!includeArchived) e = e & a.archived.equals(false);
        return e;
      })
      ..orderBy([
        (a) => OrderingTerm.asc(a.sort),
        (a) => OrderingTerm.asc(a.id),
      ]);
    return query.watch();
  }

  Future<Account?> getAccount(int id) {
    return (db.select(db.accounts)
          ..where((a) => a.id.equals(id) & a.deletedAt.isNull()))
        .getSingleOrNull();
  }

  Future<void> _ensureNameAvailable({
    required int ledgerId,
    required String name,
    int? excludeId,
  }) async {
    final rows = await (db.select(db.accounts)
          ..where(
            (a) =>
                a.ledgerId.equals(ledgerId) &
                a.name.equals(name) &
                a.deletedAt.isNull(),
          ))
        .get();
    if (rows.any((a) => a.id != excludeId)) {
      throw StateError('已存在同名账户「$name」');
    }
  }

  Future<int> _nextSort(int ledgerId) async {
    final maxSort = db.accounts.sort.max();
    final row = await (db.selectOnly(db.accounts)
          ..addColumns([maxSort])
          ..where(db.accounts.ledgerId.equals(ledgerId) & db.accounts.deletedAt.isNull()))
        .getSingleOrNull();
    return (row?.read(maxSort) ?? -1) + 1;
  }

  Future<int> createAccount({
    required int ledgerId,
    required String name,
    AccountKind kind = AccountKind.other,
    String note = '',
    int? memberId,
    int initialBalanceCents = 0,
    int colorSlot = 0,
    int? sort,
  }) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(name, 'name', '账户名称不能为空');
    }
    await _ensureNameAvailable(ledgerId: ledgerId, name: trimmed);
    final resolvedSort = sort ?? await _nextSort(ledgerId);
    final now = DateTime.now();
    return db.into(db.accounts).insert(
          AccountsCompanion.insert(
            uuid: _uuid.v4(),
            ledgerId: ledgerId,
            name: trimmed,
            kind: Value(kind),
            note: Value(note.trim()),
            memberId: Value(memberId),
            initialBalance: Value(initialBalanceCents),
            colorSlot: Value(colorSlot),
            sort: Value(resolvedSort),
            archived: const Value(false),
            createdAt: now,
            updatedAt: now,
            deviceId: Value(db.deviceId),
          ),
        );
  }

  /// 编辑账户。改名会级联更新关联账单和周期规则里的 `account` 文本快照。
  Future<void> updateAccount({
    required int id,
    required String name,
    required AccountKind kind,
    String note = '',
    int? memberId,
    int initialBalanceCents = 0,
    int? colorSlot,
  }) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(name, 'name', '账户名称不能为空');
    }
    final current = await getAccount(id);
    if (current == null) throw StateError('账户不存在或已删除');
    if (trimmed != current.name) {
      await _ensureNameAvailable(
        ledgerId: current.ledgerId,
        name: trimmed,
        excludeId: id,
      );
    }
    final now = DateTime.now();
    await db.transaction(() async {
      await (db.update(db.accounts)..where((a) => a.id.equals(id))).write(
        AccountsCompanion(
          name: Value(trimmed),
          kind: Value(kind),
          note: Value(note.trim()),
          memberId: Value(memberId),
          initialBalance: Value(initialBalanceCents),
          colorSlot: colorSlot == null ? const Value.absent() : Value(colorSlot),
          updatedAt: Value(now),
          rev: Value(current.rev + 1),
        ),
      );
      if (trimmed == current.name) return;
      final oldName = current.name;
      final bills = await (db.select(db.bills)
            ..where(
              (b) =>
                  b.ledgerId.equals(current.ledgerId) &
                  b.deletedAt.isNull() &
                  (b.accountId.equals(id) |
                      (b.accountId.isNull() & b.account.equals(oldName))),
            ))
          .get();
      for (final bill in bills) {
        await (db.update(db.bills)..where((b) => b.id.equals(bill.id))).write(
          BillsCompanion(
            account: Value(trimmed),
            accountId: Value(id),
            updatedAt: Value(now),
            rev: Value(bill.rev + 1),
          ),
        );
      }
      final rules = await (db.select(db.recurringRules)
            ..where(
              (r) =>
                  r.ledgerId.equals(current.ledgerId) &
                  r.deletedAt.isNull() &
                  (r.accountId.equals(id) |
                      (r.accountId.isNull() & r.account.equals(oldName))),
            ))
          .get();
      for (final rule in rules) {
        await (db.update(db.recurringRules)..where((r) => r.id.equals(rule.id)))
            .write(
          RecurringRulesCompanion(
            account: Value(trimmed),
            accountId: Value(id),
            updatedAt: Value(now),
            rev: Value(rule.rev + 1),
          ),
        );
      }
    });
  }

  Future<void> setArchived(int id, bool archived) async {
    final current = await getAccount(id);
    if (current == null) throw StateError('账户不存在或已删除');
    if (current.archived == archived) return;
    await (db.update(db.accounts)..where((a) => a.id.equals(id))).write(
      AccountsCompanion(
        archived: Value(archived),
        updatedAt: Value(DateTime.now()),
        rev: Value(current.rev + 1),
      ),
    );
  }

  Future<int> countBillsUsingAccount(int id) async {
    final account = await getAccount(id);
    if (account == null) return 0;
    final rows = await (db.select(db.bills)
          ..where(
            (b) =>
                b.ledgerId.equals(account.ledgerId) &
                b.deletedAt.isNull() &
                (b.accountId.equals(id) |
                    (b.accountId.isNull() & b.account.equals(account.name))),
          ))
        .get();
    return rows.length;
  }

  Future<int> countRulesUsingAccount(int id) async {
    final account = await getAccount(id);
    if (account == null) return 0;
    final rows = await (db.select(db.recurringRules)
          ..where(
            (r) =>
                r.ledgerId.equals(account.ledgerId) &
                r.deletedAt.isNull() &
                (r.accountId.equals(id) |
                    (r.accountId.isNull() & r.account.equals(account.name))),
          ))
        .get();
    return rows.length;
  }

  /// 删除账户。有账单或周期规则引用时拒绝，请先迁移或改为停用。
  Future<void> deleteAccount(int id) async {
    final current = await getAccount(id);
    if (current == null) return;
    final billCount = await countBillsUsingAccount(id);
    final ruleCount = await countRulesUsingAccount(id);
    if (billCount > 0 || ruleCount > 0) {
      final parts = <String>[
        if (billCount > 0) '$billCount 笔账单',
        if (ruleCount > 0) '$ruleCount 条周期规则',
      ];
      throw StateError('仍有 ${parts.join('、')}使用该账户，请先迁移到其他账户或改为停用');
    }
    final now = DateTime.now();
    await (db.update(db.accounts)..where((a) => a.id.equals(id))).write(
      AccountsCompanion(
        deletedAt: Value(now),
        updatedAt: Value(now),
        rev: Value(current.rev + 1),
      ),
    );
  }

  /// 把 [fromId] 名下的账单和周期规则迁移到 [toId]，返回迁移的账单数。
  Future<int> migrateAccount({required int fromId, required int toId}) async {
    if (fromId == toId) throw ArgumentError('迁移目标不能是同一个账户');
    final from = await getAccount(fromId);
    if (from == null) throw StateError('原账户不存在或已删除');
    final to = await getAccount(toId);
    if (to == null) throw StateError('目标账户不存在或已删除');
    final now = DateTime.now();
    var movedBills = 0;
    await db.transaction(() async {
      final oldName = from.name;
      final bills = await (db.select(db.bills)
            ..where(
              (b) =>
                  b.ledgerId.equals(from.ledgerId) &
                  b.deletedAt.isNull() &
                  (b.accountId.equals(fromId) |
                      (b.accountId.isNull() & b.account.equals(oldName))),
            ))
          .get();
      for (final bill in bills) {
        await (db.update(db.bills)..where((b) => b.id.equals(bill.id))).write(
          BillsCompanion(
            accountId: Value(toId),
            account: Value(to.name),
            updatedAt: Value(now),
            rev: Value(bill.rev + 1),
          ),
        );
        movedBills++;
      }
      final rules = await (db.select(db.recurringRules)
            ..where(
              (r) =>
                  r.ledgerId.equals(from.ledgerId) &
                  r.deletedAt.isNull() &
                  (r.accountId.equals(fromId) |
                      (r.accountId.isNull() & r.account.equals(oldName))),
            ))
          .get();
      for (final rule in rules) {
        await (db.update(db.recurringRules)..where((r) => r.id.equals(rule.id)))
            .write(
          RecurringRulesCompanion(
            accountId: Value(toId),
            account: Value(to.name),
            updatedAt: Value(now),
            rev: Value(rule.rev + 1),
          ),
        );
      }
    });
    return movedBills;
  }

  /// 按用户拖拽后的顺序重写未停用账户的 `sort`。
  Future<void> reorderAccounts(List<int> orderedIds) async {
    final current = await getAccounts(includeArchived: false);
    final byId = {for (final a in current) a.id: a};
    if (orderedIds.length != current.length ||
        orderedIds.toSet().length != orderedIds.length ||
        !orderedIds.every(byId.containsKey)) {
      throw ArgumentError('orderedIds 必须恰好包含全部未停用的账户，且不能重复');
    }
    final now = DateTime.now();
    await db.transaction(() async {
      for (var i = 0; i < orderedIds.length; i++) {
        final account = byId[orderedIds[i]]!;
        await (db.update(db.accounts)..where((a) => a.id.equals(account.id))).write(
          AccountsCompanion(
            sort: Value(i),
            updatedAt: Value(now),
            rev: Value(account.rev + 1),
          ),
        );
      }
    });
  }
}
