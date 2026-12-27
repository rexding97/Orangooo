import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../core/icons/icon_catalog.dart';
import '../database/app_database.dart';
import '../database/tables.dart';

/// 每个一级分类下最多允许的二级分类数量。
const int maxChildCategories = 20;

/// 一批预算迁到 [target] 时的处理结果：挪到目标的 [moved] 和停用的 [disabled]。
class BudgetMovePlan {
  const BudgetMovePlan({required this.moved, required this.disabled});

  final List<Budget> moved;
  final List<Budget> disabled;
}

/// 判断 [fromBudgets] 迁到 [target] 时怎么处理，[_moveBudgets] 和确认提示共用这一份规则：
/// - [target] 为空或是二级分类：全部停用；
/// - 目标同一账本同一周期已有预算（包括同批里排在前面的预算刚挪过去的）：停用；
/// - 其余挪到目标。
BudgetMovePlan planBudgetMove({
  required List<Budget> fromBudgets,
  required List<Budget> targetBudgets,
  required Category? target,
}) {
  if (target == null || target.parentId != null) {
    return BudgetMovePlan(moved: const [], disabled: List<Budget>.from(fromBudgets));
  }
  final taken = {
    for (final b in targetBudgets) (b.ledgerId, b.period),
  };
  final moved = <Budget>[];
  final disabled = <Budget>[];
  for (final budget in fromBudgets) {
    final key = (budget.ledgerId, budget.period);
    if (taken.contains(key)) {
      disabled.add(budget);
    } else {
      moved.add(budget);
      taken.add(key);
    }
  }
  return BudgetMovePlan(moved: moved, disabled: disabled);
}

/// 分类（最多两级）。支出与收入分类通过 [CategoryKind] 分开管理。
class CategoryRepository {
  CategoryRepository(this.db);

  final AppDatabase db;
  static const _uuid = Uuid();

  Expression<bool> _filter(
    $CategoriesTable c, {
    bool includeHidden = false,
    CategoryKind? kind,
  }) {
    Expression<bool> expr = c.deletedAt.isNull();
    if (!includeHidden) expr = expr & c.hidden.equals(false);
    if (kind != null) expr = expr & c.kind.equalsValue(kind);
    return expr;
  }

  Future<List<Category>> getCategories({
    bool includeHidden = false,
    CategoryKind? kind,
  }) {
    final query = db.select(db.categories)
      ..where((c) => _filter(c, includeHidden: includeHidden, kind: kind))
      ..orderBy([
        (c) => OrderingTerm.asc(c.sort),
        (c) => OrderingTerm.asc(c.id),
      ]);
    return query.get();
  }

  Stream<List<Category>> watchCategories({
    bool includeHidden = false,
    CategoryKind? kind,
  }) {
    final query = db.select(db.categories)
      ..where((c) => _filter(c, includeHidden: includeHidden, kind: kind))
      ..orderBy([
        (c) => OrderingTerm.asc(c.sort),
        (c) => OrderingTerm.asc(c.id),
      ]);
    return query.watch();
  }

  Future<List<Category>> getTopCategories({CategoryKind? kind}) async {
    final all = await getCategories(kind: kind);
    return all.where((c) => c.parentId == null).toList();
  }

  Future<List<Category>> getChildCategories(int parentId) async {
    final all = await getCategories();
    return all.where((c) => c.parentId == parentId).toList();
  }

  Future<Category?> _getActive(int id) {
    return (db.select(db.categories)
          ..where((c) => c.id.equals(id) & c.deletedAt.isNull()))
        .getSingleOrNull();
  }

  Future<List<Category>> _activeChildren(int parentId) {
    return (db.select(db.categories)
          ..where((c) => c.parentId.equals(parentId) & c.deletedAt.isNull()))
        .get();
  }

  Future<int> _nextSort(int ledgerId, CategoryKind kind, int? parentId) async {
    final query = db.select(db.categories)
      ..where((c) {
        Expression<bool> e = c.ledgerId.equals(ledgerId) &
            c.kind.equalsValue(kind) &
            c.deletedAt.isNull();
        return parentId == null ? e & c.parentId.isNull() : e & c.parentId.equals(parentId);
      });
    final siblings = await query.get();
    var maxSort = -1;
    for (final c in siblings) {
      if (c.sort > maxSort) maxSort = c.sort;
    }
    return maxSort + 1;
  }

  Future<void> _ensureNameAvailable({
    required int ledgerId,
    required CategoryKind kind,
    required int? parentId,
    required String name,
    int? excludeId,
  }) async {
    final rows = await (db.select(db.categories)
          ..where((c) {
            Expression<bool> e = c.ledgerId.equals(ledgerId) &
                c.kind.equalsValue(kind) &
                c.name.equals(name) &
                c.deletedAt.isNull();
            return parentId == null
                ? e & c.parentId.isNull()
                : e & c.parentId.equals(parentId);
          }))
        .get();
    if (rows.any((c) => c.id != excludeId)) {
      throw StateError('同一级下已存在同名分类「$name」');
    }
  }

  Future<int> createCategory({
    required int ledgerId,
    required String name,
    int? parentId,
    CategoryKind kind = CategoryKind.expense,
    String iconType = 'builtin',
    String iconRef = 'other',
    int? colorSlot,
    int? sort,
  }) => db.transaction(() async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(name, 'name', '分类名不能为空');
    }
    var effectiveKind = kind;
    if (parentId != null) {
      final parent = await _getActive(parentId);
      if (parent == null) throw StateError('上级分类不存在');
      if (parent.parentId != null) throw ArgumentError('分类最多两级');
      effectiveKind = parent.kind;
      final children = await _activeChildren(parentId);
      if (children.length >= maxChildCategories) {
        throw StateError('每个一级分类下最多 $maxChildCategories 个二级分类');
      }
    }
    await _ensureNameAvailable(
      ledgerId: ledgerId,
      kind: effectiveKind,
      parentId: parentId,
      name: trimmed,
    );
    final resolvedIcon = resolveBuiltinIcon(iconRef);
    final now = DateTime.now();
    final resolvedSort = sort ?? await _nextSort(ledgerId, effectiveKind, parentId);
    return db.into(db.categories).insert(
          CategoriesCompanion.insert(
            uuid: _uuid.v4(),
            ledgerId: ledgerId,
            parentId: Value(parentId),
            kind: Value(effectiveKind),
            name: trimmed,
            iconType: Value(iconType),
            iconRef: Value(iconType == 'builtin' ? resolvedIcon.ref : iconRef),
            colorSlot: Value(colorSlot ?? resolvedIcon.colorSlot),
            sort: Value(resolvedSort),
            createdAt: now,
            updatedAt: now,
            deviceId: Value(db.deviceId),
          ),
        );
  });

  Future<void> updateCategory({
    required int id,
    String? name,
    String? iconType,
    String? iconRef,
    int? colorSlot,
    int? sort,
    bool? hidden,
  }) => db.transaction(() async {
    final current = await _getActive(id);
    if (current == null) {
      throw StateError('分类不存在或已删除');
    }
    String? trimmedName;
    if (name != null) {
      trimmedName = name.trim();
      if (trimmedName.isEmpty) {
        throw ArgumentError.value(name, 'name', '分类名不能为空');
      }
      await _ensureNameAvailable(
        ledgerId: current.ledgerId,
        kind: current.kind,
        parentId: current.parentId,
        name: trimmedName,
        excludeId: current.id,
      );
    }
    final nextType = iconType ?? current.iconType;
    final nextRefRaw = iconRef ?? current.iconRef;
    final nextRef = nextType == 'builtin'
        ? resolveBuiltinIcon(nextRefRaw).ref
        : nextRefRaw;
    final now = DateTime.now();
    await (db.update(db.categories)..where((c) => c.id.equals(id))).write(
      CategoriesCompanion(
        name: trimmedName == null ? const Value.absent() : Value(trimmedName),
        iconType: Value(nextType),
        iconRef: Value(nextRef),
        colorSlot: colorSlot == null ? const Value.absent() : Value(colorSlot),
        sort: sort == null ? const Value.absent() : Value(sort),
        hidden: hidden == null ? const Value.absent() : Value(hidden),
        updatedAt: Value(now),
        rev: Value(current.rev + 1),
      ),
    );
  });

  /// 移动分类：二级分类可以移到其他一级下或升为一级，没有子分类的一级分类
  /// 也可以挂到其他一级下。同一级下不能重名，移到新位置后排到最后。
  Future<void> moveCategory({required int id, required int? parentId}) => db.transaction(() async {
    final current = await _getActive(id);
    if (current == null) throw StateError('分类不存在或已删除');
    if (current.parentId == parentId) return;
    if (parentId != null) {
      if (parentId == id) throw ArgumentError('不能把分类挂到自己下面');
      final children = await _activeChildren(id);
      if (children.isNotEmpty) {
        throw StateError('这个分类下面还有二级分类，不能再移到其他分类下');
      }
      final parent = await _getActive(parentId);
      if (parent == null) throw StateError('目标上级分类不存在');
      if (parent.parentId != null) throw ArgumentError('分类最多两级');
      if (parent.kind != current.kind || parent.ledgerId != current.ledgerId) {
        throw ArgumentError('只能移到同一收支类型的分类下');
      }
      final siblings = await _activeChildren(parentId);
      if (siblings.length >= maxChildCategories) {
        throw StateError('每个一级分类下最多 $maxChildCategories 个二级分类');
      }
    }
    await _ensureNameAvailable(
      ledgerId: current.ledgerId,
      kind: current.kind,
      parentId: parentId,
      name: current.name,
      excludeId: id,
    );
    final now = DateTime.now();
    final sort = await _nextSort(current.ledgerId, current.kind, parentId);
    await (db.update(db.categories)..where((c) => c.id.equals(id))).write(
      CategoriesCompanion(
        parentId: Value(parentId),
        sort: Value(sort),
        updatedAt: Value(now),
        rev: Value(current.rev + 1),
      ),
    );
  });

  /// 按用户拖拽后的完整顺序重写同一级分类的 `sort`。
  /// [orderedIds] 必须恰好包含同一级（同 kind、同 parentId）的全部未删除分类。
  Future<void> reorderSiblings({
    required CategoryKind kind,
    int? parentId,
    required List<int> orderedIds,
  }) => db.transaction(() async {
    final query = db.select(db.categories)
      ..where((c) {
        Expression<bool> e = c.deletedAt.isNull() & c.kind.equalsValue(kind);
        return parentId == null
            ? e & c.parentId.isNull()
            : e & c.parentId.equals(parentId);
      });
    final current = await query.get();
    final byId = {for (final c in current) c.id: c};
    if (orderedIds.length != current.length ||
        orderedIds.toSet().length != orderedIds.length ||
        !orderedIds.every(byId.containsKey)) {
      throw ArgumentError('orderedIds 必须恰好包含当前同一级的全部未删除分类，且不能重复');
    }
    final now = DateTime.now();
    for (var i = 0; i < orderedIds.length; i++) {
      final c = byId[orderedIds[i]]!;
      await (db.update(db.categories)..where((t) => t.id.equals(c.id)))
          .write(
        CategoriesCompanion(
          sort: Value(i),
          updatedAt: Value(now),
          rev: Value(c.rev + 1),
        ),
      );
    }
  });

  Future<int> countBillsUsingCategory(int categoryId) async {
    final rows = await (db.select(db.bills)
          ..where(
            (b) => b.categoryId.equals(categoryId) & b.deletedAt.isNull(),
          ))
        .get();
    return rows.length;
  }

  /// 删除没有子分类、没有账单引用的分类。有账单时请用
  /// [deleteCategoryWithMigration] 先迁移账单。
  Future<void> softDeleteCategory(int id) => db.transaction(() async {
    final current = await _getActive(id);
    if (current == null) return;
    final children = await _activeChildren(id);
    if (children.isNotEmpty) {
      throw StateError('请先删除或迁移子分类');
    }
    final billCount = await countBillsUsingCategory(id);
    if (billCount > 0) {
      throw StateError('仍有 $billCount 笔账单使用该分类，请先迁移账单');
    }
    final now = DateTime.now();
    // 周期规则和 [deleteCategoryTree] 一样处理：没有迁移目标就改成未分类。
    await _moveRules([id], null, now);
    await _moveBudgets([id], null, now);
    await (db.update(db.categories)..where((c) => c.id.equals(id))).write(
      CategoriesCompanion(
        deletedAt: Value(now),
        updatedAt: Value(now),
        rev: Value(current.rev + 1),
      ),
    );
  });

  /// 删除分类并把它的账单全部迁移到 [targetCategoryId]（须为同一收支类型）。
  /// 返回迁移的账单数量。分类下还有子分类时拒绝删除。
  Future<int> deleteCategoryWithMigration({
    required int categoryId,
    required int targetCategoryId,
  }) => db.transaction(() async {
    if (categoryId == targetCategoryId) {
      throw ArgumentError('迁移目标不能是要删除的分类');
    }
    final category = await _getActive(categoryId);
    if (category == null) throw StateError('分类不存在或已删除');
    final children = await _activeChildren(categoryId);
    if (children.isNotEmpty) {
      throw StateError('请先删除或迁移它的二级分类');
    }
    final target = await _getActive(targetCategoryId);
    if (target == null) throw StateError('迁移目标分类不存在或已删除');
    if (target.kind != category.kind) {
      throw ArgumentError('只能迁移到同一收支类型的分类');
    }
    final bills = await (db.select(db.bills)
          ..where(
            (b) => b.categoryId.equals(categoryId) & b.deletedAt.isNull(),
          ))
        .get();
    final now = DateTime.now();
    for (final bill in bills) {
      await (db.update(db.bills)..where((b) => b.id.equals(bill.id)))
          .write(
        BillsCompanion(
          categoryId: Value(targetCategoryId),
          updatedAt: Value(now),
          rev: Value(bill.rev + 1),
        ),
      );
    }
    await _moveRules([categoryId], targetCategoryId, now);
    await _moveBudgets([categoryId], target, now);
    await (db.update(db.categories)..where((c) => c.id.equals(categoryId)))
        .write(
      CategoriesCompanion(
        deletedAt: Value(now),
        updatedAt: Value(now),
        rev: Value(category.rev + 1),
      ),
    );
    return bills.length;
  });

  /// 分类和它的二级分类下一共有多少笔账单。
  Future<int> countBillsInTree(int categoryId) async {
    final ids = [categoryId, for (final c in await _activeChildren(categoryId)) c.id];
    final rows = await (db.select(db.bills)
          ..where((b) => b.categoryId.isIn(ids) & b.deletedAt.isNull()))
        .get();
    return rows.length;
  }

  /// 删除分类（一级分类连同它的二级分类一起删）。
  /// 下面有账单或周期规则时，全部迁到 [targetCategoryId]（必须同一收支类型、不在被删的这棵树里），预算见 [_moveBudgets]；
  /// 没有账单时可以不给目标，这时旧预算也停用。返回迁移的账单数。
  Future<int> deleteCategoryTree({
    required int categoryId,
    int? targetCategoryId,
  }) => db.transaction(() async {
    final category = await _getActive(categoryId);
    if (category == null) throw StateError('分类不存在或已删除');
    final children = await _activeChildren(categoryId);
    final treeIds = [categoryId, for (final c in children) c.id];
    Category? target;
    if (targetCategoryId != null) {
      if (treeIds.contains(targetCategoryId)) {
        throw ArgumentError('迁移目标不能是要删除的分类');
      }
      target = await _getActive(targetCategoryId);
      if (target == null) throw StateError('迁移目标分类不存在或已删除');
      if (target.kind != category.kind) {
        throw ArgumentError('只能迁移到同一收支类型的分类');
      }
    }
    final now = DateTime.now();
    final bills = await (db.select(db.bills)
          ..where((b) => b.categoryId.isIn(treeIds) & b.deletedAt.isNull()))
        .get();
    if (bills.isNotEmpty && targetCategoryId == null) {
      throw StateError('还有 ${bills.length} 笔账单在这个分类下，请选择要迁移到的分类');
    }
    for (final bill in bills) {
      await (db.update(db.bills)..where((b) => b.id.equals(bill.id))).write(
        BillsCompanion(
          categoryId: Value(targetCategoryId),
          updatedAt: Value(now),
          rev: Value(bill.rev + 1),
        ),
      );
    }
    await _moveRules(treeIds, targetCategoryId, now);
    await _moveBudgets(treeIds, target, now);
    for (final c in [...children, category]) {
      await (db.update(db.categories)..where((t) => t.id.equals(c.id))).write(
        CategoriesCompanion(
          deletedAt: Value(now),
          updatedAt: Value(now),
          rev: Value(c.rev + 1),
        ),
      );
    }
    return bills.length;
  });

  /// 把指向 [fromIds] 的周期规则改到 [toId]（null 为未分类）。
  Future<void> _moveRules(List<int> fromIds, int? toId, DateTime now) async {
    final rules = await (db.select(db.recurringRules)
          ..where((r) => r.categoryId.isIn(fromIds) & r.deletedAt.isNull()))
        .get();
    for (final rule in rules) {
      await (db.update(db.recurringRules)..where((r) => r.id.equals(rule.id))).write(
        RecurringRulesCompanion(
          categoryId: Value(toId),
          updatedAt: Value(now),
          rev: Value(rule.rev + 1),
        ),
      );
    }
  }

  /// 删除 [categoryId] 这棵树、把账单迁到 [targetCategoryId] 时，哪些有效预算会停用。
  /// 只读；判断和 [_moveBudgets] 一样走 [planBudgetMove]，不实际改数据。
  Future<List<Budget>> budgetsToDisableOnDeleteTree({
    required int categoryId,
    int? targetCategoryId,
  }) async {
    final category = await _getActive(categoryId);
    if (category == null) return const [];
    final children = await _activeChildren(categoryId);
    final treeIds = [categoryId, for (final c in children) c.id];
    final rows = await _activeBudgetsIn(treeIds);
    if (rows.isEmpty) return const [];
    final target = targetCategoryId == null ? null : await _getActive(targetCategoryId);
    final targetRows = target == null || target.parentId != null
        ? const <Budget>[]
        : await _activeBudgetsIn([target.id]);
    return planBudgetMove(
      fromBudgets: rows,
      targetBudgets: targetRows,
      target: target,
    ).disabled;
  }

  Future<List<Budget>> _activeBudgetsIn(List<int> categoryIds) {
    if (categoryIds.isEmpty) return Future.value(const []);
    return (db.select(db.budgets)
          ..where((b) => b.categoryId.isIn(categoryIds) & b.deletedAt.isNull())
          ..orderBy([(b) => OrderingTerm.asc(b.id)]))
        .get();
  }

  /// 被删分类的预算跟着账单挪到 [target]，见 [planBudgetMove]。
  /// 目标为空、目标同一周期已有预算时旧预算停用（软删除，和 BudgetRepository.deleteBudget 一致，会进同步队列）。
  Future<void> _moveBudgets(List<int> fromIds, Category? target, DateTime now) async {
    final rows = await _activeBudgetsIn(fromIds);
    if (rows.isEmpty) return;
    final targetRows = target == null || target.parentId != null
        ? const <Budget>[]
        : await _activeBudgetsIn([target.id]);
    final plan = planBudgetMove(
      fromBudgets: rows,
      targetBudgets: targetRows,
      target: target,
    );
    for (final budget in plan.moved) {
      await (db.update(db.budgets)..where((b) => b.id.equals(budget.id))).write(
        BudgetsCompanion(
          categoryId: Value(target!.id),
          updatedAt: Value(now),
          rev: Value(budget.rev + 1),
        ),
      );
    }
    for (final budget in plan.disabled) {
      await (db.update(db.budgets)..where((b) => b.id.equals(budget.id))).write(
        BudgetsCompanion(
          deletedAt: Value(now),
          updatedAt: Value(now),
          rev: Value(budget.rev + 1),
        ),
      );
    }
  }

  /// 按给定顺序写排序号（只改有变化的）；不要求包含全部同级分类。
  Future<void> setSortOrder(List<int> orderedIds) async {
    final now = DateTime.now();
    await db.transaction(() async {
      for (var i = 0; i < orderedIds.length; i++) {
        final c = await _getActive(orderedIds[i]);
        if (c == null || c.sort == i) continue;
        await (db.update(db.categories)..where((t) => t.id.equals(c.id))).write(
          CategoriesCompanion(
            sort: Value(i),
            updatedAt: Value(now),
            rev: Value(c.rev + 1),
          ),
        );
      }
    });
  }
}
