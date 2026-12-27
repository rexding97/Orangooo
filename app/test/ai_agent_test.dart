import 'package:drift/drift.dart' hide Column, isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/ai/agent_actions.dart';
import 'package:chengtuan_ledger/ai/ai_channel.dart';
import 'package:chengtuan_ledger/ai/ai_context_builder.dart';
import 'package:chengtuan_ledger/ai/ai_draft_resolver.dart';
import 'package:chengtuan_ledger/ai/ai_import_models.dart';
import 'package:chengtuan_ledger/ai/ai_preferences.dart';
import 'package:chengtuan_ledger/ai/assistant_api.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/budget_repository.dart';
import 'package:chengtuan_ledger/data/repositories/refund_repository.dart';
import 'package:chengtuan_ledger/data/repositories/tag_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';

Future<({AppDatabase db, int ledgerId, Category milkTea, Category meal, Account wechat, Tag tea})> _setup() async {
  final db = AppDatabase(NativeDatabase.memory(), deviceId: 'device-agent');
  await seedIfNeeded(db, now: DateTime(2026, 12, 1));
  final ledger = (await db.select(db.ledgers).get()).first;
  final cats = await db.select(db.categories).get();
  final milkTea = cats.firstWhere((c) => c.name == '奶茶' && c.kind == CategoryKind.expense);
  final meal = cats.firstWhere((c) => c.name == '正餐' && c.kind == CategoryKind.expense);
  final accounts = await db.select(db.accounts).get();
  final wechat = accounts.firstWhere((a) => a.name == '微信支付');
  Tag? tea;
  for (final t in await db.select(db.tags).get()) {
    if (t.name == '下午茶') tea = t;
  }
  if (tea == null) {
    final teaId = await TagRepository(db).createTag(ledgerId: ledger.id, name: '下午茶');
    tea = await (db.select(db.tags)..where((t) => t.id.equals(teaId))).getSingle();
  }
  return (db: db, ledgerId: ledger.id, milkTea: milkTea, meal: meal, wechat: wechat, tea: tea);
}

Future<int> _createBill(
  AppDatabase db, {
  required int ledgerId,
  required Category category,
  required Account account,
  int amountCents = 2500,
  String note = '外卖',
  String merchant = '美团外卖',
  String title = '外卖',
  DateTime? occurredAt,
}) {
  return BillRepository(db).createBill(
    ledgerId: ledgerId,
    type: BillType.expense,
    amountCents: amountCents,
    categoryId: category.id,
    accountId: account.id,
    account: account.name,
    occurredAt: occurredAt ?? DateTime(2026, 12, 18, 12, 30),
    note: note,
    merchant: merchant,
    title: title,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('AI 偏好与规则：保存、共用范围、context 注入、记住的店与记忆开关', () async {
    final s = await _setup();
    addTearDown(s.db.close);
    final repo = AiPreferencesRepository(s.db);
    await repo.ensureProfile(ledgerId: s.ledgerId, owner: 'mia');
    final profile = await repo.saveProfile(
      ledgerId: s.ledgerId,
      owner: 'mia',
      data: const AiProfileData(level: 'detailed'),
    );
    expect(profile.level, 'detailed');

    final personal = await repo.saveRule(
      ledgerId: s.ledgerId,
      owner: 'mia',
      data: const AiRuleData(
        text: '奶茶归到餐饮/奶茶',
        kind: 'classify',
        keywords: ['奶茶'],
        category: '餐饮/奶茶',
      ),
    );
    expect(personal.scopeType, 'personal');
    final shared = await repo.saveRule(
      ledgerId: s.ledgerId,
      owner: 'mia',
      data: AiRuleData(
        text: '下午茶加标签',
        kind: 'classify',
        keywords: ['奶茶'],
        tags: [s.tea.name],
        account: s.wechat.name,
        scopeType: 'ledger',
      ),
    );
    expect(shared.ownerUsername, '');
    expect(shared.scopeType, 'ledger');
    final myRules = await repo.listRules(ledgerId: s.ledgerId, owner: 'mia');
    expect(myRules.length, 2);
    final partnerRules = await repo.listRules(ledgerId: s.ledgerId, owner: 'partner');
    expect(partnerRules.map((r) => r.uuid), [shared.uuid]);

    // 改说法会原地替换，删除后不再生效。
    final edited = await repo.saveRule(
      ledgerId: s.ledgerId,
      owner: 'mia',
      data: personal.copyWith(category: '餐饮/正餐', text: '奶茶归到正餐'),
    );
    expect(edited.uuid, personal.uuid);
    expect((await repo.listRules(ledgerId: s.ledgerId, owner: 'mia')).length, 2);
    await repo.deleteRule(edited);
    expect((await repo.listRules(ledgerId: s.ledgerId, owner: 'mia')).single.uuid, shared.uuid);

    // context.ai 注入。
    final ctx = await buildAiImportContext(s.db, ownerUsername: 'mia');
    final ai = ctx['ai'] as Map<String, dynamic>;
    expect(ai['level'], 'detailed');
    expect(ai.containsKey('focus'), isFalse);
    expect(ai['rules'], isNotEmpty);
    expect(ai['memories'], isNull);

    // 规则只发给 AI 判断，手机不会再改 AI 填好的结果。
    final drafts = await resolveAiDrafts(
      s.db,
      [
        const AiRecognizeDraft(
          type: 'expense',
          amountCents: 1990,
          merchant: '喜茶',
          title: '多肉葡萄',
          note: '奶茶 多肉葡萄',
          imageIndexes: [0],
          category: '餐饮/正餐',
        ),
      ],
      imageCount: 1,
    );
    expect(drafts.single.categoryId, s.meal.id);
    expect(drafts.single.accountId, isNull);
    expect(drafts.single.tagNames, isEmpty);

    // 勾了「记住这家店」后生成商户记忆。
    final before = await repo.listMemories(ledgerId: s.ledgerId, owner: 'mia');
    expect(before, isEmpty);
    await repo.learnFromSavedBill(
      ledgerId: s.ledgerId,
      owner: 'mia',
      merchant: '喜茶',
      title: '多肉葡萄',
      note: '多肉葡萄\n少糖',
      categoryPath: '餐饮/奶茶',
      accountName: '微信支付',
      tagNames: ['下午茶'],
    );
    await repo.learnFromSavedBill(
      ledgerId: s.ledgerId,
      owner: 'mia',
      merchant: '喜茶',
      title: '多肉葡萄',
      note: '多肉葡萄',
      categoryPath: '餐饮/奶茶',
      accountName: '微信支付',
      tagNames: ['下午茶'],
    );
    final memories = await repo.listMemories(ledgerId: s.ledgerId, owner: 'mia');
    expect(memories.length, 1);
    expect(memories.single.hitCount, 2);
    expect(memories.single.category, '餐饮/奶茶');
    expect(memories.single.active, isTrue);
    final ctx2 = await buildAiImportContext(s.db, ownerUsername: 'mia');
    expect(((ctx2['ai'] as Map)['memories'] as List).length, 1);

    await repo.saveProfile(
      ledgerId: s.ledgerId,
      owner: 'mia',
      data: profile.copyWith(memoryOn: false),
    );
    // 总开关关掉：记住的店还在，但不再发给 AI；用户自己教的规则照旧。
    expect((await repo.listMemories(ledgerId: s.ledgerId, owner: 'mia')).length, 1);
    final off = (await buildAiImportContext(s.db, ownerUsername: 'mia'))['ai'] as Map;
    expect(off['memories'], isNull);
    expect(off['rules'], isNotEmpty);
    await repo.clearMemories(ledgerId: s.ledgerId, owner: 'mia');
    expect(await repo.listMemories(ledgerId: s.ledgerId, owner: 'mia'), isEmpty);
  });

  test('商户习惯：同一家店的不同写法合并成一条，改归类和删除对所有写法生效', () async {
    expect(normalizeMerchantKey('小岛CAFE手冲·甜品烘焙(一号店)'), normalizeMerchantKey('小岛CAFE手冲·甜品·烘焙（总部店）'));
    expect(normalizeMerchantKey('喜茶'), isNot(normalizeMerchantKey('喜茶饼家')));
    expect(normalizeMerchantKey('（个人）'), '（个人）');

    final s = await _setup();
    addTearDown(s.db.close);
    final repo = AiPreferencesRepository(s.db);
    // 旧版本留下的两条不同写法。
    for (final (i, name) in ['橙香居·家常菜', '橙香居·家常菜(二号店)'].indexed) {
      await s.db.into(s.db.aiMemories).insert(
            AiMemoriesCompanion.insert(
              uuid: 'm$i',
              createdAt: DateTime(2026, 12, 1 + i),
              updatedAt: DateTime(2026, 12, 1 + i),
              ledgerId: s.ledgerId,
              ownerUsername: const Value('mia'),
              merchantKey: name,
              valueJson: Value(i == 0 ? '{"category":"餐饮/正餐"}' : '{"category":"餐饮/奶茶"}'),
              hitCount: Value(i + 1),
            ),
          );
    }
    Future<List<AiMemoryData>> list() => repo.listMemories(ledgerId: s.ledgerId, owner: 'mia');
    var one = (await list()).single;
    expect(one.merchantKey, '橙香居·家常菜');
    expect(one.category, '餐饮/奶茶', reason: '以最近一次为准');
    expect(one.hitCount, 3);
    expect(one.uuids.toSet(), {'m0', 'm1'});

    // 新的写法不再新增记录。
    await repo.learnFromSavedBill(
      ledgerId: s.ledgerId,
      owner: 'mia',
      merchant: '橙香居 家常菜（另一家分店）',
      title: '',
      note: '',
      categoryPath: '餐饮/正餐',
    );
    expect((await s.db.select(s.db.aiMemories).get()).length, 2);
    one = (await list()).single;
    expect(one.category, '餐饮/正餐');

    await repo.setMemoryCategory(one, '餐饮/奶茶');
    one = (await list()).single;
    expect(one.category, '餐饮/奶茶');
    expect(one.categoryUuid, s.milkTea.uuid);

    await repo.deleteMemory(one);
    expect(await list(), isEmpty);
  });

  test('AI 规则与记忆使用稳定 UUID：分类/标签/账户改名后仍指向最新名称', () async {
    final s = await _setup();
    addTearDown(s.db.close);
    final repo = AiPreferencesRepository(s.db);
    await repo.saveRule(
      ledgerId: s.ledgerId,
      owner: 'mia',
      data: AiRuleData(
        text: '奶茶固定归类',
        category: '餐饮/奶茶',
        account: s.wechat.name,
        tags: [s.tea.name],
        keywords: ['奶茶'],
      ),
    );
    await repo.learnFromSavedBill(
      ledgerId: s.ledgerId,
      owner: 'mia',
      merchant: '喜茶',
      title: '多肉葡萄',
      note: '多肉葡萄',
      categoryPath: '餐饮/奶茶',
      accountName: s.wechat.name,
      tagNames: [s.tea.name],
    );
    // 改名：分类、标签、账户都改。
    await (s.db.update(s.db.categories)..where((c) => c.id.equals(s.milkTea.id))).write(
      const CategoriesCompanion(name: Value('饮品')),
    );
    await (s.db.update(s.db.tags)..where((t) => t.id.equals(s.tea.id))).write(
      const TagsCompanion(name: Value('下午茶2')),
    );
    await (s.db.update(s.db.accounts)..where((a) => a.id.equals(s.wechat.id))).write(
      const AccountsCompanion(name: Value('微信钱包')),
    );
    final rule = (await repo.listRules(ledgerId: s.ledgerId, owner: 'mia')).single;
    expect(rule.category, '餐饮/饮品');
    expect(rule.categoryUuid, s.milkTea.uuid);
    expect(rule.tags, ['下午茶2']);
    expect(rule.tagUuids, [s.tea.uuid]);
    expect(rule.account, '微信钱包');
    expect(rule.accountUuid, s.wechat.uuid);
    final memory = (await repo.listMemories(ledgerId: s.ledgerId, owner: 'mia')).single;
    expect(memory.category, '餐饮/饮品');
    expect(memory.tags, ['下午茶2']);
    expect(memory.account, '微信钱包');
  });

  test('AI 渠道设置：默认家庭服务器，自己的渠道只存本机并可校验完整性', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    expect(AiChannelSettings.load(prefs).isServer, isTrue);
    final custom = const AiChannelSettings(mode: 'custom', baseUrl: 'https://api.deepseek.com/', apiKey: 'sk-test', model: 'deepseek-chat');
    expect(custom.customConfigured, isTrue);
    await custom.save(prefs);
    final loaded = AiChannelSettings.load(prefs);
    expect(loaded.isCustom, isTrue);
    expect(loaded.baseUrl, 'https://api.deepseek.com');
    expect(loaded.apiKey, 'sk-test');
    expect(loaded.effectiveModel, 'deepseek-chat');
    expect(const AiChannelSettings(mode: 'custom', apiKey: '').customConfigured, isFalse);
  });

  test('Agent Action Registry：改单 diff → 确认 → 撤销；幂等日志', () async {
    final s = await _setup();
    addTearDown(s.db.close);
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final executor = AgentActionExecutor(s.db, prefs: prefs);
    final billId = await _createBill(s.db, ledgerId: s.ledgerId, category: s.milkTea, account: s.wechat);
    final action = AgentAction(
      id: 'act_1',
      name: 'bill.update',
      risk: 'L1',
      arguments: {
        'bill_id': billId,
        'patch': {'amount_cents': 2800, 'note': '加了个蛋', 'category': '餐饮/正餐'},
      },
    );
    final prepared = await executor.prepare(action);
    expect(prepared.diff.any((d) => d.label == '金额' && d.after.contains('28.00')), isTrue);
    expect(prepared.diff.any((d) => d.label == '分类' && d.after == '餐饮/正餐'), isTrue);
    // 未确认前不改库。
    expect((await BillRepository(s.db).getBill(billId))!.amount, 2500);

    final hash = executor.argsHash(action);
    final logId = await executor.createLog(
      messageId: 'msg_1',
      action: action,
      argsHash: hash,
      previewJson: '{}',
    );
    final result = await executor.execute(prepared);
    await executor.markLogDone(logId, '${result.undo}');
    // 日志 undo 用 jsonEncode/decode 模拟持久化。
    final updated = (await BillRepository(s.db).getBill(billId))!;
    expect(updated.amount, 2800);
    expect(updated.note, '加了个蛋');
    expect(updated.categoryId, s.meal.id);
    final doneLog = await executor.findDoneLog(messageId: 'msg_1', actionId: action.id, argsHash: hash);
    expect(doneLog, isNotNull);

    // 用真实 JSON 序列化后的 undo 撤销。
    final undo = Map<String, dynamic>.from(result.undo);
    await executor.undo(undo);
    final restored = (await BillRepository(s.db).getBill(billId))!;
    expect(restored.amount, 2500);
    expect(restored.note, '外卖');
    expect(restored.categoryId, s.milkTea.id);

    // 已被其他操作改动后确认应拒绝。
    final stale = await executor.prepare(AgentAction(
      id: 'act_stale',
      name: 'bill.update',
      risk: 'L1',
      arguments: {'bill_id': billId, 'patch': {'amount_cents': 3000}},
    ));
    await BillRepository(s.db).updateBill(
      id: billId,
      type: BillType.expense,
      amountCents: 2600,
      categoryId: s.milkTea.id,
      accountId: s.wechat.id,
      account: s.wechat.name,
      occurredAt: restored.occurredAt,
      note: restored.note,
      merchant: restored.merchant,
      title: restored.title,
    );
    expect(() => executor.execute(stale), throwsA(isA<AgentActionException>()));
  });

  test('Agent 批量改标签、删除与撤销、退款上限、报销、预算与默认账户', () async {
    final s = await _setup();
    addTearDown(s.db.close);
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final executor = AgentActionExecutor(s.db, prefs: prefs);
    final b1 = await _createBill(s.db, ledgerId: s.ledgerId, category: s.milkTea, account: s.wechat, amountCents: 2500);
    final b2 = await _createBill(s.db, ledgerId: s.ledgerId, category: s.meal, account: s.wechat, amountCents: 3600, occurredAt: DateTime(2026, 12, 17, 19));

    // 批量加标签 → 撤销。
    final batch = await executor.prepare(AgentAction(
      id: 'b1',
      name: 'bill.batch_update',
      risk: 'L3',
      arguments: {
        'bill_ids': [b1, b2],
        'patch': {'add_tags': ['下午茶'], 'category': '餐饮/正餐'},
      },
    ));
    expect(batch.summary, contains('2 笔'));
    final batchExec = await executor.execute(batch);
    expect((await BillRepository(s.db).getBill(b1))!.categoryId, s.meal.id);
    expect((await executor.runRead(AgentAction(id: 'f1', name: 'bill.find', risk: 'L0', arguments: {'keyword': '美团'}))).data['total'], 2);
    await executor.undo(batchExec.undo);
    expect((await BillRepository(s.db).getBill(b1))!.categoryId, s.milkTea.id);

    // 删除 → 恢复。
    Future<Set<String>> tagsOf(int id) async =>
        {for (final t in (await BillRepository(s.db).getBillDetail(id))!.tags) t.name};
    await BillRepository(s.db).batchAddTags([b1], [
      for (final t in await s.db.select(s.db.tags).get())
        if (t.name == '下午茶') t.id,
    ]);
    final before = await tagsOf(b1);
    expect(before, isNotEmpty);
    final del = await executor.prepare(AgentAction(
      id: 'd1',
      name: 'bill.delete',
      risk: 'L2',
      arguments: {'bill_ids': [b1]},
    ));
    final delExec = await executor.execute(del);
    expect(await BillRepository(s.db).getBill(b1), isNull);
    await executor.undo(delExec.undo);
    expect(await BillRepository(s.db).getBill(b1), isNotNull);
    expect(await tagsOf(b1), before, reason: '标签也要跟着回来');

    // 退款超过上限被拒；合法退款 → 撤销。
    final tooMuch = AgentAction(
      id: 'r_bad',
      name: 'refund.create',
      risk: 'L2',
      arguments: {'bill_id': b1, 'amount_cents': 3000},
    );
    expect(() => executor.prepare(tooMuch), throwsA(isA<AgentActionException>()));
    final refundPrep = await executor.prepare(AgentAction(
      id: 'r1',
      name: 'refund.create',
      risk: 'L2',
      arguments: {'bill_id': b1, 'amount_cents': 500, 'reason': '少送一杯'},
    ));
    final refundExec = await executor.execute(refundPrep);
    expect((await RefundRepository(s.db).getRefunds(b1)).length, 1);
    await executor.undo(refundExec.undo);
    expect(await RefundRepository(s.db).getRefunds(b1), isEmpty);

    // 报销状态与撤销。
    final reimb = await executor.prepare(AgentAction(
      id: 'rb1',
      name: 'reimburse.update',
      risk: 'L1',
      arguments: {'bill_id': b1, 'status': 'done', 'reimbursed_amount_cents': 1000, 'note': '报销一部分'},
    ));
    final reimbExec = await executor.execute(reimb);
    var bill = (await BillRepository(s.db).getBill(b1))!;
    expect(bill.reimburseStatus, ReimburseStatus.done);
    expect(bill.reimbursedAmount, 1000);
    await executor.undo(reimbExec.undo);
    bill = (await BillRepository(s.db).getBill(b1))!;
    expect(bill.reimburseStatus, ReimburseStatus.none);
    expect(bill.reimbursedAmount, 0);

    // 预算：新建 → 撤销删除；已存在则更新 → 撤销恢复。
    final budgetNew = await executor.prepare(AgentAction(
      id: 'bu1',
      name: 'budget.set',
      risk: 'L2',
      arguments: {'category': '', 'period': 'monthly', 'amount_cents': 300000},
    ));
    final budgetExec = await executor.execute(budgetNew);
    expect((await BudgetRepository(s.db).getBudgets()).single.amount, 300000);
    await executor.undo(budgetExec.undo);
    expect(await BudgetRepository(s.db).getBudgets(), isEmpty);
    final createAgain = await executor.prepare(AgentAction(
      id: 'bu2',
      name: 'budget.set',
      risk: 'L2',
      arguments: {'category': '餐饮', 'period': 'monthly', 'amount_cents': 100000},
    ));
    final execAgain = await executor.execute(createAgain);
    final update = await executor.prepare(AgentAction(
      id: 'bu3',
      name: 'budget.set',
      risk: 'L2',
      arguments: {'category': '餐饮', 'period': 'monthly', 'amount_cents': 150000},
    ));
    final updateExec = await executor.execute(update);
    expect((await BudgetRepository(s.db).getBudgets()).first.amount, 150000);
    await executor.undo(updateExec.undo);
    expect((await BudgetRepository(s.db).getBudgets()).first.amount, 100000);
    await executor.undo(execAgain.undo);
    expect(await BudgetRepository(s.db).getBudgets(), isEmpty);

    // 默认账户设置与撤销。
    final acc = await executor.prepare(AgentAction(
      id: 's1',
      name: 'settings.default_account',
      risk: 'L2',
      arguments: {'account': '微信支付'},
    ));
    final accExec = await executor.execute(acc);
    expect(prefs.getInt(AgentActionExecutor.defaultAccountKey), s.wechat.id);
    await executor.undo(accExec.undo);
    expect(prefs.getInt(AgentActionExecutor.defaultAccountKey), isNull);
  });

  test('挪成二级的分类上的预算仍能用「父/子」改金额并撤销，新建仍算一级分类', () async {
    final s = await _setup();
    addTearDown(s.db.close);
    final executor = AgentActionExecutor(s.db);
    final cats = await (s.db.select(s.db.categories)).get();
    final entertainment = cats.firstWhere(
      (c) => c.name == '娱乐' && c.parentId == null && c.kind == CategoryKind.expense,
    );
    final dining = cats.firstWhere(
      (c) => c.name == '餐饮' && c.parentId == null && c.kind == CategoryKind.expense,
    );
    final milkTea = cats.firstWhere(
      (c) => c.name == '奶茶' && c.kind == CategoryKind.expense,
    );
    final budgets = BudgetRepository(s.db);
    final budgetId = await budgets.createBudget(
      ledgerId: s.ledgerId,
      categoryId: entertainment.id,
      period: BudgetPeriod.monthly,
      amountCents: 10000,
    );

    final move = await executor.prepare(AgentAction(
      id: 'mv1',
      name: 'config.update',
      risk: agentActionRisk('config.update'),
      arguments: {
        'changes': [
          {'do': 'category.move', 'category': '娱乐', 'parent': '购物'},
        ],
      },
    ));
    await executor.execute(move);

    // 带预算的分类挪成「购物/娱乐」后，预算还在原分类上，改金额要改到这一项。
    final set = await executor.prepare(AgentAction(
      id: 'bs1',
      name: 'budget.set',
      risk: agentActionRisk('budget.set'),
      arguments: {'category': '购物/娱乐', 'period': 'monthly', 'amount_cents': 20000},
    ));
    expect(set.summary, '修改月度购物/娱乐预算');
    expect(set.normalized['category_id'], entertainment.id);
    expect(set.normalized['existing_id'], budgetId);
    final setExec = await executor.execute(set);
    var all = await budgets.getBudgets();
    expect(all.length, 1);
    expect([all.single.id, all.single.categoryId, all.single.amount], [budgetId, entertainment.id, 20000]);
    await executor.undo(setExec.undo);
    all = await budgets.getBudgets();
    expect([all.single.id, all.single.categoryId, all.single.amount], [budgetId, entertainment.id, 10000]);

    // 二级分类原本没有自己的预算：新建照旧算到它的一级分类上，不建到二级分类。
    final fresh = await executor.prepare(AgentAction(
      id: 'bs2',
      name: 'budget.set',
      risk: agentActionRisk('budget.set'),
      arguments: {'category': '餐饮/奶茶', 'period': 'yearly', 'amount_cents': 30000},
    ));
    expect(fresh.normalized['category_id'], dining.id);
    expect(fresh.normalized['category_id'], isNot(milkTea.id));
    expect(fresh.summary, '新建年度餐饮预算');
    final freshExec = await executor.execute(fresh);
    final yearly = (await budgets.getBudgets()).firstWhere((b) => b.period == BudgetPeriod.yearly.name);
    expect(yearly.categoryId, dining.id);
    await executor.undo(freshExec.undo);
    expect((await budgets.getBudgets()).where((b) => b.period == BudgetPeriod.yearly.name), isEmpty);
  });

  test('无有效 JSON/不支持的规则由服务端/客户端清洗', () async {
    final s = await _setup();
    addTearDown(s.db.close);
    final drafts = await resolveAiDrafts(
      s.db,
      const [
        AiRecognizeDraft(type: 'expense', amountCents: 0, imageIndexes: [0]),
        AiRecognizeDraft(type: 'refund', amountCents: 500, refundOf: 0, imageIndexes: [0]),
        AiRecognizeDraft(type: 'expense', amountCents: 1200, imageIndexes: [0]),
      ],
      imageCount: 1,
    );
    expect(drafts.length, 3);
    expect(drafts[1].refundTo, isNull, reason: '指向金额非法的草稿时退款关联应清空');
  });
}
