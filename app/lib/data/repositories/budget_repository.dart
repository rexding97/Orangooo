import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../database/app_database.dart';
import '../database/tables.dart';
import 'models.dart';

/// 预算周期：月度 / 年度。
enum BudgetPeriod { monthly, yearly }

BudgetPeriod budgetPeriodFrom(String value) =>
    value == 'yearly' ? BudgetPeriod.yearly : BudgetPeriod.monthly;

/// 预算：总预算（categoryId 为空）或某个一级分类的预算，按月 / 按年重复。
/// 一段时间里花掉的预算（分，已扣退款和报销）；[categoryId] 为空算全部支出，一级分类连同下面的小分类。
/// 标了「不计入收支」的不占预算。
int budgetSpentCents(Iterable<BillListItem> bills, int? categoryId, List<Category> categories) {
  final ids = {
    ?categoryId,
    for (final c in categories)
      if (categoryId != null && c.parentId == categoryId) c.id,
  };
  return bills
      .where((it) => it.bill.type == BillType.expense && (categoryId == null || ids.contains(it.bill.categoryId)))
      .fold(0, (sum, it) => sum + it.countedCents);
}

class BudgetRepository {
  BudgetRepository(this.db);

  final AppDatabase db;
  static const _uuid = Uuid();

  Future<List<Budget>> getBudgets({bool includeArchived = false}) {
    final query = db.select(db.budgets)
      ..where((b) => b.deletedAt.isNull())
      ..orderBy([
        (b) => OrderingTerm.asc(b.sort),
        (b) => OrderingTerm.asc(b.id),
      ]);
    return query.get();
  }

  Stream<List<Budget>> watchBudgets() {
    final query = db.select(db.budgets)
      ..where((b) => b.deletedAt.isNull())
      ..orderBy([
        (b) => OrderingTerm.asc(b.sort),
        (b) => OrderingTerm.asc(b.id),
      ]);
    return query.watch();
  }

  Future<void> _ensureUnique({
    required int ledgerId,
    required int? categoryId,
    required BudgetPeriod period,
    int? excludeId,
  }) async {
    final rows = await (db.select(db.budgets)
          ..where((b) {
            Expression<bool> e = b.ledgerId.equals(ledgerId) &
                b.period.equals(period.name) &
                b.deletedAt.isNull();
            return categoryId == null
                ? e & b.categoryId.isNull()
                : e & b.categoryId.equals(categoryId);
          }))
        .get();
    if (rows.any((b) => b.id != excludeId)) {
      throw StateError(categoryId == null ? '这个周期已经设置过总预算了' : '这个分类已经设置过预算了');
    }
  }

  Future<int> createBudget({
    required int ledgerId,
    int? categoryId,
    required BudgetPeriod period,
    required int amountCents,
    String name = '',
    int colorSlot = 0,
  }) => db.transaction(() async {
    if (amountCents <= 0) {
      throw ArgumentError.value(amountCents, 'amountCents', '预算金额必须大于 0');
    }
    await _ensureUnique(
      ledgerId: ledgerId,
      categoryId: categoryId,
      period: period,
    );
    final maxSort = db.budgets.sort.max();
    final row = await (db.selectOnly(db.budgets)
          ..addColumns([maxSort])
          ..where(db.budgets.ledgerId.equals(ledgerId) & db.budgets.deletedAt.isNull()))
        .getSingleOrNull();
    final sort = (row?.read(maxSort) ?? -1) + 1;
    final now = DateTime.now();
    return db.into(db.budgets).insert(
          BudgetsCompanion.insert(
            uuid: _uuid.v4(),
            ledgerId: ledgerId,
            categoryId: Value(categoryId),
            period: Value(period.name),
            amount: amountCents,
            name: Value(name.trim()),
            colorSlot: Value(colorSlot),
            sort: Value(sort),
            createdAt: now,
            updatedAt: now,
            deviceId: Value(db.deviceId),
          ),
        );
  });

  Future<void> updateBudget({
    required int id,
    int? categoryId,
    required BudgetPeriod period,
    required int amountCents,
    String name = '',
  }) => db.transaction(() async {
    if (amountCents <= 0) {
      throw ArgumentError.value(amountCents, 'amountCents', '预算金额必须大于 0');
    }
    final current = await (db.select(db.budgets)
          ..where((b) => b.id.equals(id) & b.deletedAt.isNull()))
        .getSingleOrNull();
    if (current == null) throw StateError('预算不存在或已删除');
    await _ensureUnique(
      ledgerId: current.ledgerId,
      categoryId: categoryId,
      period: period,
      excludeId: id,
    );
    final now = DateTime.now();
    await (db.update(db.budgets)..where((b) => b.id.equals(id))).write(
      BudgetsCompanion(
        categoryId: Value(categoryId),
        period: Value(period.name),
        amount: Value(amountCents),
        name: Value(name.trim()),
        updatedAt: Value(now),
        rev: Value(current.rev + 1),
      ),
    );
  });

  Future<void> deleteBudget(int id) => db.transaction(() async {
    final current = await (db.select(db.budgets)
          ..where((b) => b.id.equals(id) & b.deletedAt.isNull()))
        .getSingleOrNull();
    if (current == null) return;
    final now = DateTime.now();
    await (db.update(db.budgets)..where((b) => b.id.equals(id))).write(
      BudgetsCompanion(
        deletedAt: Value(now),
        updatedAt: Value(now),
        rev: Value(current.rev + 1),
      ),
    );
  });
}
