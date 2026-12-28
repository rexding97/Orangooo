import 'dart:convert';

import 'package:chengtuan_ledger/ai/agent_actions.dart';
import 'package:chengtuan_ledger/ai/assistant_api.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/repositories/account_repository.dart';
import 'package:chengtuan_ledger/data/repositories/attachment_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/budget_repository.dart';
import 'package:chengtuan_ledger/data/repositories/item_repository.dart';
import 'package:chengtuan_ledger/data/repositories/recurring_repository.dart';
import 'package:chengtuan_ledger/data/repositories/refund_repository.dart';
import 'package:chengtuan_ledger/data/repositories/tag_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/sync/item_recount.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

/// 撤销只恢复这次改过、后来没人再动过的内容。
void main() {
  late AppDatabase db;
  late AgentActionExecutor agent;
  late BillRepository bills;
  late RefundRepository refunds;
  late int ledger;
  final at = DateTime(2026, 12, 1);

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'agent-undo-test');
    addTearDown(db.close);
    await seedIfNeeded(db, now: at);
    ledger = (await db.select(db.ledgers).get()).single.id;
    agent = AgentActionExecutor(db);
    bills = BillRepository(db);
    refunds = RefundRepository(db);
  });

  Future<int> add() =>
      bills.createBill(ledgerId: ledger, type: BillType.expense, amountCents: 10000, occurredAt: at);

  Future<AgentPreparedAction> prepare(String name, Map<String, dynamic> args) =>
      agent.prepare(AgentAction(id: 'a', name: name, risk: agentActionRisk(name), arguments: args));

  /// 撤销快照按日志里存取的样子走一遍。
  Future<Map<String, dynamic>> run(String name, Map<String, dynamic> args) async {
    final result = await agent.execute(await prepare(name, args));
    return jsonDecode(jsonEncode(result.undo)) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> patch(int id, Map<String, dynamic> values) =>
      run('bill.update', {'bill_id': id, 'patch': values});

  final refused = throwsA(isA<AgentActionException>());

  test('删除清单不能恢复另一个账本中编号和版本相同的账单', () async {
    final original = (await bills.batchDeleteBills([await add()])).single;
    final other = AppDatabase(NativeDatabase.memory(), deviceId: 'second');
    addTearDown(other.close);
    await seedIfNeeded(other, now: at);
    final repo = BillRepository(other);
    final id = await repo.createBill(ledgerId: (await other.select(other.ledgers).getSingle()).id,
        type: BillType.expense, amountCents: 200, occurredAt: at);
    final own = (await repo.batchDeleteBills([id])).single;
    expect((own.billId, own.rev), (original.billId, original.rev));
    expect(await repo.restoreDeletions([BillDeletion.fromJson(original.toJson())]), 0);
    expect(await repo.getBill(id), isNull);
    expect(await repo.restoreDeletions([own]), 1);
  });

  test('账单删除后不能用旧的图片撤销恢复孤立附件', () async {
    final id = await add();
    final images = AttachmentRepository(db);
    final image = await images.addAttachment(ownerType: AttachmentOwnerType.bill, ownerId: id,
        sha256: 'demo', originalPath: 'a', thumbPath: 'b');
    await images.removeAttachment(image);
    await bills.softDeleteBill(id);
    await images.restoreAttachment(image);
    expect(await images.getAttachments(AttachmentOwnerType.bill, id), isEmpty);
  });

  test('助手确认删除退款前新增图片，过期预览不能连图一起删除', () async {
    final billId = await add();
    final id = await refunds.addRefund(billId: billId, amountCents: 200, occurredAt: at);
    final plan = await prepare('refund.delete', {'refund_id': id});
    final images = AttachmentRepository(db);
    await images.addAttachment(ownerType: AttachmentOwnerType.refund, ownerId: id,
        sha256: 'demo', originalPath: 'a', thumbPath: 'b');
    await expectLater(agent.execute(plan), refused);
    expect(await refunds.getRefunds(billId), hasLength(1));
    expect(await images.getAttachments(AttachmentOwnerType.refund, id), hasLength(1));
  });

  test('退款删除确认前又收到一笔退款，预览净额已变，保留两笔退款', () async {
    final bill = await add();
    final id = await refunds.addRefund(billId: bill, amountCents: 200, occurredAt: at);
    final plan = await prepare('refund.delete', {'refund_id': id});
    await refunds.addRefund(billId: bill, amountCents: 300, occurredAt: at);
    await expectLater(agent.execute(plan), refused);
    expect((await bills.getBillDetail(bill))!.netAmountCents, 9500);
  });

  test('账单修订号相同但内容已变，助手不能覆盖新备注', () async {
    final id = await add();
    final plan = await prepare('bill.update', {'bill_id': id, 'patch': {'title': '早餐'}});
    await db.customStatement("UPDATE bills SET note = '另一台设备', device_id = 'peer' WHERE id = ?", [id]);
    await expectLater(agent.execute(plan), refused);
    expect((await bills.getBill(id))!.note, '另一台设备');
  });

  test('退款修订号相同但内容已变，助手不能覆盖新备注', () async {
    final id = await refunds.addRefund(billId: await add(), amountCents: 500, occurredAt: at);
    final plan = await prepare('refund.update', {'refund_id': id, 'amount_cents': 300});
    await db.customStatement("UPDATE refunds SET reason = '团子改过' WHERE id = ?", [id]);
    await expectLater(agent.execute(plan), refused);
    expect((await db.select(db.refunds).getSingle()).reason, '团子改过');
  });

  test('批量撤销跳过修订号未变但备注被改的账单，其他账单正常恢复', () async {
    final ids = [await add(), await add()];
    await TagRepository(db).createTag(ledgerId: ledger, name: '团子');
    final undo = await run('bill.batch_update', {
      'bill_ids': ids, 'patch': {'add_tags': ['团子']},
    });
    await db.customStatement("UPDATE bills SET note = '另一台设备' WHERE id = ?", [ids.first]);
    await agent.undo(undo);
    final changed = (await bills.getBillDetail(ids.first))!;
    expect(changed.bill.note, '另一台设备');
    expect(changed.tags.single.name, '团子');
    expect((await bills.getBillDetail(ids.last))!.tags, isEmpty);
  });

  test('旧批量日志缺少写后内容时跳过，不能覆盖相同修订号的后写备注', () async {
    final id = await add();
    await TagRepository(db).createTag(ledgerId: ledger, name: '团子');
    final undo = await run('bill.batch_update', {
      'bill_ids': [id], 'patch': {'add_tags': ['团子']},
    });
    final old = (undo['bills'] as List).single as Map;
    old.remove('changes');
    old.remove('uuid');
    await db.customStatement("UPDATE bills SET note = '新备注' WHERE id = ?", [id]);
    await expectLater(agent.undo(undo), throwsA(isA<AgentActionException>()
        .having((e) => e.message, 'message', contains('旧版记录'))));
    expect((await bills.getBill(id))!.note, '新备注');
  });

  test('报销预览后同版本报销备注改变，确认不能覆盖', () async {
    final id = await add();
    await bills.updateReimbursement(billId: id, status: ReimburseStatus.done, reimbursedCents: 100);
    final plan = await prepare('reimburse.update', {'bill_id': id, 'status': 'none'});
    await db.customStatement("UPDATE bills SET reimburse_note = '团子改过' WHERE id = ?", [id]);
    await expectLater(agent.execute(plan), refused);
    expect((await bills.getBill(id))!.reimburseNote, '团子改过');
  });

  test('两次操作改不同字段能分别撤销，后补的备注保留；同一字段后来改过就拒绝', () async {
    final id = await add();
    final first = await patch(id, {'title': '橙子的午饭'});
    final second = await patch(id, {'amount_cents': 9000});
    await bills.updateTexts(id, note: '团子后补的');
    await agent.undo(first);
    var bill = (await bills.getBill(id))!;
    expect([bill.title, bill.amount, bill.note], ['', 9000, '团子后补的']);
    await agent.undo(second);
    bill = (await bills.getBill(id))!;
    expect([bill.title, bill.amount, bill.note], ['', 10000, '团子后补的']);

    final third = await patch(id, {'note': '一'});
    await patch(id, {'note': '二'});
    await expectLater(agent.undo(third), refused);
    expect((await bills.getBill(id))!.note, '二');
  });

  test('旧版记录：能确定没人动过才撤销', () async {
    Map<String, dynamic> legacy(Map<String, dynamic> undo) => {...undo}..remove('new');
    final id = await add();
    await agent.undo(legacy(await patch(id, {'amount_cents': 9000})));
    expect((await bills.getBill(id))!.amount, 10000);

    final old = legacy(await patch(id, {'amount_cents': 9000}));
    await bills.updateTexts(id, note: '后来改的');
    await expectLater(agent.undo(old), refused);

    final reimbursed = legacy(await run('reimburse.update', {'bill_id': id, 'status': 'pending'}));
    await expectLater(agent.undo(reimbursed), refused);

    final created = legacy(await run('refund.create', {'bill_id': id, 'amount_cents': 100}));
    await agent.undo(created);
    expect(await refunds.getRefunds(id), isEmpty);
  });

  test('旧版删除记录按当时的时间认，后来又删过的不复活', () async {
    final id = await add();
    await run('bill.delete', {'bill_ids': [id]});
    final old = {'action': 'bill.delete', 'bill_ids': [id]};
    await expectLater(agent.undo(old, doneAt: DateTime.now().subtract(const Duration(hours: 1))), refused);
    expect(await bills.getBill(id), isNull);
    await agent.undo(old, doneAt: DateTime.now());
    expect(await bills.getBill(id), isNotNull);
  });

  test('删除清单存在日志里：重启后仍能撤销，早先单独删掉的退款不回来', () async {
    final id = await add();
    final gone = await refunds.addRefund(billId: id, amountCents: 100, occurredAt: at);
    final kept = await refunds.addRefund(billId: id, amountCents: 200, occurredAt: at);
    await refunds.softDeleteRefund(gone);
    final undo = await run('bill.delete', {'bill_ids': [id]});
    final rows = await db.select(db.refunds).get();
    expect(rows.map((r) => r.deletedAt).toSet(), hasLength(2), reason: '同一秒里也要分得开');
    // 即使旧数据里时间撞在一起，有清单就不靠时间。
    await db.customStatement('UPDATE refunds SET deleted_at=(SELECT deleted_at FROM bills WHERE id=$id)');
    // 撤销快照里带着清单，和本次运行内存里的那份无关。
    await AgentActionExecutor(db).undo(undo);
    expect((await refunds.getRefunds(id)).map((r) => r.id), [kept]);
  });

  test('恢复过又删掉的账单，旧撤销不能复活', () async {
    final id = await add();
    final undo = await run('bill.delete', {'bill_ids': [id]});
    expect(await bills.restoreBills([id]), 1);
    await bills.softDeleteBill(id);
    await expectLater(agent.undo(undo), refused);
    expect(await bills.getBill(id), isNull);
    expect(await bills.restoreBills([id]), 1, reason: '这一次删除的撤销照常');
  });

  test('退款加了图片就不删；预算后来改过不动，预览后别人新建也拒绝', () async {
    final id = await add();
    final refund = await run('refund.create', {'bill_id': id, 'amount_cents': 100});
    final rid = refund['refund_id'] as int;
    await AttachmentRepository(db).addAttachments(
      ownerType: AttachmentOwnerType.refund,
      ownerId: rid,
      items: [NewAttachment(sha256: 'x', originalPath: 'o', thumbPath: 't')],
    );
    await expectLater(agent.undo(refund), refused);

    final budgets = BudgetRepository(db);
    final plan = await prepare('budget.set', {'amount_cents': 20000});
    await budgets.createBudget(ledgerId: ledger, period: BudgetPeriod.monthly, amountCents: 30000);
    await expectLater(agent.execute(plan), refused);
    expect((await budgets.getBudgets()).single.amount, 30000);
  });

  test('原来的账户删掉了：单笔拒绝；批量只跳过放不回去的那几笔', () async {
    final accounts = AccountRepository(db);
    final old = await accounts.createAccount(ledgerId: ledger, name: '团子的旧卡');
    await accounts.createAccount(ledgerId: ledger, name: '团子的新卡');
    final ids = [await add(), await add()];
    await bills.batchSetAccount([ids.first], old);
    final single = await patch(ids.first, {'account': '团子的新卡'});
    await accounts.deleteAccount(old);
    await expectLater(agent.undo(single), refused);

    final again = await accounts.createAccount(ledgerId: ledger, name: '橙子的旧卡');
    await bills.batchSetAccount([ids.first], again);
    final batch = await run('bill.batch_update', {'bill_ids': ids, 'patch': {'account': '团子的新卡'}});
    await accounts.deleteAccount(again);
    final text = await agent.undo(batch);
    expect(text, contains('已恢复 1 笔'));
    expect(text, contains('账户已经删掉了'));
    expect((await bills.getBill(ids.first))!.accountId, isNot(again));
    expect((await bills.getBill(ids.last))!.accountId, isNull);
  });

  test('批量撤销：后来放不下原报销金额的那笔跳过，其余照常', () async {
    final ids = [await add(), await add()];
    for (final id in ids) {
      await bills.updateReimbursement(billId: id, status: ReimburseStatus.done, reimbursedCents: 10000);
    }
    final undo = await run('bill.batch_update', {'bill_ids': ids, 'patch': {'reimburse_status': 'none'}});
    await refunds.addRefund(billId: ids.first, amountCents: 8000, occurredAt: at);
    final text = await agent.undo(undo);
    expect(text, contains('已恢复 1 笔'));
    expect(text, contains('放不回原来的内容'));
    expect((await bills.getBill(ids.first))!.reimburseStatus, ReimburseStatus.none);
    expect((await bills.getBill(ids.last))!.reimburseStatus, ReimburseStatus.done);
  });

  test('批量报销：全额退款的不进确认卡；预览后才退完的不算改过', () async {
    final ids = [await add(), await add(), await add()];
    await refunds.addRefund(billId: ids[2], amountCents: 10000, occurredAt: at);
    final plan = await prepare('bill.batch_update', {'bill_ids': ids, 'patch': {'reimburse_status': 'done'}});
    expect(plan.billIds, ids.sublist(0, 2));
    expect(plan.summary, contains('2 笔'));
    expect(plan.preview, contains('已全额退款 1 笔'));
    await refunds.addRefund(billId: ids[1], amountCents: 10000, occurredAt: at);
    final result = await agent.execute(plan);
    expect(result.observationData['bill_ids'], [ids[0]]);
    expect(result.cardSummary, contains('已批量修改 1 笔'));
  });

  group('物品修改', () {
    late ItemRepository items;
    setUp(() => items = ItemRepository(db));

    Future<int> diaper({int quantity = 10, int cost = 1000}) => items.createItem(
      ledgerId: ledger,
      name: '团子的纸尿裤',
      quantity: quantity,
      totalCostCents: cost,
      purchasedAt: at,
    );
    Future<Map<String, dynamic>> change(Map<String, dynamic> values) => run('config.update', {
      'changes': [
        {'do': 'item.update', 'item': '团子的纸尿裤', ...values},
      ],
    });
    Map<String, dynamic> legacy(Map<String, dynamic> undo) => {
      ...undo,
      'entries': [for (final e in undo['entries'] as List) {...e as Map}..remove('new')],
    };
    Future<Item> item(int id) async => (await items.getItemDetail(id))!.item;
    Future<void> buy(int id, int n, int cents) =>
        items.addBuy(itemId: id, quantity: n, amountCents: cents, occurredAt: at);
    Future<void> use(int id, int n) => items.addUse(itemId: id, quantity: n, occurredAt: at);

    /// [库存, 花费, 使用次数, 有效流水条数]；同时确认同步重算不会再改它。
    Future<List<int>> state(int id) async {
      expect(await recountItems(db, null), isFalse, reason: '撤完要和流水对得上');
      final d = (await items.getItemDetail(id))!;
      return [d.item.quantity, d.item.totalCost, d.item.usedCount, d.logs.length];
    }

    test('改数量后又买又用：按差额退，之后的都留着', () async {
      final id = await diaper();
      final undo = await change({'quantity': 20});
      await buy(id, 5, 500);
      await use(id, 3);
      await agent.undo(undo);
      expect(await state(id), [12, 1500, 3, 3]);
    });

    test('改花费后又买：花费按差额退，和流水之和一致', () async {
      final id = await diaper();
      final undo = await change({'cost_cents': 1800});
      await buy(id, 2, 300);
      await agent.undo(undo);
      expect(await state(id), [12, 1300, 0, 2]);
      final logs = (await items.getItemDetail(id))!.logs;
      expect(logs.fold<int>(0, (n, l) => n + l.amount), 1300);
    });

    test('调整之后用掉的比原来的库存多：撤完和流水仍对得上', () async {
      final down = await diaper();
      final undo = await change({'quantity': 2});
      await use(down, 5);
      await agent.undo(undo);
      expect(await state(down), [5, 1000, 5, 2]);
    });

    test('改过名又改名：整项不撤；只改了别的字段的照常撤，后来改名保留', () async {
      final id = await diaper();
      final renamed = await change({'name': '团子的大号纸尿裤', 'quantity': 20});
      await items.renameItem(id, '团子的夜用纸尿裤');
      await expectLater(agent.undo(renamed), refused);
      expect([(await item(id)).name, (await item(id)).quantity], ['团子的夜用纸尿裤', 20]);

      await items.renameItem(id, '团子的纸尿裤');
      final moved = await change({'location': '阳台'});
      await items.renameItem(id, '团子的夜用纸尿裤');
      await agent.undo(moved);
      expect([(await item(id)).name, (await item(id)).location], ['团子的夜用纸尿裤', '']);
    });

    test('原来的名字被占、原来的类型删了：不撤', () async {
      final id = await diaper();
      final renamed = await change({'name': '旧纸尿裤'});
      await diaper();
      await expectLater(agent.undo(renamed), refused);
      expect((await item(id)).name, '旧纸尿裤');

      final type = await items.createType(ledgerId: ledger, name: '团子用品');
      await items.createType(ledgerId: ledger, name: '橙子用品');
      final other = await items.createItem(ledgerId: ledger, typeId: type, name: '围兜', purchasedAt: at);
      final undo = await run('config.update', {
        'changes': [
          {'do': 'item.update', 'item': '围兜', 'type': '橙子用品'},
        ],
      });
      await items.deleteType(type);
      await expectLater(agent.undo(undo), refused);
      expect((await item(other)).typeId, isNot(type));
    });

    test('一次改两件，一件后来改过：那件不动也不撤一半，另一件照常撤', () async {
      final a = await diaper();
      final b = await items.createItem(ledgerId: ledger, name: '橙子的杯子', quantity: 1, purchasedAt: at);
      final undo = await run('config.update', {
        'changes': [
          {'do': 'item.update', 'item': '团子的纸尿裤', 'location': '阳台', 'quantity': 12},
          {'do': 'item.update', 'item': '橙子的杯子', 'quantity': 4},
        ],
      });
      await db.customStatement("UPDATE items SET location = '玄关' WHERE id = $a");
      final text = await agent.undo(undo);
      expect(text, contains('已撤销 1 项'));
      expect(text, contains('「团子的纸尿裤」后来又改过'));
      expect([(await item(a)).quantity, (await item(a)).location, (await item(b)).quantity], [12, '玄关', 1]);
    });

    /// 在物品编辑页手动改数量、花费。
    Future<void> count(int id, {int? quantity, int? cost}) async {
      final i = await item(id);
      await items.updateItem(
        id: id,
        name: i.name,
        quantity: quantity ?? i.quantity,
        totalCostCents: cost ?? i.totalCost,
        purchasedAt: i.purchasedAt,
      );
    }

    test('改过数量后又手动盘点过：整项不撤；改过花费同理', () async {
      final id = await diaper();
      final quantity = await change({'quantity': 20});
      await count(id, quantity: 7);
      await expectLater(agent.undo(quantity), refused);
      expect((await item(id)).quantity, 7);

      final cost = await change({'cost_cents': 3000});
      await count(id, cost: 2500);
      await expectLater(agent.undo(cost), refused);
      expect((await item(id)).totalCost, 2500);
    });

    test('改的是数量、后来手动改的是花费（或反过来）互不影响', () async {
      final id = await diaper();
      final quantity = await change({'quantity': 20});
      await count(id, cost: 2000);
      await agent.undo(quantity);
      expect(await state(id), [10, 2000, 0, 2]);

      final cost = await change({'cost_cents': 3000});
      await count(id, quantity: 4);
      await agent.undo(cost);
      expect(await state(id), [4, 2000, 0, 3]);
    });

    test('后来那次助手修改撤销掉以后，不再挡住前一次的撤销', () async {
      final id = await diaper();
      final first = await change({'quantity': 20});
      final second = await change({'quantity': 30});
      await expectLater(agent.undo(first), refused);
      await agent.undo(second);
      await agent.undo(first);
      expect(await state(id), [10, 1000, 0, 1]);
    });

    test('买入、使用之后盘点过，也不按差额退', () async {
      final id = await diaper();
      Future<Map<String, dynamic>> step(String name, Map<String, dynamic> values) => run('config.update', {
        'changes': [
          {'do': name, 'item': '团子的纸尿裤', ...values},
        ],
      });
      final bought = await step('item.buy', {'quantity': 5, 'amount_cents': 500});
      final used = await step('item.use', {'quantity': 3});
      await count(id, quantity: 8);
      await expectLater(agent.undo(used), refused);
      await expectLater(agent.undo(bought), refused);
      expect([(await item(id)).quantity, (await item(id)).totalCost], [8, 1500]);
    });

    test('新建的物品后来改过名、位置或加了图片：不删', () async {
      Future<Map<String, dynamic>> create(String name) => run('config.update', {
        'changes': [
          {'do': 'item.add', 'name': name},
        ],
      });
      Future<int> idOf(String name) async =>
          (await db.select(db.items).get()).singleWhere((i) => i.name == name && i.deletedAt == null).id;

      final renamed = await create('围兜');
      final bib = await idOf('围兜');
      await items.renameItem(bib, '团子的围兜');
      await expectLater(agent.undo(renamed), refused);
      await expectLater(agent.undo(legacy(renamed)), refused);

      final pictured = await create('水杯');
      final cup = await idOf('水杯');
      await AttachmentRepository(db).addAttachments(
        ownerType: AttachmentOwnerType.item,
        ownerId: cup,
        items: [NewAttachment(sha256: 'x', originalPath: 'o', thumbPath: 't')],
      );
      expect(await agent.undo(pictured), contains('后来已经在用'));
      expect([await items.getItemDetail(bib), await items.getItemDetail(cup)], everyElement(isNotNull));

      final untouched = await create('奶瓶');
      final bottle = await idOf('奶瓶');
      await agent.undo(legacy(untouched));
      expect(await items.getItemDetail(bottle), isNull);
    });

    test('旧版记录：之后没人动过才撤，分不清的不撤', () async {
      final id = await diaper();
      await agent.undo(legacy(await change({'quantity': 20, 'location': '阳台'})));
      expect(await state(id), [10, 1000, 0, 1]);
      expect((await item(id)).location, '');

      final bought = legacy(await change({'quantity': 20}));
      await buy(id, 1, 100);
      await expectLater(agent.undo(bought), refused);

      final edited = legacy(await change({'quantity': 30}));
      await db.customStatement('UPDATE items SET updated_at = updated_at + 60 WHERE id = $id');
      await expectLater(agent.undo(edited), refused);

      // 没改数量和花费时没有流水可对。
      await expectLater(agent.undo(legacy(await change({'location': '玄关'}))), refused);
      expect((await item(id)).quantity, 30);
    });
  });

  group('配置改动：后来又改过的不盖掉、不删', () {
    Future<Map<String, dynamic>> config(List<Map<String, dynamic>> changes) =>
        run('config.update', {'changes': changes});

    test('改名、隐藏之后又改名：改名跳过，其余照常撤', () async {
      final undo = await config([
        {'do': 'tag.add', 'name': '橙子'},
      ]);
      final tags = TagRepository(db);
      final renamed = await config([
        {'do': 'tag.rename', 'tag': '橙子', 'name': '团子'},
      ]);
      final id = (await tags.getTags()).single.id;
      await tags.renameTag(id: id, name: '橙子和团子');
      await expectLater(agent.undo(renamed), refused);
      await expectLater(agent.undo(undo), refused);
      expect((await tags.getTags()).single.name, '橙子和团子');
    });

    test('同一批里新建再改名，照常整批撤掉', () async {
      final undo = await config([
        {'do': 'category.add', 'kind': 'expense', 'name': '团子零食'},
        {'do': 'category.rename', 'kind': 'expense', 'category': '团子零食', 'name': '橙子零食'},
        {'do': 'account.add', 'name': '团子的卡'},
        {'do': 'savings.add', 'name': '旅行', 'target_cents': 10000},
      ]);
      expect(await agent.undo(undo), '已撤销 4 项');
    });

    test('账户：只退这次改的字段；同一字段后来改过就不撤；改过的新账户不删', () async {
      final accounts = AccountRepository(db);
      final added = await config([
        {'do': 'account.add', 'name': '团子的卡'},
      ]);
      final changed = await config([
        {'do': 'account.update', 'account': '团子的卡', 'note': '工资'},
      ]);
      Future<Account> card() async => (await accounts.getAccounts()).singleWhere((a) => a.name.startsWith('团子'));
      Future<void> edit({required String name, required String note}) async {
        final a = await card();
        await accounts.updateAccount(
          id: a.id,
          name: name,
          kind: a.kind,
          note: note,
          memberId: a.memberId,
          initialBalanceCents: a.initialBalance,
        );
      }

      await edit(name: '团子的工资卡', note: '工资');
      await agent.undo(changed);
      expect([(await card()).name, (await card()).note], ['团子的工资卡', '']);
      await expectLater(agent.undo(added), refused);
      expect(await card(), isNotNull);
    });

    test('周期记账、存钱目标：后来改过的字段保留', () async {
      final rule = await config([
        {
          'do': 'recurring.add',
          'title': '房租',
          'amount_cents': 100000,
          'frequency': 'monthly',
          'start_date': '2027-01-01',
        },
      ]);
      final price = await config([
        {'do': 'recurring.update', 'rule': '房租', 'amount_cents': 120000},
      ]);
      final paused = RecurringRepository(db);
      final id = (await paused.getRules()).single.id;
      await paused.setRuleEnabled(id, false);
      await agent.undo(price);
      final after = (await paused.getRules()).single;
      expect([after.amount, after.enabled], [100000, false]);

      // 改了金额之后，规则用的账户在别的手机上删掉了：撤销金额不能把账户名字清空。
      final card = await AccountRepository(db).createAccount(ledgerId: 1, name: '团子的卡');
      await db.customStatement('UPDATE recurring_rules SET account_id = ?, account = ? WHERE id = ?', [
        card,
        '团子的卡',
        id,
      ]);
      final again = await config([
        {'do': 'recurring.update', 'rule': '房租', 'amount_cents': 130000},
      ]);
      await db.customStatement('UPDATE accounts SET deleted_at = updated_at WHERE id = ?', [card]);
      await agent.undo(again);
      final kept = (await paused.getRules()).single;
      expect([kept.amount, kept.account], [100000, '团子的卡']);
      await expectLater(agent.undo(rule), refused);

      final goal = await config([
        {'do': 'savings.add', 'name': '旅行', 'target_cents': 10000},
      ]);
      final target = await config([
        {'do': 'savings.update', 'goal': '旅行', 'target_cents': 20000},
      ]);
      await db.customStatement("UPDATE savings_goals SET target_amount = 30000");
      await expectLater(agent.undo(target), refused);
      await expectLater(agent.undo(goal), refused);
    });

    test('排序之后又排过：不动现在的顺序', () async {
      final tags = TagRepository(db);
      final ids = [for (final n in ['甲', '乙', '丙']) await tags.createTag(ledgerId: ledger, name: n)];
      final sorted = await config([
        {'do': 'tag.sort', 'first': ['丙']},
      ]);
      await tags.reorderSiblings(orderedIds: [ids[1], ids[2], ids[0]]);
      await expectLater(agent.undo(sorted), refused);
      expect([for (final t in await tags.getTags()) t.id], [ids[1], ids[2], ids[0]]);
    });
  });

  group('调整图片', () {
    late AttachmentRepository files;
    late int bill;
    late List<int> ids;
    NewAttachment image(String name) => NewAttachment(sha256: name, originalPath: name, thumbPath: name);
    Future<int> addImage(String name) async =>
        (await files.addAttachments(ownerType: AttachmentOwnerType.bill, ownerId: bill, items: [image(name)])).single;
    Future<List<int>> order() async =>
        [for (final a in await files.getAttachments(AttachmentOwnerType.bill, bill)) a.id];
    Future<void> reorder(List<int> next) =>
        files.reorderAttachments(ownerType: AttachmentOwnerType.bill, ownerId: bill, orderedIds: next);
    Future<Map<String, dynamic>> adjust({List<int> delete = const [], List<int> first = const []}) =>
        run('bill.images', {'bill_id': bill, 'delete': delete, 'first': first});

    setUp(() async {
      files = AttachmentRepository(db);
      bill = await add();
      ids = [for (final n in ['a', 'b', 'c']) await addImage(n)];
    });

    test('助手撤销图片删除时不能复活后来独立删除的图片', () async {
      final undo = await adjust(delete: [1]);
      await files.restoreAttachment(ids.first);
      await files.removeAttachment(ids.first);
      await expectLater(agent.undo(undo), refused);
      expect(await order(), ids.skip(1));
    });

    test('撤销图片删除只接受对应版本，账单未删除也不能复活旧图片', () async {
      final first = await files.removeAttachment(ids.first);
      expect(await files.restoreAttachment(ids.first, expectedRev: first), isTrue);
      final next = await files.removeAttachment(ids.first);
      expect(await files.restoreAttachment(ids.first, expectedRev: first), isFalse);
      expect(await files.restoreAttachment(ids.first, expectedRev: next), isTrue);
    });

    test('之后又加图、又删图：原顺序照样恢复，新加的排后面', () async {
      final undo = await adjust(delete: [2], first: [3]);
      final extra = await addImage('d');
      await files.removeAttachment(ids[0]);
      expect(await agent.undo(undo), '已恢复原来的图片');
      expect(await order(), [ids[1], ids[2], extra]);
    });

    test('之后又调过顺序：顺序不动，删掉的图排到最后', () async {
      final undo = await adjust(delete: [2], first: [3]);
      await reorder([ids[0], ids[2]]);
      expect(await agent.undo(undo), contains('后来又调过顺序，顺序没有动'));
      expect(await order(), [ids[0], ids[2], ids[1]]);
    });

    test('只调了顺序、后来又调过：没有撤销', () async {
      final undo = await adjust(first: [3]);
      await reorder([ids[1], ids[0], ids[2]]);
      await expectLater(agent.undo(undo), refused);
      expect(await order(), [ids[1], ids[0], ids[2]]);
    });

    test('旧版记录：只恢复图，不动顺序；没删图的不撤', () async {
      final sorted = {...await adjust(first: [3])}..remove('left');
      await expectLater(agent.undo(sorted), refused);
      final undo = {...await adjust(delete: [1])}..remove('left');
      expect(await agent.undo(undo), contains('顺序没有动'));
      expect(await order(), ids);
    });

    test('账单删掉以后，不把图恢复到删掉的账单上', () async {
      final undo = await adjust(delete: [1]);
      await bills.softDeleteBill(bill);
      await expectLater(agent.undo(undo), refused);
      expect(await order(), isEmpty);
    });
  });
}
