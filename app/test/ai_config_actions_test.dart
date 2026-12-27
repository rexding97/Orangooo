import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:chengtuan_ledger/ai/agent_actions.dart';
import 'package:chengtuan_ledger/ai/assistant_api.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/repositories/account_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/budget_repository.dart';
import 'package:chengtuan_ledger/data/repositories/category_repository.dart';
import 'package:chengtuan_ledger/data/repositories/item_repository.dart';
import 'package:chengtuan_ledger/data/repositories/recurring_repository.dart';
import 'package:chengtuan_ledger/data/repositories/savings_repository.dart';
import 'package:chengtuan_ledger/data/repositories/tag_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';

typedef _Setup = ({
  AppDatabase db,
  int ledgerId,
  Category dining,
  Category milkTea,
  Category meal,
  Category shopping,
  Category entertainment,
  Category medical,
  Account wechat,
  Account alipay,
  Account bank,
});

Future<_Setup> _setup() async {
  final db = AppDatabase(NativeDatabase.memory(), deviceId: 'device-config');
  await seedIfNeeded(db, now: DateTime(2026, 12, 1));
  final ledger = (await db.select(db.ledgers).get()).first;
  final cats = await db.select(db.categories).get();
  Category top(String name, {CategoryKind kind = CategoryKind.expense}) =>
      cats.firstWhere((c) => c.parentId == null && c.kind == kind && c.name == name);
  Category child(String name, Category parent) =>
      cats.firstWhere((c) => c.parentId == parent.id && c.name == name);
  final accounts = await db.select(db.accounts).get();
  Account account(String name) => accounts.firstWhere((a) => a.name == name);
  final dining = top('餐饮');
  return (
    db: db,
    ledgerId: ledger.id,
    dining: dining,
    milkTea: child('奶茶', dining),
    meal: child('正餐', dining),
    shopping: top('购物'),
    entertainment: top('娱乐'),
    medical: top('医疗'),
    wechat: account('微信支付'),
    alipay: account('支付宝'),
    bank: account('银行卡'),
  );
}

AgentAction _action(String name, Map<String, dynamic> args) => AgentAction(
      id: 'act_${DateTime.now().microsecondsSinceEpoch}',
      name: name,
      risk: agentActionRisk(name),
      arguments: args,
    );

Future<int> _createBill(
  AppDatabase db, {
  required int ledgerId,
  int? categoryId,
  int? accountId,
  String account = '',
  List<int> tagIds = const [],
  int amountCents = 2500,
  int? recurringRuleId,
}) {
  return BillRepository(db).createBill(
    ledgerId: ledgerId,
    type: BillType.expense,
    amountCents: amountCents,
    categoryId: categoryId,
    accountId: accountId,
    account: account,
    occurredAt: DateTime(2026, 12, 18, 12),
    title: '测试',
    tagIds: tagIds,
    recurringRuleId: recurringRuleId,
  );
}

Future<Map<String, List<String>>> _snapshot(AppDatabase db) async {
  final out = <String, List<String>>{};
  for (final table in const [
    'categories',
    'tags',
    'accounts',
    'bills',
    'bill_tags',
    'recurring_rules',
    'budgets',
    'savings_goals',
    'savings_entries',
    'item_types',
    'items',
    'item_logs',
  ]) {
    final rows = await db.customSelect('SELECT * FROM $table ORDER BY id').get();
    out[table] = [
      for (final row in rows)
        jsonEncode({for (final e in row.data.entries) e.key: '${e.value}'}),
    ];
  }
  return out;
}

Future<Category> _categoryByName(
  AppDatabase db,
  String name, {
  int? parentId,
  CategoryKind kind = CategoryKind.expense,
  bool expectParentNull = false,
}) async {
  final all = await CategoryRepository(db).getCategories(includeHidden: true, kind: kind);
  return all.firstWhere((c) =>
      c.name == name &&
      (expectParentNull ? c.parentId == null : (parentId == null || c.parentId == parentId)));
}


Future<List<BillTag>> _activeTagLinks(AppDatabase db) async {
  final links = await db.select(db.billTags).get();
  return [for (final l in links) if (l.deletedAt == null) l];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('config.get 返回分类、标签、账户和各自的账单数', () async {
    final s = await _setup();
    addTearDown(s.db.close);
    final tagRepo = TagRepository(s.db);
    final tagTop = await tagRepo.createTag(ledgerId: s.ledgerId, name: '饮食');
    final tagChild = await tagRepo.createTag(ledgerId: s.ledgerId, name: '奶茶', parentId: tagTop);
    final tagOther = await tagRepo.createTag(ledgerId: s.ledgerId, name: '日常');

    await _createBill(s.db, ledgerId: s.ledgerId, categoryId: s.milkTea.id, accountId: s.wechat.id, tagIds: [tagTop, tagChild]);
    await _createBill(s.db, ledgerId: s.ledgerId, categoryId: s.milkTea.id, accountId: s.wechat.id, tagIds: [tagChild]);
    await _createBill(s.db, ledgerId: s.ledgerId, categoryId: s.meal.id, accountId: s.alipay.id, tagIds: [tagOther]);
    // 老数据：只留账户文本，没有 accountId。
    await _createBill(s.db, ledgerId: s.ledgerId, categoryId: s.dining.id, account: s.bank.name);
    await CategoryRepository(s.db).updateCategory(id: s.medical.id, hidden: true);
    await AccountRepository(s.db).setArchived(
      (await s.db.select(s.db.accounts).get()).firstWhere((a) => a.name == '现金').id,
      true,
    );

    final executor = AgentActionExecutor(s.db);
    final obs = await executor.runRead(_action('config.get', {}));
    final activeCats = (await s.db.select(s.db.categories).get()).where((c) => c.deletedAt == null);
    expect(obs.action, 'config.get');
    expect(obs.summary, '分类 ${activeCats.length} 个、标签 3 个、账户 4 个');

    final expense = (obs.data['expense_categories'] as List).cast<Map<String, dynamic>>();
    expect(expense.first['name'], '餐饮');
    final dining = expense.firstWhere((c) => c['name'] == '餐饮');
    expect(dining['bills'], 1, reason: '一级分类只算自己的账单，不算子分类');
    final kids = (dining['children'] as List).cast<Map<String, dynamic>>();
    final milk = kids.firstWhere((c) => c['name'] == '奶茶');
    expect(milk['bills'], 2);
    expect(milk.containsKey('hidden'), isFalse);
    final medical = expense.firstWhere((c) => c['name'] == '医疗');
    expect(medical['hidden'], isTrue);
    expect(medical['bills'], 0);

    final income = (obs.data['income_categories'] as List).cast<Map<String, dynamic>>();
    expect(income.map((c) => c['name']), contains('工资'));
    expect(income.any((c) => c['name'] == '餐饮'), isFalse);

    final tags = (obs.data['tags'] as List).cast<Map<String, dynamic>>();
    final diet = tags.firstWhere((t) => t['name'] == '饮食');
    expect(diet['bills'], 1);
    final dietKids = (diet['children'] as List).cast<Map<String, dynamic>>();
    expect(dietKids.single['name'], '奶茶');
    expect(dietKids.single['bills'], 2);
    final daily = tags.firstWhere((t) => t['name'] == '日常');
    expect(daily['bills'], 1);
    expect((daily['children'] as List), isEmpty);

    final accounts = (obs.data['accounts'] as List).cast<Map<String, dynamic>>();
    final wechat = accounts.firstWhere((a) => a['name'] == '微信支付');
    expect(wechat['kind'], 'wechat');
    expect(wechat['bills'], 2);
    expect(wechat.containsKey('archived'), isFalse);
    expect(accounts.firstWhere((a) => a['name'] == '支付宝')['bills'], 1);
    expect(accounts.firstWhere((a) => a['name'] == '银行卡')['bills'], 1);
    final cash = accounts.firstWhere((a) => a['name'] == '现金');
    expect(cash['archived'], isTrue);
    expect(cash['bills'], 0);
  });

  test('config.update 混合改动：预演不改库，执行后生效，撤销后还原', () async {
    final s = await _setup();
    addTearDown(s.db.close);
    final tagRepo = TagRepository(s.db);
    final tagTop = await tagRepo.createTag(ledgerId: s.ledgerId, name: '饮食');
    await tagRepo.createTag(ledgerId: s.ledgerId, name: '奶茶', parentId: tagTop);

    final changes = [
      {'do': 'category.add', 'kind': 'expense', 'name': '咖啡饮品'},
      {'do': 'category.add', 'kind': 'expense', 'name': '拿铁', 'parent': '咖啡饮品'},
      {'do': 'category.add', 'kind': 'expense', 'name': '夜宵', 'parent': '餐饮'},
      {'do': 'category.rename', 'kind': 'expense', 'category': '餐饮/奶茶', 'name': '饮品'},
      {'do': 'category.move', 'kind': 'expense', 'category': '购物/美妆', 'parent': '娱乐'},
      {'do': 'category.hide', 'kind': 'expense', 'category': '医疗', 'hidden': true},
      {'do': 'tag.add', 'name': '饮品标签'},
      {'do': 'tag.add', 'name': '咖啡标签', 'parent': '饮品标签'},
      {'do': 'tag.rename', 'tag': '饮食/奶茶', 'name': '奶茶饮品'},
      {'do': 'tag.move', 'tag': '饮食/奶茶饮品', 'parent': ''},
      {'do': 'account.add', 'name': '招行卡', 'kind': 'debit'},
      {
        'do': 'account.update',
        'account': '支付宝',
        'name': '支付宝Pro',
        'archived': true,
      },
      {'do': 'account.update', 'account': '银行卡', 'kind': 'credit'},
    ];

    final executor = AgentActionExecutor(s.db);
    final before = await _snapshot(s.db);
    final prep = await executor.prepare(_action('config.update', {'changes': changes}));
    final afterPreview = await _snapshot(s.db);
    expect(afterPreview, before, reason: '预演必须整体回滚，不能留下任何变化');
    expect(prep.summary, '调整分类、标签和账户（13 项）');
    expect(prep.preview, '不影响已有账单。');
    expect(prep.canUndo, isTrue);
    expect(prep.warning, isEmpty);
    expect(prep.diff.length, 13);
    expect(prep.diff[0].label, '新建分类');
    expect(prep.diff[0].before, '');
    expect(prep.diff[0].after, '咖啡饮品');
    expect(prep.diff[3].label, '分类改名');
    expect(prep.diff[3].before, '餐饮/奶茶');
    expect(prep.diff[3].after, '餐饮/饮品');
    expect(prep.diff[5].label, '隐藏分类');
    expect(prep.diff[5].before, '医疗');
    expect(prep.diff[5].after, '隐藏');

    final exec = await executor.execute(prep);
    expect(exec.cardSummary, '已完成 13 项调整');
    expect(exec.observationSummary, '已完成 13 项调整');

    final catRepo = CategoryRepository(s.db);
    final expense = await catRepo.getCategories(includeHidden: true, kind: CategoryKind.expense);
    final newTop = expense.firstWhere((c) => c.name == '咖啡饮品' && c.parentId == null);
    final latte = expense.firstWhere((c) => c.name == '拿铁' && c.parentId == newTop.id);
    expect(latte.iconType, newTop.iconType);
    expect(latte.iconRef, newTop.iconRef);
    expect(latte.colorSlot, newTop.colorSlot);
    final lateSnack = expense.firstWhere((c) => c.name == '夜宵' && c.parentId == s.dining.id);
    final diningNow = expense.firstWhere((c) => c.id == s.dining.id);
    expect(lateSnack.iconRef, diningNow.iconRef, reason: '二级分类沿用上级的图标和颜色');
    expect(lateSnack.colorSlot, diningNow.colorSlot);
    expect(expense.any((c) => c.name == '饮品' && c.parentId == s.dining.id), isTrue);
    expect(expense.any((c) => c.name == '奶茶' && c.parentId == s.dining.id), isFalse);
    expect(expense.any((c) => c.name == '美妆' && c.parentId == s.entertainment.id), isTrue);
    expect(expense.any((c) => c.name == '美妆' && c.parentId == s.shopping.id), isFalse);
    expect(expense.firstWhere((c) => c.id == s.medical.id).hidden, isTrue);

    final tags = await tagRepo.getTags();
    final newTag = tags.firstWhere((t) => t.name == '饮品标签' && t.parentId == null);
    expect(tags.any((t) => t.name == '咖啡标签' && t.parentId == newTag.id), isTrue);
    expect(tags.any((t) => t.name == '奶茶饮品' && t.parentId == null), isTrue);
    expect(tags.any((t) => t.name == '奶茶' && t.parentId == tagTop), isFalse);
    expect(tags.any((t) => t.name == '饮食' && t.parentId == null), isTrue);

    final accountRepo = AccountRepository(s.db);
    final accounts = await accountRepo.getAccounts();
    final cmb = accounts.firstWhere((a) => a.name == '招行卡');
    expect(cmb.kind, AccountKind.debit);
    final alipayPro = accounts.firstWhere((a) => a.name == '支付宝Pro');
    expect(alipayPro.archived, isTrue);
    expect(accounts.any((a) => a.name == '支付宝'), isFalse);
    expect(accounts.firstWhere((a) => a.name == '银行卡').kind, AccountKind.credit);

    final undoText = await executor.undo(exec.undo);
    expect(undoText, '已撤销 13 项');

    final expenseAfter = await catRepo.getCategories(includeHidden: true, kind: CategoryKind.expense);
    expect(expenseAfter.any((c) => c.name == '咖啡饮品'), isFalse);
    expect(expenseAfter.any((c) => c.name == '拿铁'), isFalse);
    expect(expenseAfter.any((c) => c.name == '夜宵'), isFalse);
    expect(expenseAfter.any((c) => c.name == '奶茶' && c.parentId == s.dining.id), isTrue);
    expect(expenseAfter.any((c) => c.name == '饮品' && c.parentId == s.dining.id), isFalse);
    expect(expenseAfter.any((c) => c.name == '美妆' && c.parentId == s.shopping.id), isTrue);
    expect(expenseAfter.any((c) => c.name == '美妆' && c.parentId == s.entertainment.id), isFalse);
    expect(expenseAfter.firstWhere((c) => c.id == s.medical.id).hidden, isFalse);

    final tagsAfter = await tagRepo.getTags();
    expect(tagsAfter.any((t) => t.name == '饮品标签' || t.name == '咖啡标签'), isFalse);
    expect(tagsAfter.any((t) => t.name == '奶茶' && t.parentId == tagTop), isTrue);
    expect(tagsAfter.any((t) => t.name == '奶茶饮品'), isFalse);

    final accountsAfter = await accountRepo.getAccounts();
    expect(accountsAfter.any((a) => a.name == '招行卡'), isFalse);
    expect(accountsAfter.any((a) => a.name == '支付宝'), isTrue);
    expect(accountsAfter.firstWhere((a) => a.name == '支付宝').archived, isFalse);
    expect(accountsAfter.firstWhere((a) => a.name == '银行卡').kind, AccountKind.debit);
  });

  test('撤销时已经用了的新建分类不删，并说明有几项没动', () async {
    final s = await _setup();
    addTearDown(s.db.close);
    final executor = AgentActionExecutor(s.db);
    final changes = [
      {'do': 'category.add', 'name': '临时分类'},
      {'do': 'category.add', 'name': '临时父类'},
      {'do': 'tag.add', 'name': '临时标签'},
      {'do': 'account.add', 'name': '临时账户', 'kind': 'cash'},
      {'do': 'category.rename', 'category': '餐饮/奶茶', 'name': '饮品'},
    ];
    final prep = await executor.prepare(_action('config.update', {'changes': changes}));
    final exec = await executor.execute(prep);

    final catRepo = CategoryRepository(s.db);
    final tempCat = await _categoryByName(s.db, '临时分类', expectParentNull: true);
    final tempParent = await _categoryByName(s.db, '临时父类', expectParentNull: true);
    await _createBill(s.db, ledgerId: s.ledgerId, categoryId: tempCat.id, accountId: s.wechat.id);
    await catRepo.createCategory(ledgerId: s.ledgerId, name: '子类', parentId: tempParent.id);

    final text = await executor.undo(exec.undo);
    expect(text, '已撤销 3 项，2 项后来已经在用，没有动');

    final cats = await catRepo.getCategories(includeHidden: true);
    expect(cats.any((c) => c.id == tempCat.id), isTrue);
    expect(cats.any((c) => c.id == tempParent.id), isTrue);
    expect(cats.any((c) => c.name == '子类' && c.parentId == tempParent.id), isTrue);
    expect(cats.any((c) => c.name == '奶茶' && c.parentId == s.dining.id), isTrue);

    final tags = await TagRepository(s.db).getTags();
    expect(tags.any((t) => t.name == '临时标签'), isFalse);
    final accounts = await AccountRepository(s.db).getAccounts();
    expect(accounts.any((a) => a.name == '临时账户'), isFalse);
  });

  test('同一批里先新建再 move / delete 到新分类', () async {
    final s = await _setup();
    addTearDown(s.db.close);
    final executor = AgentActionExecutor(s.db);
    final billId = await _createBill(
      s.db,
      ledgerId: s.ledgerId,
      categoryId: s.entertainment.id,
      accountId: s.wechat.id,
    );
    final changes = [
      {'do': 'category.add', 'name': '外卖'},
      {'do': 'category.add', 'name': '夜宵', 'parent': '外卖'},
      {'do': 'category.move', 'category': '餐饮/零食', 'parent': '外卖'},
      {'do': 'category.delete', 'category': '娱乐', 'move_to': '外卖/夜宵'},
    ];
    final prep = await executor.prepare(_action('config.update', {'changes': changes}));
    expect(prep.summary, '调整分类（4 项）');
    expect(prep.preview, '会移动 1 笔账单的分类。');
    expect(prep.canUndo, isFalse);
    expect(prep.diff.last.label, '删除分类');
    expect(prep.diff.last.before, '娱乐（1 笔账单）');
    expect(prep.diff.last.after, '账单移到 外卖/夜宵');

    final exec = await executor.execute(prep);
    expect(exec.undo, isEmpty);
    final takeout = await _categoryByName(s.db, '外卖', expectParentNull: true);
    final night = await _categoryByName(s.db, '夜宵', parentId: takeout.id);
    final snack = await _categoryByName(s.db, '零食', parentId: takeout.id);
    expect(snack.parentId, takeout.id);
    expect(night.parentId, takeout.id);
    final bill = (await BillRepository(s.db).getBill(billId))!;
    expect(bill.categoryId, night.id);
    final cats = await CategoryRepository(s.db).getCategories(includeHidden: true);
    expect(cats.any((c) => c.name == '娱乐'), isFalse);
  });

  test('删除有账单的分类：不给 move_to 报第 N 条，给了就迁移账单和周期规则且不可撤销', () async {
    final s = await _setup();
    addTearDown(s.db.close);
    final executor = AgentActionExecutor(s.db);
    final b1 = await _createBill(s.db, ledgerId: s.ledgerId, categoryId: s.milkTea.id, accountId: s.wechat.id);
    final b2 = await _createBill(s.db, ledgerId: s.ledgerId, categoryId: s.meal.id, accountId: s.wechat.id);
    final recurring = RecurringRepository(s.db);
    final ruleTop = await recurring.createRule(
      ledgerId: s.ledgerId,
      frequency: RecurringFrequency.monthly,
      startDate: DateTime(2026, 12, 1),
      type: BillType.expense,
      amountCents: 3000,
      categoryId: s.dining.id,
    );
    final ruleChild = await recurring.createRule(
      ledgerId: s.ledgerId,
      frequency: RecurringFrequency.monthly,
      startDate: DateTime(2026, 12, 1),
      type: BillType.expense,
      amountCents: 1500,
      categoryId: s.milkTea.id,
    );

    final before = await _snapshot(s.db);
    AgentActionException? error;
    try {
      await executor.prepare(_action('config.update', {
        'changes': [
          {'do': 'category.rename', 'category': '餐饮/咖啡', 'name': '咖啡厅'},
          {'do': 'category.delete', 'category': '餐饮'},
        ],
      }));
      fail('删除有账单的分类且不给 move_to 应该报错');
    } on AgentActionException catch (e) {
      error = e;
    }
    expect(error, isNotNull);
    expect(error.message, contains('第 2 条'));
    expect(error.message, contains('账单'));
    expect(await _snapshot(s.db), before);

    final prep = await executor.prepare(_action('config.update', {
      'changes': [
        {'do': 'category.delete', 'category': '餐饮', 'move_to': '购物'},
      ],
    }));
    expect(prep.summary, '调整分类（1 项）');
    expect(prep.preview, '会移动 2 笔账单的分类。');
    expect(prep.canUndo, isFalse);
    expect(prep.warning, '删除和合并不能撤销，请看清楚再确认。');
    expect(prep.diff.single.label, '删除分类');
    expect(prep.diff.single.before, '餐饮（2 笔账单）');
    expect(prep.diff.single.after, '账单移到 购物');

    final exec = await executor.execute(prep);
    expect(exec.cardSummary, '已完成 1 项调整');
    expect(exec.undo, isEmpty);
    expect((await BillRepository(s.db).getBill(b1))!.categoryId, s.shopping.id);
    expect((await BillRepository(s.db).getBill(b2))!.categoryId, s.shopping.id);
    expect((await recurring.getRule(ruleTop.id))!.categoryId, s.shopping.id);
    expect((await recurring.getRule(ruleChild.id))!.categoryId, s.shopping.id);
    final cats = await CategoryRepository(s.db).getCategories(includeHidden: true);
    expect(cats.any((c) => c.id == s.dining.id || c.parentId == s.dining.id), isFalse);
  });

  test('二级分类上的预算：budget.delete 按「父/子」能找到并删除', () async {
    final s = await _setup();
    addTearDown(s.db.close);
    final budgets = BudgetRepository(s.db);
    final executor = AgentActionExecutor(s.db);
    final movedId = await budgets.createBudget(
      ledgerId: s.ledgerId,
      categoryId: s.entertainment.id,
      period: BudgetPeriod.monthly,
      amountCents: 5000,
    );
    await executor.execute(await executor.prepare(_action('config.update', {
      'changes': [
        {'do': 'category.move', 'category': '娱乐', 'parent': '购物'},
      ],
    })));

    final prep = await executor.prepare(_action('config.update', {
      'changes': [
        {'do': 'budget.delete', 'period': 'monthly', 'category': '购物/娱乐'},
      ],
    }));
    expect(prep.summary, '调整预算（1 项）');
    expect(prep.diff.single.label, '删除预算');
    expect(prep.diff.single.before, '月度 购物/娱乐 ¥50.00');
    await executor.execute(prep);
    expect((await budgets.getBudgets()).any((b) => b.id == movedId), isFalse);

    // 原本就挂在二级分类上的预算（比如手动设的）同样能删。
    await budgets.createBudget(
      ledgerId: s.ledgerId,
      categoryId: s.milkTea.id,
      period: BudgetPeriod.yearly,
      amountCents: 12000,
    );
    final prep2 = await executor.prepare(_action('config.update', {
      'changes': [
        {'do': 'budget.delete', 'period': 'yearly', 'category': '餐饮/奶茶'},
      ],
    }));
    expect(prep2.diff.single.before, '年度 餐饮/奶茶 ¥120.00');
    await executor.execute(prep2);
    expect(await budgets.getBudgets(), isEmpty);
  });

  test('删除分类的确认卡片提前列出将停用的预算，目标已有预算不相加', () async {
    final s = await _setup();
    addTearDown(s.db.close);
    final executor = AgentActionExecutor(s.db);
    final budgets = BudgetRepository(s.db);
    final oldBudget = await budgets.createBudget(
      ledgerId: s.ledgerId,
      categoryId: s.entertainment.id,
      period: BudgetPeriod.monthly,
      amountCents: 5000,
    );
    final keptBudget = await budgets.createBudget(
      ledgerId: s.ledgerId,
      categoryId: s.shopping.id,
      period: BudgetPeriod.monthly,
      amountCents: 8000,
    );
    await _createBill(
      s.db,
      ledgerId: s.ledgerId,
      categoryId: s.entertainment.id,
      accountId: s.wechat.id,
    );

    final prep = await executor.prepare(_action('config.update', {
      'changes': [
        {'do': 'category.delete', 'category': '娱乐', 'move_to': '购物'},
      ],
    }));
    expect(prep.diff.map((d) => d.label), ['删除分类', '停用预算']);
    final stop = prep.diff.last;
    expect(stop.before, '娱乐 每月 ¥50.00');
    expect(stop.after, '停用');
    expect(prep.toPreviewJson()['diff'].toString(), contains('停用预算'));
    // 确认前只是预演，预算还在原分类上。
    expect(
      (await budgets.getBudgets()).map((b) => [b.id, b.categoryId]).toSet(),
      {
        [oldBudget, s.entertainment.id],
        [keptBudget, s.shopping.id],
      },
    );

    await executor.execute(prep);
    final active = await budgets.getBudgets();
    expect(active.map((b) => [b.id, b.categoryId, b.amount]).toList(), [
      [keptBudget, s.shopping.id, 8000],
    ]);
    final storedOld = (await s.db.select(s.db.budgets).get())
        .firstWhere((b) => b.id == oldBudget);
    expect(storedOld.deletedAt, isNotNull);
    expect(storedOld.rev, 2);
  });

  test('标签合并：不出现重复关联，只有旧标签的账单换成新标签；不带 move_to 直接删', () async {
    final s = await _setup();
    addTearDown(s.db.close);
    final tagRepo = TagRepository(s.db);
    final oldTag = await tagRepo.createTag(ledgerId: s.ledgerId, name: '旧标签');
    final newTag = await tagRepo.createTag(ledgerId: s.ledgerId, name: '新标签');
    final b1 = await _createBill(s.db, ledgerId: s.ledgerId, categoryId: s.milkTea.id, accountId: s.wechat.id, tagIds: [oldTag, newTag]);
    final b2 = await _createBill(s.db, ledgerId: s.ledgerId, categoryId: s.milkTea.id, accountId: s.wechat.id, tagIds: [oldTag]);
    final b3 = await _createBill(s.db, ledgerId: s.ledgerId, categoryId: s.milkTea.id, accountId: s.wechat.id, tagIds: [newTag]);

    final executor = AgentActionExecutor(s.db);
    final prep = await executor.prepare(_action('config.update', {
      'changes': [
        {'do': 'tag.delete', 'tag': '旧标签', 'move_to': '新标签'},
      ],
    }));
    expect(prep.summary, '调整标签（1 项）');
    expect(prep.preview, '会移动 2 笔账单的标签。');
    expect(prep.canUndo, isFalse);
    expect(prep.warning, '删除和合并不能撤销，请看清楚再确认。');
    expect(prep.diff.single.label, '删除标签');
    expect(prep.diff.single.before, '旧标签（2 笔账单）');
    expect(prep.diff.single.after, '账单加到 新标签');

    final exec = await executor.execute(prep);
    expect(exec.undo, isEmpty);
    final tags = await tagRepo.getTags();
    expect(tags.any((t) => t.id == oldTag), isFalse);
    expect(tags.any((t) => t.id == newTag), isTrue);
    for (final billId in [b1, b2, b3]) {
      final billTags = await tagRepo.getTagsForBill(billId);
      expect(billTags.map((t) => t.id).toSet(), {newTag}, reason: '账单 $billId 应该只剩新标签');
    }
    final links = await _activeTagLinks(s.db);
    expect(links.where((l) => l.tagId == newTag).length, 3);
    expect(links.where((l) => l.tagId == oldTag), isEmpty);
    // 原来两个标签都有的账单不能多出一条新标签关联。
    expect(links.where((l) => l.billId == b1 && l.tagId == newTag).length, 1);

    // 不带 move_to：一级标签连同二级一起删，账单上的关联去掉。
    final parent = await tagRepo.createTag(ledgerId: s.ledgerId, name: '周末');
    final kid = await tagRepo.createTag(ledgerId: s.ledgerId, name: '电影', parentId: parent);
    final b4 = await _createBill(s.db, ledgerId: s.ledgerId, categoryId: s.milkTea.id, accountId: s.wechat.id, tagIds: [parent, kid]);
    final prep2 = await executor.prepare(_action('config.update', {
      'changes': [
        {'do': 'tag.delete', 'tag': '周末'},
      ],
    }));
    expect(prep2.preview, '会移动 1 笔账单的标签。');
    expect(prep2.canUndo, isFalse);
    expect(prep2.diff.single.before, '周末（1 笔账单）');
    expect(prep2.diff.single.after, '删除');
    await executor.execute(prep2);
    final tagsAfter = await tagRepo.getTags();
    expect(tagsAfter.any((t) => t.id == parent || t.id == kid), isFalse);
    expect(await tagRepo.getTagsForBill(b4), isEmpty);
    expect((await _activeTagLinks(s.db)).where((l) => l.tagId == parent || l.tagId == kid), isEmpty);
  });

  test('账户删除并迁移账单和周期规则；有引用时不给 move_to 报错', () async {
    final s = await _setup();
    addTearDown(s.db.close);
    final accountRepo = AccountRepository(s.db);
    final oldId = await accountRepo.createAccount(ledgerId: s.ledgerId, name: '旧卡', kind: AccountKind.debit);
    final newId = await accountRepo.createAccount(ledgerId: s.ledgerId, name: '新卡', kind: AccountKind.credit);
    final oldAccount = (await accountRepo.getAccount(oldId))!;
    final newAccount = (await accountRepo.getAccount(newId))!;
    final b1 = await _createBill(s.db, ledgerId: s.ledgerId, categoryId: s.milkTea.id, accountId: oldId);
    final b2 = await _createBill(s.db, ledgerId: s.ledgerId, categoryId: s.meal.id, accountId: newId);
    final rule = await RecurringRepository(s.db).createRule(
      ledgerId: s.ledgerId,
      frequency: RecurringFrequency.monthly,
      startDate: DateTime(2026, 12, 1),
      type: BillType.expense,
      amountCents: 2000,
      accountId: oldId,
    );

    final executor = AgentActionExecutor(s.db);
    final before = await _snapshot(s.db);
    AgentActionException? error;
    try {
      await executor.prepare(_action('config.update', {
        'changes': [
          {'do': 'account.delete', 'account': '旧卡'},
        ],
      }));
      fail('账户还有账单和规则时应该要求 move_to');
    } on AgentActionException catch (e) {
      error = e;
    }
    expect(error.message, contains('第 1 条'));
    expect(error.message, contains('账单'));
    expect(error.message, contains('周期规则'));
    expect(await _snapshot(s.db), before);

    final prep = await executor.prepare(_action('config.update', {
      'changes': [
        {'do': 'account.delete', 'account': '旧卡', 'move_to': '新卡'},
      ],
    }));
    expect(prep.summary, '调整账户（1 项）');
    expect(prep.preview, '会移动 1 笔账单的账户。');
    expect(prep.canUndo, isFalse);
    expect(prep.warning, '删除和合并不能撤销，请看清楚再确认。');
    expect(prep.diff.single.label, '删除账户');
    expect(prep.diff.single.before, '旧卡（1 笔账单）');
    expect(prep.diff.single.after, '账单移到 新卡');

    final exec = await executor.execute(prep);
    expect(exec.undo, isEmpty);
    final moved = (await BillRepository(s.db).getBill(b1))!;
    expect(moved.accountId, newId);
    expect(moved.account, '新卡');
    expect((await BillRepository(s.db).getBill(b2))!.accountId, newId);
    final movedRule = (await RecurringRepository(s.db).getRule(rule.id))!;
    expect(movedRule.accountId, newId);
    expect(movedRule.account, '新卡');
    final accounts = await accountRepo.getAccounts();
    expect(accounts.any((a) => a.id == oldAccount.id), isFalse);
    expect(accounts.any((a) => a.id == newAccount.id), isTrue);

    // 没有账单和规则的账户可以直接删，不影响已有账单。
    final emptyId = await accountRepo.createAccount(ledgerId: s.ledgerId, name: '空账户', kind: AccountKind.cash);
    final prep2 = await executor.prepare(_action('config.update', {
      'changes': [
        {'do': 'account.delete', 'account': '空账户'},
      ],
    }));
    expect(prep2.preview, '不影响已有账单。');
    expect(prep2.canUndo, isFalse);
    await executor.execute(prep2);
    expect((await accountRepo.getAccounts()).any((a) => a.id == emptyId), isFalse);
  });

  test('任何一条失败时整批不生效，预演和执行都回滚', () async {
    final s = await _setup();
    addTearDown(s.db.close);
    final executor = AgentActionExecutor(s.db);
    final before = await _snapshot(s.db);
    AgentActionException? error;
    try {
      await executor.prepare(_action('config.update', {
        'changes': [
          {'do': 'category.add', 'name': '新分类X'},
          {'do': 'category.rename', 'category': '餐饮/奶茶', 'name': '新名字'},
          {'do': 'category.rename', 'category': '不存在', 'name': 'Y'},
        ],
      }));
      fail('第 3 条找不到分类应该报错');
    } on AgentActionException catch (e) {
      error = e;
    }
    expect(error.message, contains('第 3 条'));
    expect(error.message, contains('找不到分类「不存在」'));
    expect(await _snapshot(s.db), before, reason: '预演失败也不能留下前两条的改动');

    // 预演成功后数据被别处改了，执行时整批回滚。
    final prep = await executor.prepare(_action('config.update', {
      'changes': [
        {'do': 'category.add', 'name': '临时A'},
        {'do': 'category.rename', 'category': '餐饮/奶茶', 'name': '饮品'},
      ],
    }));
    await CategoryRepository(s.db).updateCategory(id: s.milkTea.id, name: '已改');
    final afterManual = await _snapshot(s.db);
    AgentActionException? execError;
    try {
      await executor.execute(prep);
      fail('执行时找不到分类应该报错');
    } on AgentActionException catch (e) {
      execError = e;
    }
    expect(execError.message, contains('第 2 条'));
    expect(execError.message, contains('找不到分类'));
    expect(await _snapshot(s.db), afterManual, reason: '执行失败时第 1 条也要回滚');
    final cats = await CategoryRepository(s.db).getCategories(includeHidden: true);
    expect(cats.any((c) => c.name == '临时A'), isFalse);
    expect(cats.any((c) => c.name == '已改' && c.id == s.milkTea.id), isTrue);
  });

  test('参数错误：空 changes、超过 40 条、未知 do 都报清楚的错', () async {
    final s = await _setup();
    addTearDown(s.db.close);
    final executor = AgentActionExecutor(s.db);

    await expectLater(
      executor.prepare(_action('config.update', {'changes': []})),
      throwsA(isA<AgentActionException>().having((e) => e.message, 'message', contains('没有要调整的内容'))),
    );
    await expectLater(
      executor.prepare(_action('config.update', {'changes': 'x'})),
      throwsA(isA<AgentActionException>().having((e) => e.message, 'message', contains('changes 必须是数组'))),
    );
    final tooMany = [
      for (var i = 0; i < 41; i++)
        {'do': 'category.hide', 'category': '医疗', 'hidden': true},
    ];
    await expectLater(
      executor.prepare(_action('config.update', {'changes': tooMany})),
      throwsA(isA<AgentActionException>().having((e) => e.message, 'message', contains('40'))),
    );
    await expectLater(
      executor.prepare(_action('config.update', {
        'changes': [
          {'do': 'foo.bar'},
        ],
      })),
      throwsA(isA<AgentActionException>()
          .having((e) => e.message, 'message', contains('第 1 条'))
          .having((e) => e.message, 'message', contains('不支持的操作「foo.bar」'))),
    );
    await expectLater(
      executor.prepare(_action('config.update', {
        'changes': [
          {'name': '缺 do'},
        ],
      })),
      throwsA(isA<AgentActionException>()
          .having((e) => e.message, 'message', contains('第 1 条'))
          .having((e) => e.message, 'message', contains('缺少 do'))),
    );
  });

  test('收入和支出有同名分类时按 kind 找对', () async {
    final s = await _setup();
    addTearDown(s.db.close);
    final catRepo = CategoryRepository(s.db);
    await catRepo.createCategory(ledgerId: s.ledgerId, name: '餐饮', kind: CategoryKind.income);
    final executor = AgentActionExecutor(s.db);
    final changes = [
      {'do': 'category.rename', 'category': '餐饮/奶茶', 'name': '饮品'},
      {'do': 'category.rename', 'kind': 'expense', 'category': '其他', 'name': '支出其他'},
      {'do': 'category.rename', 'kind': 'income', 'category': '其他', 'name': '收入其他'},
      {'do': 'category.rename', 'kind': 'income', 'category': '餐饮', 'name': '收入餐饮'},
      {'do': 'category.move', 'kind': 'income', 'category': '工资/月薪', 'parent': '收入餐饮'},
    ];
    final prep = await executor.prepare(_action('config.update', {'changes': changes}));
    final exec = await executor.execute(prep);

    final expense = await catRepo.getCategories(includeHidden: true, kind: CategoryKind.expense);
    final income = await catRepo.getCategories(includeHidden: true, kind: CategoryKind.income);
    final expenseDining = expense.firstWhere((c) => c.name == '餐饮' && c.parentId == null);
    expect(expense.any((c) => c.name == '饮品' && c.parentId == expenseDining.id), isTrue);
    expect(expense.any((c) => c.name == '奶茶' && c.parentId == expenseDining.id), isFalse);
    expect(expense.any((c) => c.name == '支出其他' && c.parentId == null), isTrue);
    expect(expense.any((c) => c.name == '其他' && c.parentId == null), isFalse);
    final incomeDining = income.firstWhere((c) => c.name == '收入餐饮' && c.parentId == null);
    expect(income.any((c) => c.name == '收入其他' && c.parentId == null), isTrue);
    expect(income.any((c) => c.name == '其他' && c.parentId == null), isFalse);
    expect(income.any((c) => c.name == '月薪' && c.parentId == incomeDining.id), isTrue);
    expect(income.any((c) => c.name == '奶茶'), isFalse);
    expect(expense.any((c) => c.name == '收入餐饮'), isFalse);

    await executor.undo(exec.undo);
    final expenseAfter = await catRepo.getCategories(includeHidden: true, kind: CategoryKind.expense);
    final incomeAfter = await catRepo.getCategories(includeHidden: true, kind: CategoryKind.income);
    expect(expenseAfter.any((c) => c.name == '奶茶' && c.parentId == expenseDining.id), isTrue);
    expect(expenseAfter.any((c) => c.name == '其他' && c.parentId == null), isTrue);
    expect(incomeAfter.any((c) => c.name == '其他' && c.parentId == null), isTrue);
    expect(incomeAfter.any((c) => c.name == '餐饮' && c.parentId == null), isTrue);
    expect(
      incomeAfter.any((c) => c.name == '月薪' && c.parentId == incomeAfter.firstWhere((p) => p.name == '工资').id),
      isTrue,
    );
  });

  test('config.get 返回预算、周期规则、存钱目标、物品类型和物品', () async {
    final s = await _setup();
    addTearDown(s.db.close);
    final budgetRepo = BudgetRepository(s.db);
    await budgetRepo.createBudget(
      ledgerId: s.ledgerId,
      period: BudgetPeriod.monthly,
      amountCents: 300000,
      name: '月度总预算',
    );
    await budgetRepo.createBudget(
      ledgerId: s.ledgerId,
      categoryId: s.dining.id,
      period: BudgetPeriod.yearly,
      amountCents: 120000,
    );
    await RecurringRepository(s.db).createRule(
      ledgerId: s.ledgerId,
      frequency: RecurringFrequency.monthly,
      startDate: DateTime(2027, 1, 5),
      type: BillType.expense,
      amountCents: 300000,
      categoryId: s.dining.id,
      accountId: s.wechat.id,
      title: '房租',
      note: '每月交',
    );
    final savingsRepo = SavingsRepository(s.db);
    final goalId = await savingsRepo.createGoal(
      ledgerId: s.ledgerId,
      name: '旅行',
      targetAmountCents: 500000,
      deadline: DateTime(2027, 6, 1),
      note: '去海边',
    );
    await savingsRepo.addEntry(
      goalId: goalId,
      amountCents: 120000,
      occurredAt: DateTime(2026, 12, 1),
    );
    final itemRepo = ItemRepository(s.db);
    final diaper = await itemRepo.createType(ledgerId: s.ledgerId, name: '纸尿裤');
    await itemRepo.createType(ledgerId: s.ledgerId, name: '玩具');
    await itemRepo.createItem(
      ledgerId: s.ledgerId,
      typeId: diaper,
      name: '好奇纸尿裤',
      purchasedAt: DateTime(2026, 12, 1),
    );
    await itemRepo.createItem(
      ledgerId: s.ledgerId,
      name: '小汽车',
      purchasedAt: DateTime(2026, 12, 2),
    );

    final obs = await AgentActionExecutor(s.db).runRead(_action('config.get', {}));
    final activeCats = (await s.db.select(s.db.categories).get())
        .where((c) => c.deletedAt == null)
        .length;
    expect(
      obs.summary,
      '分类 $activeCats 个、标签 0 个、账户 4 个、预算 2 条、周期规则 1 条、存钱目标 1 个、物品 2 个',
    );

    final budgets = (obs.data['budgets'] as List).cast<Map<String, dynamic>>();
    expect(budgets.length, 2);
    final overall = budgets.firstWhere((b) => b['category'] == '');
    expect(overall['period'], 'monthly');
    expect(overall['amount_cents'], 300000);
    expect(overall['name'], '月度总预算');
    final diningBudget = budgets.firstWhere((b) => b['category'] == '餐饮');
    expect(diningBudget['period'], 'yearly');
    expect(diningBudget['amount_cents'], 120000);
    expect(diningBudget.containsKey('name'), isFalse);

    final recurring = (obs.data['recurring'] as List).cast<Map<String, dynamic>>();
    expect(recurring.length, 1);
    expect(recurring.single['title'], '房租');
    expect(recurring.single['amount_cents'], 300000);
    expect(recurring.single['type'], 'expense');
    expect(recurring.single['category'], '餐饮');
    expect(recurring.single['account'], '微信支付');
    expect(recurring.single['frequency'], 'monthly');
    expect(recurring.single['every_n'], 1);
    expect(recurring.single['start_date'], '2027-01-05');
    expect(recurring.single['next_date'], '2027-01-05');
    expect(recurring.single['enabled'], isTrue);

    final savings = (obs.data['savings'] as List).cast<Map<String, dynamic>>();
    expect(savings.length, 1);
    expect(savings.single['name'], '旅行');
    expect(savings.single['target_cents'], 500000);
    expect(savings.single['saved_cents'], 120000);
    expect(savings.single['deadline'], '2027-06-01');
    expect(savings.single['note'], '去海边');

    final itemTypes = (obs.data['item_types'] as List).cast<Map<String, dynamic>>();
    expect(itemTypes.map((t) => t['name']), ['纸尿裤', '玩具']);
    expect(itemTypes.first['items'], 1);
    expect(itemTypes.last['items'], 0);

    final items = (obs.data['items'] as List).cast<Map<String, dynamic>>();
    expect(items.length, 2);
    expect(items.any((i) => i['name'] == '好奇纸尿裤' && i['type'] == '纸尿裤'), isTrue);
    expect(items.any((i) => i['name'] == '小汽车' && i['type'] == '未分类'), isTrue);
    expect(obs.data.containsKey('items_more'), isFalse);
  });

  test('config.get 物品超过 100 个时只列前 100 个并给出 items_more', () async {
    final s = await _setup();
    addTearDown(s.db.close);
    final repo = ItemRepository(s.db);
    for (var i = 0; i < 101; i++) {
      await repo.createItem(
        ledgerId: s.ledgerId,
        name: '物品$i',
        purchasedAt: DateTime(2026, 12, 1),
      );
    }
    final obs = await AgentActionExecutor(s.db).runRead(_action('config.get', {}));
    expect(obs.summary, contains('物品 101 个'));
    expect((obs.data['items'] as List).length, 100);
    expect(obs.data['items_more'], 1);
  });

  test('config.update 预算删除：预演不改库，执行后删除，不可撤销', () async {
    final s = await _setup();
    addTearDown(s.db.close);
    final budgetRepo = BudgetRepository(s.db);
    await budgetRepo.createBudget(
      ledgerId: s.ledgerId,
      period: BudgetPeriod.monthly,
      amountCents: 300000,
    );
    await budgetRepo.createBudget(
      ledgerId: s.ledgerId,
      categoryId: s.dining.id,
      period: BudgetPeriod.yearly,
      amountCents: 120000,
    );
    final executor = AgentActionExecutor(s.db);
    final changes = [
      {'do': 'budget.delete', 'period': 'monthly', 'category': ''},
      {'do': 'budget.delete', 'period': 'yearly', 'category': '餐饮'},
    ];
    final before = await _snapshot(s.db);
    final prep = await executor.prepare(_action('config.update', {'changes': changes}));
    expect(await _snapshot(s.db), before, reason: '预演不能改库');
    expect(prep.summary, '调整预算（2 项）');
    expect(prep.preview, '不影响已有账单。');
    expect(prep.canUndo, isFalse);
    expect(prep.warning, isNotEmpty);
    expect(prep.warning, '删除和合并不能撤销，请看清楚再确认。');
    expect(prep.diff.length, 2);
    expect(prep.diff[0].label, '删除预算');
    expect(prep.diff[0].before, '月度 总预算 ¥3,000.00');
    expect(prep.diff[0].after, '删除');
    expect(prep.diff[1].label, '删除预算');
    expect(prep.diff[1].before, '年度 餐饮 ¥1,200.00');
    expect(prep.diff[1].after, '删除');

    final exec = await executor.execute(prep);
    expect(exec.cardSummary, '已完成 2 项调整');
    expect(exec.undo, isEmpty);
    expect(await budgetRepo.getBudgets(), isEmpty);

    // 找不到时带第 N 条，整批回滚。
    final beforeError = await _snapshot(s.db);
    AgentActionException? error;
    try {
      await executor.prepare(_action('config.update', {
        'changes': [
          {'do': 'category.add', 'name': '临时分类'},
          {'do': 'budget.delete', 'period': 'monthly', 'category': ''},
        ],
      }));
      fail('预算已经删了应该报错');
    } on AgentActionException catch (e) {
      error = e;
    }
    expect(error.message, contains('第 2 条'));
    expect(error.message, contains('找不到月度总预算'));
    expect(await _snapshot(s.db), beforeError);
  });

  test('recurring 新建、修改、暂停/启用：预演不改库，执行后生效，撤销还原', () async {
    final s = await _setup();
    addTearDown(s.db.close);
    final ruleRepo = RecurringRepository(s.db);
    final rent = await ruleRepo.createRule(
      ledgerId: s.ledgerId,
      frequency: RecurringFrequency.monthly,
      startDate: DateTime(2027, 1, 1),
      type: BillType.expense,
      amountCents: 300000,
      categoryId: s.dining.id,
      accountId: s.wechat.id,
      title: '房租',
    );
    final gym = await ruleRepo.createRule(
      ledgerId: s.ledgerId,
      frequency: RecurringFrequency.monthly,
      startDate: DateTime(2027, 1, 2),
      type: BillType.expense,
      amountCents: 20000,
      categoryId: s.entertainment.id,
      accountId: s.alipay.id,
      title: '健身卡',
    );
    final insurance = await ruleRepo.createRule(
      ledgerId: s.ledgerId,
      frequency: RecurringFrequency.yearly,
      startDate: DateTime(2027, 3, 1),
      type: BillType.expense,
      amountCents: 50000,
      title: '保险',
    );
    await ruleRepo.setRuleEnabled(insurance.id, false);

    final changes = [
      {
        'do': 'recurring.add',
        'title': '物业费',
        'amount_cents': 15000,
        'type': 'expense',
        'frequency': 'monthly',
        'every_n': 1,
        'start_date': '2027-01-10',
        'category': '餐饮/奶茶',
        'account': '支付宝',
        'note': '每月交',
      },
      {
        'do': 'recurring.update',
        'rule': '房租',
        'title': '房租（新）',
        'amount_cents': 320000,
        'category': '购物',
        'account': '银行卡',
        'note': '涨了',
      },
      {'do': 'recurring.pause', 'rule': '健身卡', 'paused': true},
      {'do': 'recurring.pause', 'rule': '保险', 'paused': false},
    ];

    final executor = AgentActionExecutor(s.db);
    final before = await _snapshot(s.db);
    final prep = await executor.prepare(_action('config.update', {'changes': changes}));
    expect(await _snapshot(s.db), before, reason: '预演不能改库');
    expect(prep.summary, '调整周期记账（4 项）');
    expect(prep.preview, '不影响已有账单。');
    expect(prep.canUndo, isTrue);
    expect(prep.warning, isEmpty);
    expect(prep.diff.length, 4);
    expect(prep.diff[0].label, '新建周期记账');
    expect(prep.diff[0].before, '');
    expect(prep.diff[0].after, '物业费 · 每月 10 日 · ¥150.00');
    expect(prep.diff[1].label, '修改周期记账');
    expect(prep.diff[1].before, '房租 · 每月 1 日 · ¥3,000.00');
    expect(prep.diff[1].after, '房租（新） · 每月 1 日 · ¥3,200.00');
    expect(prep.diff[2].label, '暂停周期记账');
    expect(prep.diff[2].before, '健身卡');
    expect(prep.diff[2].after, '暂停');
    expect(prep.diff[3].label, '启用周期记账');
    expect(prep.diff[3].before, '保险');
    expect(prep.diff[3].after, '启用');

    final exec = await executor.execute(prep);
    expect(exec.cardSummary, '已完成 4 项调整');
    var rules = await ruleRepo.getRules();
    expect(rules.length, 4);
    final fee = rules.firstWhere((r) => r.title == '物业费');
    expect(fee.amount, 15000);
    expect(fee.frequency, RecurringFrequency.monthly);
    expect(fee.everyN, 1);
    expect(fee.startDate, DateTime(2027, 1, 10));
    expect(fee.categoryId, s.milkTea.id);
    expect(fee.accountId, s.alipay.id);
    expect(fee.account, '支付宝');
    expect(fee.note, '每月交');
    expect(fee.title, '物业费');
    final rentNow = rules.firstWhere((r) => r.id == rent.id);
    expect(rentNow.title, '房租（新）');
    expect(rentNow.amount, 320000);
    expect(rentNow.categoryId, s.shopping.id);
    expect(rentNow.accountId, s.bank.id);
    expect(rentNow.account, '银行卡');
    expect(rentNow.note, '涨了');
    expect(rules.firstWhere((r) => r.id == gym.id).enabled, isFalse);
    expect(rules.firstWhere((r) => r.id == insurance.id).enabled, isTrue);

    final undoText = await executor.undo(exec.undo);
    expect(undoText, '已撤销 4 项');
    rules = await ruleRepo.getRules();
    expect(rules.length, 3);
    expect(rules.any((r) => r.title == '物业费'), isFalse);
    final rentBack = rules.firstWhere((r) => r.id == rent.id);
    expect(rentBack.title, '房租');
    expect(rentBack.amount, 300000);
    expect(rentBack.categoryId, s.dining.id);
    expect(rentBack.accountId, s.wechat.id);
    expect(rentBack.account, '微信支付');
    expect(rentBack.note, '');
    expect(rules.firstWhere((r) => r.id == gym.id).enabled, isTrue);
    expect(rules.firstWhere((r) => r.id == insurance.id).enabled, isFalse);
  });

  test('recurring.delete 删除规则但保留已生成的账单，不可撤销', () async {
    final s = await _setup();
    addTearDown(s.db.close);
    final ruleRepo = RecurringRepository(s.db);
    final rule = await ruleRepo.createRule(
      ledgerId: s.ledgerId,
      frequency: RecurringFrequency.monthly,
      startDate: DateTime(2027, 1, 1),
      type: BillType.expense,
      amountCents: 300000,
      title: '房租',
    );
    final billId = await _createBill(
      s.db,
      ledgerId: s.ledgerId,
      categoryId: s.dining.id,
      accountId: s.wechat.id,
      recurringRuleId: rule.id,
    );
    final executor = AgentActionExecutor(s.db);
    final prep = await executor.prepare(_action('config.update', {
      'changes': [
        {'do': 'recurring.delete', 'rule': '房租'},
      ],
    }));
    expect(prep.summary, '调整周期记账（1 项）');
    expect(prep.preview, '不影响已有账单。');
    expect(prep.canUndo, isFalse);
    expect(prep.warning, isNotEmpty);
    expect(prep.diff.single.label, '删除周期记账');
    expect(prep.diff.single.before, '房租 · 每月 1 日 · ¥3,000.00');
    expect(prep.diff.single.after, '删除');
    final exec = await executor.execute(prep);
    expect(exec.undo, isEmpty);
    expect(await ruleRepo.getRules(), isEmpty);
    expect((await BillRepository(s.db).getBill(billId))?.id, billId);
  });

  test('savings 新建、修改：预演不改库，执行后生效，撤销还原；删除不可撤销', () async {
    final s = await _setup();
    addTearDown(s.db.close);
    final savingsRepo = SavingsRepository(s.db);
    final goalId = await savingsRepo.createGoal(
      ledgerId: s.ledgerId,
      name: '旅行',
      targetAmountCents: 1000000,
      deadline: DateTime(2027, 6, 1),
      note: '去海边',
    );
    final changes = [
      {
        'do': 'savings.add',
        'name': '换电脑',
        'target_cents': 800000,
        'deadline': '2027-12-31',
        'note': '年底前',
      },
      {
        'do': 'savings.update',
        'goal': '旅行',
        'name': '旅行基金',
        'target_cents': 2000000,
        'deadline': '',
        'note': '改备注',
      },
    ];
    final executor = AgentActionExecutor(s.db);
    final before = await _snapshot(s.db);
    final prep = await executor.prepare(_action('config.update', {'changes': changes}));
    expect(await _snapshot(s.db), before, reason: '预演不能改库');
    expect(prep.summary, '调整存钱计划（2 项）');
    expect(prep.preview, '不影响已有账单。');
    expect(prep.canUndo, isTrue);
    expect(prep.diff[0].label, '新建存钱目标');
    expect(prep.diff[0].before, '');
    expect(prep.diff[0].after, '换电脑 ¥8,000.00 · 截止 2027-12-31');
    expect(prep.diff[1].label, '修改存钱目标');
    expect(prep.diff[1].before, '旅行 ¥10,000.00 · 截止 2027-06-01');
    expect(prep.diff[1].after, '旅行基金 ¥20,000.00');

    final exec = await executor.execute(prep);
    expect(exec.cardSummary, '已完成 2 项调整');
    var details = await savingsRepo.getGoalDetails();
    expect(details.map((d) => d.goal.name).toSet(), {'旅行基金', '换电脑'});
    final renamed = details.firstWhere((d) => d.goal.id == goalId).goal;
    expect(renamed.targetAmount, 2000000);
    expect(renamed.deadline, isNull);
    expect(renamed.note, '改备注');
    final laptop = details.firstWhere((d) => d.goal.name == '换电脑').goal;
    expect(laptop.targetAmount, 800000);
    expect(laptop.deadline, DateTime(2027, 12, 31));
    expect(laptop.note, '年底前');

    final undoText = await executor.undo(exec.undo);
    expect(undoText, '已撤销 2 项');
    details = await savingsRepo.getGoalDetails();
    expect(details.length, 1);
    expect(details.single.goal.id, goalId);
    expect(details.single.goal.name, '旅行');
    expect(details.single.goal.targetAmount, 1000000);
    expect(details.single.goal.deadline, DateTime(2027, 6, 1));
    expect(details.single.goal.note, '去海边');

    // 删除目标连同流水一起软删除，不可撤销。
    await savingsRepo.addEntry(
      goalId: goalId,
      amountCents: 50000,
      occurredAt: DateTime(2026, 12, 2),
    );
    final prepDel = await executor.prepare(_action('config.update', {
      'changes': [
        {'do': 'savings.delete', 'goal': '旅行'},
      ],
    }));
    expect(prepDel.summary, '调整存钱计划（1 项）');
    expect(prepDel.canUndo, isFalse);
    expect(prepDel.warning, isNotEmpty);
    expect(prepDel.diff.single.label, '删除存钱目标');
    expect(prepDel.diff.single.before, '旅行 ¥10,000.00 · 截止 2027-06-01');
    expect(prepDel.diff.single.after, '删除');
    final execDel = await executor.execute(prepDel);
    expect(execDel.undo, isEmpty);
    expect(await savingsRepo.getGoalDetails(), isEmpty);
    final allEntries = await s.db.select(s.db.savingsEntries).get();
    expect(allEntries.where((e) => e.deletedAt == null), isEmpty);
  });

  test('物品类型和物品的新建、改名：预演不改库，执行后生效，撤销还原', () async {
    final s = await _setup();
    addTearDown(s.db.close);
    final itemRepo = ItemRepository(s.db);
    final diaper = await itemRepo.createType(ledgerId: s.ledgerId, name: '纸尿裤');
    await itemRepo.createType(ledgerId: s.ledgerId, name: '奶瓶');
    final itemId = await itemRepo.createItem(
      ledgerId: s.ledgerId,
      typeId: diaper,
      name: '好奇纸尿裤',
      brand: '好奇',
      quantity: 20,
      totalCostCents: 2000,
      purchasedAt: DateTime(2026, 12, 1),
    );
    final changes = [
      {'do': 'item_type.add', 'name': '玩具'},
      {'do': 'item_type.rename', 'type': '奶瓶', 'name': '奶嘴瓶'},
      {'do': 'item.rename', 'item': '好奇纸尿裤', 'name': '好奇小森林'},
    ];
    final executor = AgentActionExecutor(s.db);
    final before = await _snapshot(s.db);
    final prep = await executor.prepare(_action('config.update', {'changes': changes}));
    expect(await _snapshot(s.db), before, reason: '预演不能改库');
    expect(prep.summary, '调整物品（3 项）');
    expect(prep.preview, '不影响已有账单。');
    expect(prep.canUndo, isTrue);
    expect(prep.warning, isEmpty);
    expect(prep.diff[0].label, '新建物品类型');
    expect(prep.diff[0].before, '');
    expect(prep.diff[0].after, '玩具');
    expect(prep.diff[1].label, '物品类型改名');
    expect(prep.diff[1].before, '奶瓶');
    expect(prep.diff[1].after, '奶嘴瓶');
    expect(prep.diff[2].label, '物品改名');
    expect(prep.diff[2].before, '好奇纸尿裤');
    expect(prep.diff[2].after, '好奇小森林');

    final exec = await executor.execute(prep);
    expect(exec.cardSummary, '已完成 3 项调整');
    var types = await itemRepo.getTypes();
    expect(types.map((t) => t.name).toSet(), {'纸尿裤', '奶嘴瓶', '玩具'});
    var detail = (await itemRepo.getItemDetail(itemId))!;
    expect(detail.item.name, '好奇小森林');
    expect(detail.item.brand, '好奇');
    expect(detail.item.quantity, 20);
    expect(detail.item.totalCost, 2000);
    expect(detail.logs.length, 1);

    final undoText = await executor.undo(exec.undo);
    expect(undoText, '已撤销 3 项');
    types = await itemRepo.getTypes();
    expect(types.map((t) => t.name).toSet(), {'纸尿裤', '奶瓶'});
    detail = (await itemRepo.getItemDetail(itemId))!;
    expect(detail.item.name, '好奇纸尿裤');
  });

  test('物品类型和物品删除：预演不改库，执行后生效，不可撤销', () async {
    final s = await _setup();
    addTearDown(s.db.close);
    final itemRepo = ItemRepository(s.db);
    final toy = await itemRepo.createType(ledgerId: s.ledgerId, name: '玩具');
    await itemRepo.createType(ledgerId: s.ledgerId, name: '空类型');
    final toyItem = await itemRepo.createItem(
      ledgerId: s.ledgerId,
      typeId: toy,
      name: '积木',
      purchasedAt: DateTime(2026, 12, 1),
    );
    final changes = [
      {'do': 'item_type.delete', 'type': '玩具'},
      {'do': 'item_type.delete', 'type': '空类型'},
      {'do': 'item.delete', 'item': '积木'},
    ];
    final executor = AgentActionExecutor(s.db);
    final before = await _snapshot(s.db);
    final prep = await executor.prepare(_action('config.update', {'changes': changes}));
    expect(await _snapshot(s.db), before, reason: '预演不能改库');
    expect(prep.summary, '调整物品（3 项）');
    expect(prep.canUndo, isFalse);
    expect(prep.warning, isNotEmpty);
    expect(prep.diff[0].label, '删除物品类型');
    expect(prep.diff[0].before, '玩具（1 个物品）');
    expect(prep.diff[0].after, '物品变成未分类');
    expect(prep.diff[1].label, '删除物品类型');
    expect(prep.diff[1].before, '空类型');
    expect(prep.diff[1].after, '删除');
    expect(prep.diff[2].label, '删除物品');
    expect(prep.diff[2].before, '积木');
    expect(prep.diff[2].after, '删除');

    final exec = await executor.execute(prep);
    expect(exec.undo, isEmpty);
    expect((await itemRepo.getTypes()).any((t) => t.name == '玩具' || t.name == '空类型'), isFalse);
    expect(await itemRepo.getItemDetail(toyItem), isNull);
    final logs = await s.db.select(s.db.itemLogs).get();
    expect(logs.where((l) => l.itemId == toyItem).every((l) => l.deletedAt != null), isTrue);
  });

  test('撤销时已经用了的新建周期规则、存钱目标、物品类型不删，并说明有几项没动', () async {
    final s = await _setup();
    addTearDown(s.db.close);
    final executor = AgentActionExecutor(s.db);
    final changes = [
      {
        'do': 'recurring.add',
        'title': '临时周期',
        'amount_cents': 1000,
        'type': 'expense',
        'frequency': 'monthly',
        'start_date': '2027-01-01',
      },
      {'do': 'savings.add', 'name': '临时目标', 'target_cents': 10000},
      {'do': 'item_type.add', 'name': '临时类型'},
      {'do': 'category.rename', 'category': '餐饮/奶茶', 'name': '饮品'},
    ];
    final prep = await executor.prepare(_action('config.update', {'changes': changes}));
    final exec = await executor.execute(prep);

    final ruleRepo = RecurringRepository(s.db);
    final rule = (await ruleRepo.getRules()).firstWhere((r) => r.title == '临时周期');
    await _createBill(
      s.db,
      ledgerId: s.ledgerId,
      categoryId: s.dining.id,
      accountId: s.wechat.id,
      recurringRuleId: rule.id,
    );
    final savingsRepo = SavingsRepository(s.db);
    final goal = (await savingsRepo.getGoalDetails())
        .firstWhere((d) => d.goal.name == '临时目标')
        .goal;
    await savingsRepo.addEntry(
      goalId: goal.id,
      amountCents: 100,
      occurredAt: DateTime(2026, 12, 2),
    );
    final itemRepo = ItemRepository(s.db);
    final type = (await itemRepo.getTypes()).firstWhere((t) => t.name == '临时类型');
    await itemRepo.createItem(
      ledgerId: s.ledgerId,
      typeId: type.id,
      name: '临时物品',
      purchasedAt: DateTime(2026, 12, 2),
    );

    final text = await executor.undo(exec.undo);
    expect(text, '已撤销 1 项，3 项后来已经在用，没有动');

    expect((await ruleRepo.getRules()).any((r) => r.id == rule.id), isTrue);
    expect((await savingsRepo.getGoalDetails()).any((d) => d.goal.id == goal.id), isTrue);
    expect((await itemRepo.getTypes()).any((t) => t.id == type.id), isTrue);
    final cats = await CategoryRepository(s.db).getCategories(includeHidden: true);
    expect(cats.any((c) => c.name == '奶茶' && c.parentId == s.dining.id), isTrue);
    expect(cats.any((c) => c.name == '饮品' && c.parentId == s.dining.id), isFalse);
  });

  test('新 change 找不到、重名时报第 N 条，整批不生效', () async {
    final s = await _setup();
    addTearDown(s.db.close);
    final ruleRepo = RecurringRepository(s.db);
    for (var i = 0; i < 2; i++) {
      await ruleRepo.createRule(
        ledgerId: s.ledgerId,
        frequency: RecurringFrequency.monthly,
        startDate: DateTime(2027, 1, 1),
        type: BillType.expense,
        amountCents: 1000,
        title: '重复规则',
      );
    }
    final savingsRepo = SavingsRepository(s.db);
    for (var i = 0; i < 2; i++) {
      await savingsRepo.createGoal(
        ledgerId: s.ledgerId,
        name: '重复目标',
        targetAmountCents: 10000,
      );
    }
    final itemRepo = ItemRepository(s.db);
    for (var i = 0; i < 2; i++) {
      await itemRepo.createItem(
        ledgerId: s.ledgerId,
        name: '重复物品',
        purchasedAt: DateTime(2026, 12, 1),
      );
    }
    await itemRepo.createType(ledgerId: s.ledgerId, name: '已有类型');

    final executor = AgentActionExecutor(s.db);
    final before = await _snapshot(s.db);
    Future<void> expectError(List<Map<String, dynamic>> changes, String message) async {
      AgentActionException? error;
      try {
        await executor.prepare(_action('config.update', {'changes': changes}));
        fail('应该报错：$message');
      } on AgentActionException catch (e) {
        error = e;
      }
      expect(error.message, contains('第 2 条'));
      expect(error.message, contains(message));
      expect(await _snapshot(s.db), before, reason: '失败时整批不能生效');
    }

    await expectError([
      {'do': 'category.add', 'name': '临时A'},
      {'do': 'recurring.pause', 'rule': '重复规则', 'paused': true},
    ], '有 2 条叫「重复规则」的周期记账');
    await expectError([
      {'do': 'category.add', 'name': '临时B'},
      {'do': 'savings.update', 'goal': '重复目标', 'target_cents': 20000},
    ], '有 2 个叫「重复目标」的存钱目标');
    await expectError([
      {'do': 'category.add', 'name': '临时C'},
      {'do': 'item.rename', 'item': '重复物品', 'name': '新名字'},
    ], '有 2 个叫「重复物品」的物品');
    await expectError([
      {'do': 'category.add', 'name': '临时D'},
      {'do': 'recurring.update', 'rule': '不存在', 'amount_cents': 1000},
    ], '找不到周期记账「不存在」');
    await expectError([
      {'do': 'category.add', 'name': '临时E'},
      {'do': 'savings.delete', 'goal': '不存在'},
    ], '找不到存钱目标「不存在」');
    await expectError([
      {'do': 'category.add', 'name': '临时F'},
      {'do': 'item.delete', 'item': '不存在'},
    ], '找不到物品「不存在」');
    await expectError([
      {'do': 'category.add', 'name': '临时G'},
      {'do': 'item_type.rename', 'type': '不存在', 'name': '新类型'},
    ], '找不到物品类型「不存在」');
    await expectError([
      {'do': 'category.add', 'name': '临时H'},
      {'do': 'item_type.add', 'name': '已有类型'},
    ], '已存在同名类型「已有类型」');

    // 预算找不到分类 / 预算不存在。
    await expectError([
      {'do': 'category.add', 'name': '临时I'},
      {'do': 'budget.delete', 'period': 'monthly', 'category': '不存在'},
    ], '找不到分类「不存在」');
    await expectError([
      {'do': 'category.add', 'name': '临时J'},
      {'do': 'budget.delete', 'period': 'monthly', 'category': ''},
    ], '找不到月度总预算');
  });

  test('同一批混合分类、标签、账户和新的 change 一起执行', () async {
    final s = await _setup();
    addTearDown(s.db.close);
    final budgetRepo = BudgetRepository(s.db);
    await budgetRepo.createBudget(
      ledgerId: s.ledgerId,
      period: BudgetPeriod.monthly,
      amountCents: 300000,
    );
    final itemRepo = ItemRepository(s.db);
    await itemRepo.createItem(
      ledgerId: s.ledgerId,
      name: '旧物品',
      purchasedAt: DateTime(2026, 12, 1),
    );
    final changes = [
      {'do': 'category.add', 'name': '礼物'},
      {'do': 'tag.add', 'name': '新标签'},
      {'do': 'account.add', 'name': '新账户', 'kind': 'cash'},
      {'do': 'budget.delete', 'period': 'monthly', 'category': ''},
      {
        'do': 'recurring.add',
        'title': '新周期',
        'amount_cents': 5000,
        'type': 'expense',
        'frequency': 'weekly',
        'start_date': '2027-01-03',
        'account': '现金',
      },
      {'do': 'savings.add', 'name': '新目标', 'target_cents': 10000},
      {'do': 'item_type.add', 'name': '新类型'},
      {'do': 'item.rename', 'item': '旧物品', 'name': '新物品'},
    ];
    final executor = AgentActionExecutor(s.db);
    final prep = await executor.prepare(_action('config.update', {'changes': changes}));
    expect(prep.summary, '调整分类、标签、账户、预算、周期记账、存钱计划和物品（8 项）');
    expect(prep.preview, '不影响已有账单。');
    expect(prep.canUndo, isFalse);
    expect(prep.warning, isNotEmpty);
    final exec = await executor.execute(prep);
    expect(exec.cardSummary, '已完成 8 项调整');
    expect(exec.undo, isEmpty);

    final cats = await CategoryRepository(s.db).getCategories(includeHidden: true);
    expect(cats.any((c) => c.name == '礼物'), isTrue);
    expect((await TagRepository(s.db).getTags()).any((t) => t.name == '新标签'), isTrue);
    expect((await AccountRepository(s.db).getAccounts()).any((a) => a.name == '新账户'), isTrue);
    expect(await budgetRepo.getBudgets(), isEmpty);
    final rules = await RecurringRepository(s.db).getRules();
    expect(rules.single.title, '新周期');
    expect(rules.single.amount, 5000);
    expect(rules.single.account, '现金');
    final goals = await SavingsRepository(s.db).getGoalDetails();
    expect(goals.single.goal.name, '新目标');
    expect((await itemRepo.getTypes()).any((t) => t.name == '新类型'), isTrue);
    final items = await itemRepo.getItemDetails();
    expect(items.single.item.name, '新物品');
  });

  group('仓库：CategoryRepository.moveCategory', () {
    test('移动、升级、排到最后，以及各种拒绝规则', () async {
      final s = await _setup();
      addTearDown(s.db.close);
      final repo = CategoryRepository(s.db);
      final before = await _categoryByName(s.db, '奶茶', parentId: s.dining.id);
      final oldRev = before.rev;

      await repo.moveCategory(id: before.id, parentId: s.shopping.id);
      var moved = await _categoryByName(s.db, '奶茶', parentId: s.shopping.id);
      expect(moved.rev, oldRev + 1);
      final siblings = await repo.getChildCategories(s.shopping.id);
      expect(siblings.last.id, moved.id, reason: '移到新位置后排在最后');

      // 已经在同一个上级下：什么都不改。
      await repo.moveCategory(id: moved.id, parentId: s.shopping.id);
      moved = await _categoryByName(s.db, '奶茶', parentId: s.shopping.id);
      expect(moved.rev, oldRev + 1);

      // 升为一级。
      await repo.moveCategory(id: moved.id, parentId: null);
      final top = await _categoryByName(s.db, '奶茶', expectParentNull: true);
      expect(top.parentId, isNull);
      final tops = await repo.getTopCategories();
      expect(tops.last.id, top.id);

      // 有子分类的一级分类不能再挂到别的分类下。
      await expectLater(repo.moveCategory(id: s.dining.id, parentId: s.shopping.id), throwsStateError);
      // 不能挂到自己下面。
      await expectLater(repo.moveCategory(id: s.dining.id, parentId: s.dining.id), throwsArgumentError);
      // 目标不存在。
      await expectLater(repo.moveCategory(id: s.meal.id, parentId: 999999), throwsStateError);
      // 不同收支类型。
      final incomeTop = await repo.createCategory(
        ledgerId: s.ledgerId,
        name: '副业',
        kind: CategoryKind.income,
      );
      await expectLater(repo.moveCategory(id: s.meal.id, parentId: incomeTop), throwsArgumentError);
      // 同级重名。
      await repo.createCategory(ledgerId: s.ledgerId, name: '正餐', parentId: s.entertainment.id);
      await expectLater(
        repo.moveCategory(id: s.meal.id, parentId: s.entertainment.id),
        throwsStateError,
      );
      // 二级分类上限。
      final full = await repo.createCategory(ledgerId: s.ledgerId, name: '满员', kind: CategoryKind.expense);
      for (var i = 1; i <= maxChildCategories; i++) {
        await repo.createCategory(ledgerId: s.ledgerId, name: '满$i', parentId: full);
      }
      await expectLater(repo.moveCategory(id: s.meal.id, parentId: full), throwsStateError);
      // 收入分类之间也能移动。
      final salary = await _categoryByName(s.db, '工资', kind: CategoryKind.income, expectParentNull: true);
      final monthly = await _categoryByName(s.db, '月薪', parentId: salary.id, kind: CategoryKind.income);
      final finance = await _categoryByName(s.db, '理财', kind: CategoryKind.income, expectParentNull: true);
      await repo.moveCategory(id: monthly.id, parentId: finance.id);
      final movedMonthly = await repo.getCategories(kind: CategoryKind.income);
      expect(movedMonthly.firstWhere((c) => c.id == monthly.id).parentId, finance.id);
      expect((await repo.getCategories(kind: CategoryKind.expense)).any((c) => c.id == monthly.id), isFalse);
      expect((await repo.getCategories(kind: CategoryKind.expense)).firstWhere((c) => c.id == s.dining.id).rev, s.dining.rev);
    });
  });

  group('仓库：TagRepository.mergeTag', () {
    test('合并标签：不重复加关联，软删除旧标签及关联，返回受影响的账单数', () async {
      final s = await _setup();
      addTearDown(s.db.close);
      final repo = TagRepository(s.db);
      final oldTop = await repo.createTag(ledgerId: s.ledgerId, name: '旧');
      final oldChild = await repo.createTag(ledgerId: s.ledgerId, name: '子', parentId: oldTop);
      final target = await repo.createTag(ledgerId: s.ledgerId, name: '新');
      final b1 = await _createBill(s.db, ledgerId: s.ledgerId, categoryId: s.milkTea.id, accountId: s.wechat.id, tagIds: [oldTop, target]);
      final b2 = await _createBill(s.db, ledgerId: s.ledgerId, categoryId: s.milkTea.id, accountId: s.wechat.id, tagIds: [oldTop, oldChild]);
      final b3 = await _createBill(s.db, ledgerId: s.ledgerId, categoryId: s.milkTea.id, accountId: s.wechat.id, tagIds: [target]);
      final b1Rev = (await BillRepository(s.db).getBill(b1))!.rev;
      final b3Rev = (await BillRepository(s.db).getBill(b3))!.rev;
      final targetBefore = (await repo.getTags()).firstWhere((t) => t.id == target);

      final affected = await repo.mergeTag(fromId: oldTop, toId: target);
      expect(affected, 2);
      final tags = await repo.getTags();
      expect(tags.any((t) => t.id == oldTop || t.id == oldChild), isFalse);
      expect(tags.any((t) => t.id == target), isTrue);
      for (final billId in [b1, b2, b3]) {
        expect((await repo.getTagsForBill(billId)).map((t) => t.id).toSet(), {target});
      }
      expect((await repo.getTagsForBill(b1)).single.rev, targetBefore.rev);

      final links = await _activeTagLinks(s.db);
      expect(links.where((l) => l.tagId == target).length, 3);
      expect(links.where((l) => l.billId == b1 && l.tagId == target).length, 1);
      expect(links.where((l) => l.tagId == oldTop || l.tagId == oldChild), isEmpty);
      expect((await BillRepository(s.db).getBill(b1))!.rev, b1Rev + 1);
      expect((await BillRepository(s.db).getBill(b3))!.rev, b3Rev, reason: '本来就有新标签的账单不用动');

      // 软删除的标签和关联都带 rev。
      final allTags = await s.db.select(s.db.tags).get();
      for (final id in [oldTop, oldChild]) {
        final row = allTags.firstWhere((t) => t.id == id);
        expect(row.deletedAt, isNotNull);
        expect(row.rev, greaterThan(1));
      }
      final allLinks = await s.db.select(s.db.billTags).get();
      expect(allLinks.where((l) => l.tagId == oldTop || l.tagId == oldChild).every((l) => l.deletedAt != null), isTrue);

      // 拒绝情况。
      final otherParent = await repo.createTag(ledgerId: s.ledgerId, name: '父');
      final otherChild = await repo.createTag(ledgerId: s.ledgerId, name: '儿', parentId: otherParent);
      await expectLater(repo.mergeTag(fromId: target, toId: target), throwsArgumentError);
      await expectLater(repo.mergeTag(fromId: 999999, toId: target), throwsStateError);
      await expectLater(repo.mergeTag(fromId: target, toId: 999999), throwsStateError);
      await expectLater(repo.mergeTag(fromId: otherParent, toId: otherChild), throwsArgumentError);
    });
  });

  group('仓库：ItemRepository.renameItem', () {
    test('只改名字，保留其他字段和日志，空名和不存在报错', () async {
      final s = await _setup();
      addTearDown(s.db.close);
      final repo = ItemRepository(s.db);
      final typeId = await repo.createType(ledgerId: s.ledgerId, name: '纸尿裤');
      final id = await repo.createItem(
        ledgerId: s.ledgerId,
        typeId: typeId,
        name: '好奇纸尿裤',
        brand: '好奇',
        quantity: 20,
        totalCostCents: 2000,
        purchasedAt: DateTime(2026, 12, 1),
      );
      final before = (await repo.getItemDetail(id))!;
      await repo.renameItem(id, '  好奇小森林  ');
      final after = (await repo.getItemDetail(id))!;
      expect(after.item.name, '好奇小森林');
      expect(after.item.brand, before.item.brand);
      expect(after.item.quantity, before.item.quantity);
      expect(after.item.totalCost, before.item.totalCost);
      expect(after.item.typeId, typeId);
      expect(after.item.rev, before.item.rev + 1);
      expect(after.logs.length, before.logs.length);
      expect(after.logs.single.kind, 'create');

      await expectLater(repo.renameItem(id, '   '), throwsArgumentError);
      await expectLater(repo.renameItem(999999, '不存在'), throwsStateError);
      await repo.deleteItem(id);
      await expectLater(repo.renameItem(id, '已删除'), throwsStateError);
    });
  });
}
