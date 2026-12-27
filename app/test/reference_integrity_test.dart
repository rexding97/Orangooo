import 'dart:convert';
import 'dart:io';

import 'package:chengtuan_ledger/ai/agent_actions.dart';
import 'package:chengtuan_ledger/ai/assistant_api.dart';
import 'package:chengtuan_ledger/ai/import/import_file.dart';
import 'package:chengtuan_ledger/ai/import/import_workspace.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/recurring/recurring_generator.dart';
import 'package:chengtuan_ledger/data/repositories/account_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/budget_repository.dart';
import 'package:chengtuan_ledger/data/repositories/category_repository.dart';
import 'package:chengtuan_ledger/data/repositories/recurring_repository.dart';
import 'package:chengtuan_ledger/data/repositories/tag_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/features/stats/stats_models.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

/// 删除、合并、迁移之后不留指向已删对象的引用；并发建同名只成一个。
void main() {
  late AppDatabase db;
  late int ledger;
  late BillRepository bills;
  late AccountRepository accounts;
  late CategoryRepository cats;
  late TagRepository tags;
  late BudgetRepository budgets;
  late RecurringRepository rules;
  final at = DateTime(2026, 1, 1);

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'reference-test');
    addTearDown(db.close);
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    ledger = (await db.select(db.ledgers).get()).single.id;
    bills = BillRepository(db);
    accounts = AccountRepository(db);
    cats = CategoryRepository(db);
    tags = TagRepository(db);
    budgets = BudgetRepository(db);
    rules = RecurringRepository(db);
  });

  Future<int> category(String name, {int? parent}) =>
      cats.createCategory(ledgerId: ledger, name: name, parentId: parent);
  Future<int> tag(String name) => tags.createTag(ledgerId: ledger, name: name);
  Future<int> account(String name) => accounts.createAccount(ledgerId: ledger, name: name);
  Future<int> member() async => (await db.select(db.members).get()).first.id;

  Future<void> removeMember(int id) =>
      (db.update(db.members)..where((m) => m.id.equals(id))).write(MembersCompanion(deletedAt: Value(at)));

  Future<int> bill({
    int? categoryId,
    int? accountId,
    String name = '',
    int? memberId,
    List<int> tagIds = const [],
  }) => bills.createBill(
    ledgerId: ledger,
    type: BillType.expense,
    amountCents: 1200,
    occurredAt: at,
    categoryId: categoryId,
    accountId: accountId,
    account: name,
    memberId: memberId,
    tagIds: tagIds,
  );

  Future<RecurringRule> rule({int? categoryId, List<int> tagIds = const []}) => rules.createRule(
    ledgerId: ledger,
    frequency: RecurringFrequency.daily,
    startDate: at,
    type: BillType.expense,
    amountCents: 100,
    categoryId: categoryId,
    tagIds: tagIds,
  );

  test('并发建同名账户、分类、标签只成一个；异父同名、删掉后重建照常', () async {
    Future<int> succeeded(Future<int> Function() create) async {
      Future<int> once() async {
        try {
          await create();
          return 1;
        } on StateError {
          return 0;
        }
      }

      final results = await Future.wait([once(), once()]);
      return results[0] + results[1];
    }

    expect(await succeeded(() => account('橙子的卡')), 1);
    expect(await succeeded(() => category('团子零食')), 1);
    expect(await succeeded(() => tag('露营')), 1);

    final a = await category('甲'), b = await category('乙');
    await category('同名', parent: a);
    final child = await category('同名', parent: b);
    await cats.softDeleteCategory(child);
    await category('同名', parent: b);
    final card = await account('旧卡');
    await accounts.deleteAccount(card);
    await account('旧卡');
  });

  test('恢复账单：什么都没删时字段原样，删掉的对象不挂回去', () async {
    final c = await category('零食'), a = await account('橙子的卡'), m = await member(), t = await tag('露营');
    final id = await bill(categoryId: c, accountId: a, memberId: m, tagIds: [t]);
    Future<List<Object?>> fields() async {
      final row = (await bills.getBill(id))!;
      return [row.categoryId, row.accountId, row.account, row.memberId, (await tags.getTagsForBill(id)).length];
    }

    await bills.softDeleteBill(id);
    expect(await bills.restoreBills([id]), 1);
    expect(await fields(), [c, a, '橙子的卡', m, 1]);

    await bills.softDeleteBill(id);
    await cats.softDeleteCategory(c);
    await accounts.deleteAccount(a);
    await tags.deleteTag(t);
    await removeMember(m);
    expect(await bills.restoreBills([id]), 1);
    // 成员归属留着，统计里和没删过的旧账一起算在「已删除」。
    expect(await fields(), [null, null, '橙子的卡', m, 0]);
  });

  test('助手撤销删除走同一条恢复路径', () async {
    final agent = AgentActionExecutor(db);
    final a = await account('团子的卡');
    final id = await bill(accountId: a);
    final result = await agent.execute(
      await agent.prepare(
        AgentAction(id: 'a', name: 'bill.delete', risk: agentActionRisk('bill.delete'), arguments: {
          'bill_ids': [id],
        }),
      ),
    );
    await accounts.deleteAccount(a);
    await agent.undo(jsonDecode(jsonEncode(result.undo)) as Map<String, dynamic>);
    final row = (await bills.getBill(id))!;
    expect([row.accountId, row.account], [null, '团子的卡']);
  });

  test('删分类：预算和周期规则跟到目标；同周期已有预算或是二级分类时旧预算停用', () async {
    Future<List<(int?, int)>> current() async => [for (final b in await budgets.getBudgets()) (b.categoryId, b.amount)];
    Future<int> budget(int id, int cents, [BudgetPeriod period = BudgetPeriod.monthly]) =>
        budgets.createBudget(ledgerId: ledger, categoryId: id, period: period, amountCents: cents);

    final from = await category('旧类'), to = await category('新类'), keep = await category('不动');
    await budget(from, 5000);
    final oldYearly = await budget(from, 60000, BudgetPeriod.yearly);
    await budget(to, 700000, BudgetPeriod.yearly);
    await budget(keep, 100);
    await rule(categoryId: from);
    await cats.deleteCategoryTree(categoryId: from, targetCategoryId: to);
    // 月预算挪过去；年预算目标已经有了，旧方停用，目标的不相加。
    expect(await current(), [(to, 5000), (to, 700000), (keep, 100)]);
    expect(
      (await db.select(db.budgets).get()).firstWhere((b) => b.id == oldYearly).deletedAt,
      isNotNull,
    );
    expect((await rules.getRules()).single.categoryId, to);

    final parent = await category('父'), child = await category('子', parent: parent);
    await cats.deleteCategoryTree(categoryId: keep, targetCategoryId: child);
    expect(await current(), isNot(contains((keep, 100))));

    final legacy = await category('旧接口'), dest = await category('接收');
    await budget(legacy, 900);
    final r = await rule(categoryId: legacy);
    await cats.deleteCategoryWithMigration(categoryId: legacy, targetCategoryId: dest);
    expect(await current(), contains((dest, 900)));
    expect((await rules.getRule(r.id))!.categoryId, dest);
    await cats.softDeleteCategory(dest);
    expect((await rules.getRule(r.id))!.categoryId, isNull);
    expect(await current(), isNot(contains((dest, 900))));
  });

  test('合并、删除标签时周期规则跟着换，不留重复', () async {
    final from = await tag('旧'), to = await tag('新'), other = await tag('别的');
    final child = await tags.createTag(ledgerId: ledger, name: '旧子', parentId: from);
    final r = await rule(tagIds: [from, child, to, other]);
    final untouched = await rule(tagIds: [other]);
    await tags.mergeTag(fromId: from, toId: to);
    Future<List<String>> names(int id) async {
      final uuids = (jsonDecode((await rules.getRule(id))!.tagUuids) as List).cast<String>();
      final byUuid = {for (final t in await db.select(db.tags).get()) t.uuid: t.name};
      return [for (final u in uuids) byUuid[u]!]..sort();
    }

    expect(await names(r.id), ['别的', '新']..sort());
    expect((await rules.getRule(untouched.id))!.rev, untouched.rev);
    await tags.deleteTag(to);
    expect(await names(r.id), ['别的']);
    await RecurringGenerator(db).generateDue(now: at);
    for (final row in await bills.getAllItems()) {
      expect(row.tags.map((t) => t.name), ['别的']);
    }
  });

  test('只记了名字且两端有空白的旧账：统计、删除保护、迁移口径一致', () async {
    final a = await account('交通卡'), b = await account('新卡');
    final id = await bill(name: ' 交通卡\n');
    await bill(name: '交通卡2');
    expect(await accounts.countBillsUsingAccount(a), 1);
    expect(await bills.getBillList(start: at, end: DateTime(2027), accountId: a), hasLength(1));
    await expectLater(accounts.deleteAccount(a), throwsStateError);
    expect(await accounts.migrateAccount(fromId: a, toId: b), 1);
    expect((await bills.getBill(id))!.accountId, b);
    await accounts.deleteAccount(a);
  });

  test('助手预览后要设的预算分类被删，执行时拒绝', () async {
    final agent = AgentActionExecutor(db);
    final c = await category('露营装备');
    final plan = await agent.prepare(
      AgentAction(id: 'b', name: 'budget.set', risk: agentActionRisk('budget.set'), arguments: {
        'category': '露营装备',
        'period': 'monthly',
        'amount_cents': 1000,
      }),
    );
    await cats.softDeleteCategory(c);
    await expectLater(agent.execute(plan), throwsA(isA<AgentActionException>()));
    expect(await budgets.getBudgets(), isEmpty);
  });

  test('导入预览后目标账户被删，整份不导入；账户还在时照常', () async {
    final dir = await Directory.systemTemp.createTemp('reference_import_');
    addTearDown(() => dir.delete(recursive: true));
    final csv = File('${dir.path}/账单.csv')..writeAsStringSync('时间,金额\n2026-01-01 10:00,12\n');
    final a = await account('橙子的卡');
    Future<ImportWorkspace> preview() async {
      final w = ImportWorkspace(
        id: 'f',
        file: await openImportFile(csv.path, name: '账单.csv'),
        db: db,
      );
      await w.run('''
draft.push({table: 0, row: 1, type: 'expense', amount: '12', time: '2026-01-01 10:00', account: '橙子的卡'});
''');
      expect(w.chosen.single.accountId, a);
      return w;
    }

    final stale = await preview();
    await accounts.deleteAccount(a);
    await expectLater(stale.commit(), throwsStateError);
    expect(await bills.getAllItems(), isEmpty);

    await (db.update(db.accounts)..where((x) => x.id.equals(a))).write(const AccountsCompanion(deletedAt: Value(null)));
    expect(await (await preview()).commit(), hasLength(1));
  });

  test('删掉的成员合成一行，分摊合计等于总额', () async {
    final m = await member();
    await bill(memberId: m);
    await bill();
    Future<StatsSnapshot> snapshot() async => computeStatsSnapshot(
      current: await bills.getAllItems(),
      previous: const [],
      period: StatsPeriod(StatsMode.month, at),
      categories: const [],
      members: await (db.select(db.members)..where((x) => x.deletedAt.isNull())).get(),
    );
    expect((await snapshot()).members.where((s) => s.removed), isEmpty);
    await removeMember(m);
    final after = await snapshot();
    expect(after.members.singleWhere((s) => s.removed).expenseCents, 1200);
    expect(after.members.fold<int>(0, (n, s) => n + s.expenseCents), after.summary.expenseNetCents);
  });
}
