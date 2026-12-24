import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:chengtuan_ledger/ai/agent_actions.dart';
import 'package:chengtuan_ledger/ai/assistant_api.dart';
import 'package:chengtuan_ledger/ai/assistant_bill_set.dart';
import 'package:chengtuan_ledger/ai/assistant_query_runner.dart';
import 'package:chengtuan_ledger/ai/bill_export.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/refund_repository.dart';
import 'package:chengtuan_ledger/data/repositories/tag_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';

void main() {
  late AppDatabase db;
  late BillRepository repo;
  late int ledgerId;
  late Category milkTea;
  late Category meal;
  final sets = <String, AssistantBillSet>{};

  AgentActionExecutor executor() => AgentActionExecutor(
    db,
    registerSet: (query, range) {
      final set = AssistantBillSet(
        id: 's${sets.length + 1}',
        query: query.copyWith(ranges: [range.range]),
        billIds: [for (final it in range.items) it.bill.id],
        expenseNet: range.expenseNet,
        income: range.income,
      );
      sets[set.id] = set;
      return set.id;
    },
    resolveSet: (id) => sets[id]?.billIds,
  );

  AgentAction act(String name, Map<String, dynamic> args) =>
      AgentAction(id: 'a', name: name, risk: agentActionRisk(name), arguments: args);

  Future<int> bill(int cents, String title, {Category? category, String merchant = '', BillType type = BillType.expense, int day = 5}) =>
      repo.createBill(
        ledgerId: ledgerId,
        type: type,
        amountCents: cents,
        categoryId: category?.id,
        occurredAt: DateTime(2026, 12, day, 12),
        title: title,
        merchant: merchant,
        note: '',
      );

  setUp(() async {
    sets.clear();
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'd');
    repo = BillRepository(db);
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    ledgerId = (await db.select(db.ledgers).get()).first.id;
    final cats = await db.select(db.categories).get();
    milkTea = cats.firstWhere((c) => c.name == '奶茶' && c.kind == CategoryKind.expense);
    meal = cats.firstWhere((c) => c.name == '正餐' && c.kind == CategoryKind.expense);
  });
  tearDown(() => db.close());

  test('一组账单整批修改：不限 20 笔，已经对的和不适用的不动，可去掉几笔，可撤销', () async {
    for (var i = 0; i < 60; i++) {
      await bill(1000 + i, '拿铁', category: meal, merchant: '示例咖啡');
    }
    final already = await bill(1, '拿铁', category: milkTea, merchant: '示例咖啡');
    final income = await bill(2, '返现', merchant: '示例咖啡', type: BillType.income);
    final other = await bill(3, '火锅', category: meal);
    final ex = executor();
    final obs = await ex.runRead(act('bill.query', {'type': 'all', 'keywords': ['示例咖啡']}));
    final range = (obs.data['ranges'] as List).single as Map;
    expect(range['set'], 's1');
    expect((range['summary'] as Map)['count'], 62);
    expect(sets['s1']!.billIds, hasLength(62));

    final prep = await ex.prepare(
      act('bill.batch_update', {
        'set': 's1',
        'patch': {'category': '餐饮/奶茶', 'reimburse_status': 'pending'},
      }),
    );
    expect(prep.billIds, hasLength(61), reason: '收入不能归到支出分类');
    expect(prep.billIds, isNot(contains(income)));
    expect(prep.billIds, contains(already), reason: '分类对了，但报销状态要改');
    expect(prep.diff.first.before, '餐饮/正餐 60 笔、餐饮/奶茶 1 笔');
    expect(prep.action.arguments.containsKey('set'), isFalse, reason: '确认卡不再依赖对话里的编号');

    final drop = prep.billIds.first;
    final picked = await ex.prepare(
      act('bill.batch_update', {...prep.action.arguments, 'bill_ids': prep.billIds.skip(1).toList()}),
    );
    final done = await ex.execute(picked);
    expect((await repo.getBill(drop))!.categoryId, meal.id);
    expect((await repo.getBill(other))!.categoryId, meal.id);
    final changed = (await repo.getBill(picked.billIds.last))!;
    expect(changed.categoryId, milkTea.id);
    expect(changed.reimburseStatus, ReimburseStatus.pending);

    // 之后又单独改过的一笔，撤销时不能盖掉。
    final touched = picked.billIds.first;
    await repo.batchSetCategory([touched], null);
    final undo = jsonDecode(jsonEncode(done.undo)) as Map<String, dynamic>;
    expect(await ex.undo(undo), '已恢复 59 笔账单，1 笔后来又改过或删掉了，没有动');
    expect((await repo.getBill(touched))!.categoryId, isNull);
    final back = (await repo.getBill(picked.billIds.last))!;
    expect(back.reimburseStatus, ReimburseStatus.none);
  });

  test('批量动作的错误说得清楚：没有这组、没有这个分类、已经是这样', () async {
    final id = await bill(100, '拿铁', category: milkTea);
    final ex = executor();
    Matcher says(String text) =>
        throwsA(isA<AgentActionException>().having((e) => e.message, 'message', contains(text)));
    final patch = {'category': '餐饮/奶茶'};
    await expectLater(ex.prepare(act('bill.batch_update', {'set': 's9', 'patch': patch})), says('没有「s9」这组账单'));
    await expectLater(ex.prepare(act('bill.batch_update', {'bill_ids': [id], 'patch': patch})), says('已经是这样了'));
    await expectLater(ex.runRead(act('bill.query', {'categories': ['奶荼']})), says('没有叫「奶荼」的分类'));
  });

  test('确认前有账单被改过：整批都不执行', () async {
    final a = await bill(100, '甲', category: meal);
    final b = await bill(200, '乙', category: meal);
    final ex = executor();
    final prep = await ex.prepare(act('bill.batch_update', {'bill_ids': [a, b], 'patch': {'category': '餐饮/奶茶'}}));
    await repo.batchSetCategory([b], null);
    await expectLater(ex.execute(prep), throwsA(isA<AgentActionException>()));
    expect((await repo.getBill(a))!.categoryId, meal.id);
  });

  test('查询条件：多个关键词、排除、没有分类、金额范围、不写时间查全部', () async {
    await bill(1000, '拿铁', merchant: '甲店', category: milkTea);
    await bill(3000, '摩卡', merchant: '乙店');
    await bill(9000, '茶', merchant: '丙店', day: 6);
    final ex = executor();
    Future<int> count(Map<String, dynamic> args) async {
      final obs = await ex.runRead(act('bill.query', args));
      return ((obs.data['ranges'] as List).single as Map)['summary']['count'] as int;
    }

    expect(await count({}), 3);
    expect(await count({'keywords': ['甲店', '乙店']}), 2);
    expect(await count({'exclude_keywords': ['甲店']}), 2);
    expect(await count({'flags': ['no_category']}), 2);
    expect(await count({'min_amount_cents': 2000, 'max_amount_cents': 5000}), 1);
    final tag = await TagRepository(db).createTag(ledgerId: ledgerId, name: '下午');
    await repo.batchAddTags(sets['s1']!.billIds.take(1), [tag]);
    expect(await count({'tags': ['下午']}), 1);
    expect(
      AssistantQuery.fromJson(jsonDecode(jsonEncode(sets['s2']!.query.toJson())) as Map<String, dynamic>).keywords,
      ['甲店', '乙店'],
    );
  });

  test('回答里的链接：对得上才能点，对不上的只留文字', () async {
    final a = await bill(1000, '拿铁', category: milkTea, merchant: '甲店');
    await bill(2650, '摩卡', category: milkTea, merchant: '乙店');
    await bill(5000, '火锅', category: meal);
    final ex = executor();
    await ex.runRead(act('bill.query', {}));
    const raw = '共 [[3 笔|s1]]、[[¥86.50|s1]]，[[奶茶|s1|category=餐饮/奶茶]] [[¥36.50|s1|category=餐饮/奶茶]]，'
        '[[那杯拿铁|bill:ID]]；[[¥99|s1]] [[8 笔|s1]] [[没有的|s7]] [[空的|s1|keyword=不存在]] [[怪条件|s1|foo=1]]';
    final out = await resolveAssistantLinks(db, raw.replaceFirst('ID', '$a'), (id) => sets[id]);
    expect(out.text, '共 3 笔、¥86.50，奶茶 ¥36.50，那杯拿铁；¥99 8 笔 没有的 空的 怪条件');
    expect(
      [for (final l in out.links) out.text.substring(l.start, l.end)],
      ['3 笔', '¥86.50', '奶茶', '¥36.50', '那杯拿铁'],
    );
    expect(out.links[2].billIds, hasLength(2));
    expect(out.links.last.billId, a);
  });

  test('导出表格：退款和净额分开写，特殊字符转义，不会被当成公式', () async {
    final id = await bill(1000, '=SUM(A1)', category: milkTea, merchant: '甲,店');
    await RefundRepository(db).addRefund(billId: id, amountCents: 300, occurredAt: DateTime(2026, 12, 6));
    await bill(500, '返现', type: BillType.income, day: 4);
    final items = await repo.getBillList(start: DateTime(2026), end: DateTime(2027));
    final lines = billsToCsv(items, await AssistantBillMatcher.load(db)).split('\r\n');
    expect(lines.first, startsWith('\ufeff时间,收支,金额,已退款'));
    expect(lines[1], startsWith('2026-12-04 12:00,收入,5.00,,,5.00,,,返现'));
    expect(lines[2], startsWith("2026-12-05 12:00,支出,10.00,3.00,,7.00,餐饮,奶茶,'=SUM(A1),\"甲,店\""));
  });

  test('v12 → v13 升级：补建对话表，已有账单不受影响', () async {
    final dir = await Directory.systemTemp.createTemp('chengtuan_v13_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/v12.sqlite');
    final old = AppDatabase(NativeDatabase(file), deviceId: 'd');
    await seedIfNeeded(old, now: DateTime(2026, 12, 1));
    final ledger = (await old.select(old.ledgers).get()).first;
    await BillRepository(old).createBill(
      ledgerId: ledger.id,
      type: BillType.expense,
      amountCents: 100,
      occurredAt: DateTime(2026, 12, 2),
      note: '',
    );
    await old.customStatement('DROP TABLE assistant_messages');
    await old.customStatement('PRAGMA user_version = 12');
    await old.close();
    final next = AppDatabase(NativeDatabase(file), deviceId: 'd');
    addTearDown(next.close);
    expect(await next.select(next.assistantMessages).get(), isEmpty);
    expect(await next.select(next.bills).get(), hasLength(1));
  });
}
