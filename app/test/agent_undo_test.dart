import 'dart:convert';

import 'package:chengtuan_ledger/ai/agent_actions.dart';
import 'package:chengtuan_ledger/ai/assistant_api.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/repositories/account_repository.dart';
import 'package:chengtuan_ledger/data/repositories/attachment_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/budget_repository.dart';
import 'package:chengtuan_ledger/data/repositories/refund_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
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
}
