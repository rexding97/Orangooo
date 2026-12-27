import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/budget_repository.dart';
import 'package:chengtuan_ledger/data/repositories/category_repository.dart';
import 'package:chengtuan_ledger/data/repositories/ledger_repository.dart';
import 'package:chengtuan_ledger/data/repositories/recurring_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';

void main() {
  late AppDatabase db;
  late int ledgerId;
  late CategoryRepository categories;
  late BillRepository bills;

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'test-device');
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    ledgerId = (await LedgerRepository(db).getDefaultLedger()).id;
    categories = CategoryRepository(db);
    bills = BillRepository(db);
  });

  tearDown(() async {
    await db.close();
  });

  Future<Category> cat(String name, {CategoryKind kind = CategoryKind.expense}) async {
    final all = await categories.getCategories(includeHidden: true, kind: kind);
    return all.firstWhere((c) => c.name == name);
  }

  group('分类与收支类型', () {
    test('预置分类按支出 / 收入分开，子分类继承上级类型', () async {
      final expenseTops = await categories.getTopCategories(kind: CategoryKind.expense);
      final incomeTops = await categories.getTopCategories(kind: CategoryKind.income);
      expect(
        expenseTops.map((c) => c.name),
        containsAll(['餐饮', '购物', '交通', '医疗', '其他']),
      );
      expect(expenseTops.map((c) => c.name), isNot(contains('工资')));
      expect(incomeTops.map((c) => c.name), ['工资', '理财', '退款', '人情', '其他']);

      final expenseAll = await categories.getCategories(kind: CategoryKind.expense);
      final incomeAll = await categories.getCategories(kind: CategoryKind.income);
      expect(expenseAll.any((c) => c.name == '工资'), isFalse);
      expect(incomeAll.any((c) => c.name == '餐饮'), isFalse);

      final salary = await cat('工资', kind: CategoryKind.income);
      final children = await categories.getChildCategories(salary.id);
      expect(children.map((c) => c.name), containsAll(['月薪', '奖金']));
      expect(children.every((c) => c.kind == CategoryKind.income), isTrue);

      final id = await categories.createCategory(
        ledgerId: ledgerId,
        name: '副业',
        kind: CategoryKind.income,
      );
      final created = await cat('副业', kind: CategoryKind.income);
      expect(created.id, id);
      final expenseAgain = await categories.getCategories(kind: CategoryKind.expense);
      expect(expenseAgain.any((c) => c.name == '副业'), isFalse);
    });

    test('同级重名与超过两级会被拒绝', () async {
      final dining = await cat('餐饮');
      await expectLater(
        categories.createCategory(
          ledgerId: ledgerId,
          name: '奶茶',
          parentId: dining.id,
        ),
        throwsA(isA<StateError>()),
      );
      final tea = await cat('奶茶');
      await expectLater(
        categories.createCategory(
          ledgerId: ledgerId,
          name: '三分糖',
          parentId: tea.id,
        ),
        throwsArgumentError,
      );
    });
  });

  group('二级分类上限', () {
    test('每个一级分类下最多 20 个二级分类，其他一级分类不受影响', () async {
      final transport = await cat('交通');
      for (var i = 1; i <= 20; i++) {
        await categories.createCategory(
          ledgerId: ledgerId,
          name: '通勤$i',
          parentId: transport.id,
        );
      }
      expect((await categories.getChildCategories(transport.id)).length, 20);

      await expectLater(
        categories.createCategory(
          ledgerId: ledgerId,
          name: '第21个',
          parentId: transport.id,
        ),
        throwsA(
          isA<StateError>().having((e) => e.message, 'message', contains('20')),
        ),
      );
      expect((await categories.getChildCategories(transport.id)).length, 20);

      final medical = await cat('医疗');
      final ok = await categories.createCategory(
        ledgerId: ledgerId,
        name: '挂号',
        parentId: medical.id,
      );
      expect(ok, greaterThan(0));
    });
  });

  group('删除分类与账单迁移', () {
    test('有账单时必须先迁移；迁移后账单保留、净额不变、分类被删除', () async {
      final coffee = await cat('咖啡');
      final tea = await cat('奶茶');
      final billId = await bills.createBill(
        ledgerId: ledgerId,
        type: BillType.expense,
        amountCents: 1800,
        categoryId: coffee.id,
        occurredAt: DateTime(2026, 12, 18, 14, 20),
        note: '拿铁',
      );
      expect(await categories.countBillsUsingCategory(coffee.id), 1);

      await expectLater(
        categories.softDeleteCategory(coffee.id),
        throwsA(isA<StateError>()),
      );

      // 不能迁移到另一收支类型的分类。
      final incomeTarget = await cat('工资', kind: CategoryKind.income);
      await expectLater(
        categories.deleteCategoryWithMigration(
          categoryId: coffee.id,
          targetCategoryId: incomeTarget.id,
        ),
        throwsArgumentError,
      );

      final moved = await categories.deleteCategoryWithMigration(
        categoryId: coffee.id,
        targetCategoryId: tea.id,
      );
      expect(moved, 1);

      final stored = await bills.getBill(billId);
      expect(stored, isNotNull);
      expect(stored!.categoryId, tea.id);
      expect(stored.amount, 1800);
      expect(stored.rev, 2);

      final visible = await categories.getCategories();
      expect(visible.any((c) => c.id == coffee.id), isFalse);
      final all = await categories.getCategories(includeHidden: true);
      expect(all.any((c) => c.id == coffee.id), isFalse);

      final detail = await bills.getBillDetail(billId);
      expect(detail!.category?.name, '奶茶');
      expect(detail.netAmountCents, 1800);
    });

    test('有二级分类的一级分类不能直接删除', () async {
      final dining = await cat('餐饮');
      final shopping = await cat('购物');
      await expectLater(
        categories.deleteCategoryWithMigration(
          categoryId: dining.id,
          targetCategoryId: shopping.id,
        ),
        throwsA(isA<StateError>()),
      );
      await expectLater(
        categories.softDeleteCategory(dining.id),
        throwsA(isA<StateError>()),
      );
      // 分类还在。
      expect((await categories.getCategories()).any((c) => c.id == dining.id), isTrue);
    });

    test('没有账单、没有子分类的分类可以直接删除', () async {
      final travel = await cat('旅行');
      await categories.softDeleteCategory(travel.id);
      expect((await categories.getCategories()).any((c) => c.id == travel.id), isFalse);
      final income = await categories.getTopCategories(kind: CategoryKind.income);
      expect(income.any((c) => c.id == travel.id), isFalse);
    });
  });

  group('重命名、隐藏与拖动排序', () {
    test('重命名与隐藏/显示', () async {
      final transport = await cat('交通');
      await categories.updateCategory(id: transport.id, name: '出行');
      await categories.updateCategory(id: transport.id, hidden: true);

      final visible = await categories.getCategories();
      expect(visible.any((c) => c.name == '出行'), isFalse);
      final all = await categories.getCategories(includeHidden: true);
      final hidden = all.firstWhere((c) => c.id == transport.id);
      expect(hidden.hidden, isTrue);
      expect(hidden.name, '出行');

      await categories.updateCategory(id: transport.id, hidden: false);
      expect((await categories.getCategories()).any((c) => c.id == transport.id), isTrue);
    });

    test('一级与二级分类的同级拖动排序会重写 sort', () async {
      final dining = await cat('餐饮');
      final kids = await categories.getChildCategories(dining.id);
      final reversed = kids.reversed.map((c) => c.id).toList();
      await categories.reorderSiblings(
        kind: CategoryKind.expense,
        parentId: dining.id,
        orderedIds: reversed,
      );
      final afterKids = await categories.getChildCategories(dining.id);
      expect(afterKids.map((c) => c.id), reversed);
      expect(afterKids.map((c) => c.sort), [0, 1, 2, 3, 4]);

      final transport = await cat('交通');
      final tops = await categories.getTopCategories(kind: CategoryKind.expense);
      final ids = tops.map((c) => c.id).toList();
      ids.remove(transport.id);
      ids.insert(0, transport.id);
      await categories.reorderSiblings(
        kind: CategoryKind.expense,
        orderedIds: ids,
      );
      final afterTops = await categories.getTopCategories(kind: CategoryKind.expense);
      expect(afterTops.first.id, transport.id);
      expect(afterTops.map((c) => c.sort), [for (var i = 0; i < afterTops.length; i++) i]);

      // 不完整的一级列表会被拒绝；不能把一级和二级混在一起排序。
      await expectLater(
        categories.reorderSiblings(
          kind: CategoryKind.expense,
          orderedIds: ids.take(3).toList(),
        ),
        throwsArgumentError,
      );
      await expectLater(
        categories.reorderSiblings(
          kind: CategoryKind.expense,
          orderedIds: [dining.id, ...kids.map((c) => c.id)],
        ),
        throwsArgumentError,
      );
    });
  });

  group('整棵删除与批量排序（分类设置点完成时用）', () {
    test('删除一级分类：连同二级分类一起删，账单和周期规则都迁到目标', () async {
      final dining = await cat('餐饮');
      final coffee = await cat('咖啡');
      final tea = await cat('奶茶');
      final clothes = await cat('衣服');
      final b1 = await bills.createBill(
        ledgerId: ledgerId,
        type: BillType.expense,
        amountCents: 1800,
        categoryId: coffee.id,
        occurredAt: DateTime(2026, 12, 18),
      );
      final b2 = await bills.createBill(
        ledgerId: ledgerId,
        type: BillType.expense,
        amountCents: 2600,
        categoryId: tea.id,
        occurredAt: DateTime(2026, 12, 17),
      );
      final rule = await RecurringRepository(db).createRule(
        ledgerId: ledgerId,
        frequency: RecurringFrequency.monthly,
        startDate: DateTime(2026, 12, 1),
        type: BillType.expense,
        amountCents: 3000,
        categoryId: dining.id,
      );
      expect(await categories.countBillsInTree(dining.id), 2);

      // 有账单不给目标、目标在树里、目标是收入分类，都会被拒绝。
      await expectLater(categories.deleteCategoryTree(categoryId: dining.id), throwsStateError);
      await expectLater(
        categories.deleteCategoryTree(categoryId: dining.id, targetCategoryId: coffee.id),
        throwsArgumentError,
      );
      final salary = await cat('工资', kind: CategoryKind.income);
      await expectLater(
        categories.deleteCategoryTree(categoryId: dining.id, targetCategoryId: salary.id),
        throwsArgumentError,
      );

      final moved = await categories.deleteCategoryTree(
        categoryId: dining.id,
        targetCategoryId: clothes.id,
      );
      expect(moved, 2);
      expect((await bills.getBill(b1))!.categoryId, clothes.id);
      expect((await bills.getBill(b2))!.categoryId, clothes.id);
      final storedRule = await RecurringRepository(db).getRule(rule.id);
      expect(storedRule!.categoryId, clothes.id);
      final all = await categories.getCategories(includeHidden: true);
      expect(all.any((c) => c.id == dining.id || c.parentId == dining.id), isFalse);
    });

    test('没有账单的分类可以不给目标直接删', () async {
      final medical = await cat('医疗');
      expect(await categories.deleteCategoryTree(categoryId: medical.id), 0);
      final all = await categories.getCategories(includeHidden: true);
      expect(all.any((c) => c.id == medical.id), isFalse);
    });

    test('迁移到同周期已有预算的目标：目标预算保留，旧预算停用并进同步队列', () async {
      final snackId = await categories.createCategory(ledgerId: ledgerId, name: '零食');
      final diningId = await categories.createCategory(ledgerId: ledgerId, name: '餐饮预算');
      final budgets = BudgetRepository(db);
      final snackBudget = await budgets.createBudget(
        ledgerId: ledgerId,
        categoryId: snackId,
        period: BudgetPeriod.monthly,
        amountCents: 5000,
      );
      final diningBudget = await budgets.createBudget(
        ledgerId: ledgerId,
        categoryId: diningId,
        period: BudgetPeriod.monthly,
        amountCents: 8000,
      );
      await db.customStatement('DELETE FROM sync_outbox');
      final forecast = await categories.budgetsToDisableOnDeleteTree(
        categoryId: snackId,
        targetCategoryId: diningId,
      );
      expect(forecast.map((b) => b.id), [snackBudget]);
      // 只读提示不改数据。
      expect((await budgets.getBudgets()).length, 2);

      await categories.deleteCategoryTree(
        categoryId: snackId,
        targetCategoryId: diningId,
      );
      final active = await budgets.getBudgets();
      expect(active.map((b) => b.id), [diningBudget]);
      expect(active.single.amount, 8000);
      expect(active.single.rev, 1);

      final stored = (await db.select(db.budgets).get()).firstWhere((b) => b.id == snackBudget);
      expect(stored.deletedAt, isNotNull);
      expect(stored.rev, 2);
      final outbox = await db.select(db.syncOutbox).get();
      expect(
        outbox.any((o) => o.tableKey == 'budgets' && o.rowUuid == stored.uuid),
        isTrue,
      );
    });

    test('只有年度冲突：年度旧预算停用，月度预算照常挪到目标', () async {
      final aId = await categories.createCategory(ledgerId: ledgerId, name: '零食A');
      final bId = await categories.createCategory(ledgerId: ledgerId, name: '餐饮B');
      final budgets = BudgetRepository(db);
      final aMonthly = await budgets.createBudget(
        ledgerId: ledgerId,
        categoryId: aId,
        period: BudgetPeriod.monthly,
        amountCents: 5000,
      );
      final aYearly = await budgets.createBudget(
        ledgerId: ledgerId,
        categoryId: aId,
        period: BudgetPeriod.yearly,
        amountCents: 50000,
      );
      final bYearly = await budgets.createBudget(
        ledgerId: ledgerId,
        categoryId: bId,
        period: BudgetPeriod.yearly,
        amountCents: 80000,
      );

      await categories.deleteCategoryTree(categoryId: aId, targetCategoryId: bId);
      final active = await budgets.getBudgets();
      expect(active.map((b) => b.id).toSet(), {aMonthly, bYearly});
      expect(active.firstWhere((b) => b.id == aMonthly).categoryId, bId);
      expect(active.firstWhere((b) => b.id == bYearly).amount, 80000);
      final storedYearly = (await db.select(db.budgets).get()).firstWhere((b) => b.id == aYearly);
      expect(storedYearly.deletedAt, isNotNull);
      expect(storedYearly.rev, 2);
    });

    test('目标是二级分类时旧预算停用', () async {
      final aId = await categories.createCategory(ledgerId: ledgerId, name: '零食C');
      final tea = await cat('奶茶');
      final budgets = BudgetRepository(db);
      final aBudget = await budgets.createBudget(
        ledgerId: ledgerId,
        categoryId: aId,
        period: BudgetPeriod.monthly,
        amountCents: 5000,
      );
      await categories.deleteCategoryTree(categoryId: aId, targetCategoryId: tea.id);
      expect(await budgets.getBudgets(), isEmpty);
      final stored = (await db.select(db.budgets).get()).firstWhere((b) => b.id == aBudget);
      expect(stored.deletedAt, isNotNull);
      expect(stored.rev, 2);
    });

    test('没有账单也不给目标时旧预算停用；软删分类和直接迁移同样处理', () async {
      final budgets = BudgetRepository(db);
      final aId = await categories.createCategory(ledgerId: ledgerId, name: '零食D');
      final aBudget = await budgets.createBudget(
        ledgerId: ledgerId,
        categoryId: aId,
        period: BudgetPeriod.monthly,
        amountCents: 5000,
      );
      await categories.deleteCategoryTree(categoryId: aId);
      expect(await budgets.getBudgets(), isEmpty);
      expect(
        (await db.select(db.budgets).get()).firstWhere((b) => b.id == aBudget).deletedAt,
        isNotNull,
      );

      final softId = await categories.createCategory(ledgerId: ledgerId, name: '零食E');
      final softBudget = await budgets.createBudget(
        ledgerId: ledgerId,
        categoryId: softId,
        period: BudgetPeriod.yearly,
        amountCents: 30000,
      );
      await categories.softDeleteCategory(softId);
      expect(await budgets.getBudgets(), isEmpty);
      expect(
        (await db.select(db.budgets).get()).firstWhere((b) => b.id == softBudget).deletedAt,
        isNotNull,
      );

      final moveId = await categories.createCategory(ledgerId: ledgerId, name: '零食F');
      final targetId = await categories.createCategory(ledgerId: ledgerId, name: '餐饮F');
      final moveBudget = await budgets.createBudget(
        ledgerId: ledgerId,
        categoryId: moveId,
        period: BudgetPeriod.monthly,
        amountCents: 5000,
      );
      await budgets.createBudget(
        ledgerId: ledgerId,
        categoryId: targetId,
        period: BudgetPeriod.monthly,
        amountCents: 8000,
      );
      await categories.deleteCategoryWithMigration(categoryId: moveId, targetCategoryId: targetId);
      expect((await budgets.getBudgets()).single.amount, 8000);
      expect(
        (await db.select(db.budgets).get()).firstWhere((b) => b.id == moveBudget).deletedAt,
        isNotNull,
      );
    });

    test('一次删两个分类迁到同一目标：先删的预算挪过去，后删的停用', () async {
      final aId = await categories.createCategory(ledgerId: ledgerId, name: '零食G');
      final bId = await categories.createCategory(ledgerId: ledgerId, name: '零食H');
      final cId = await categories.createCategory(ledgerId: ledgerId, name: '餐饮G');
      final budgets = BudgetRepository(db);
      final aBudget = await budgets.createBudget(
        ledgerId: ledgerId,
        categoryId: aId,
        period: BudgetPeriod.monthly,
        amountCents: 5000,
      );
      final bBudget = await budgets.createBudget(
        ledgerId: ledgerId,
        categoryId: bId,
        period: BudgetPeriod.monthly,
        amountCents: 6000,
      );
      await categories.deleteCategoryTree(categoryId: aId, targetCategoryId: cId);
      final afterA = await budgets.getBudgets();
      expect(afterA.map((b) => b.id).toSet(), {aBudget, bBudget});
      expect(afterA.firstWhere((b) => b.id == aBudget).categoryId, cId);

      await categories.deleteCategoryTree(categoryId: bId, targetCategoryId: cId);
      final afterB = await budgets.getBudgets();
      expect(afterB.single.id, aBudget);
      expect(afterB.single.amount, 5000);
      expect(
        (await db.select(db.budgets).get()).firstWhere((b) => b.id == bBudget).deletedAt,
        isNotNull,
      );
    });

    test('setSortOrder 只改顺序变了的分类', () async {
      final dining = await cat('餐饮');
      final kids = await categories.getChildCategories(dining.id);
      final ids = kids.map((c) => c.id).toList();
      final last = ids.removeLast();
      ids.insert(0, last);
      await categories.setSortOrder(ids);
      final after = await categories.getChildCategories(dining.id);
      expect(after.map((c) => c.id), ids);
      final revs = {for (final c in after) c.id: c.rev};
      // 没变的再写一次不会增加 rev。
      await categories.setSortOrder(ids);
      final again = await categories.getChildCategories(dining.id);
      expect({for (final c in again) c.id: c.rev}, revs);
    });
  });
}
