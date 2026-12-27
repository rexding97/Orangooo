import 'dart:convert';

import 'package:chengtuan_ledger/ai/agent_actions.dart';
import 'package:chengtuan_ledger/ai/assistant_api.dart';
import 'package:chengtuan_ledger/ai/assistant_controller.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_providers.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/budget_repository.dart';
import 'package:chengtuan_ledger/data/repositories/account_repository.dart';
import 'package:chengtuan_ledger/data/repositories/refund_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase db;
  late AgentActionExecutor agent;
  late BillRepository bills;
  late BudgetRepository budgets;
  late RefundRepository refunds;
  late int ledger;
  final at = DateTime(2026, 12, 1);
  setUp(() async {
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'agent-test');
    addTearDown(db.close);
    await seedIfNeeded(db, now: at);
    ledger = (await db.select(db.ledgers).get()).single.id;
    agent = AgentActionExecutor(db);
    bills = BillRepository(db);
    budgets = BudgetRepository(db);
    refunds = RefundRepository(db);
  });
  Future<int> add() => bills.createBill(
    ledgerId: ledger,
    type: BillType.expense,
    amountCents: 10000,
    occurredAt: at,
  );
  Future<void> manual(int id) => bills.updateBill(
    id: id,
    type: BillType.expense,
    amountCents: 12000,
    categoryId: null,
    account: '',
    occurredAt: at,
    note: '人工核对',
    merchant: '',
  );
  Future<AgentPreparedAction> prepare(String name, Map<String, dynamic> args) =>
      agent.prepare(
        AgentAction(
          id: 'a',
          name: name,
          risk: agentActionRisk(name),
          arguments: args,
        ),
      );
  Future<AgentPreparedAction> change(int id, int amount) =>
      prepare('bill.update', {
        'bill_id': id,
        'patch': {'amount_cents': amount},
      });
  Future<AgentPreparedAction> batch(List<int> ids) =>
      prepare('bill.batch_update', {
        'bill_ids': ids,
        'patch': {'reimburse_status': 'done'},
      });
  Future<void> undoIfAllowed(AgentExecution result) async {
    try {
      await agent.undo(result.undo);
    } on AgentActionException {
      return;
    }
  }

  for (final after in [false, true]) {
    test('X01 助手调低金额时已退款不能超过实付，预览后退款=$after', () async {
      final id = await add();
      Future<int> refund() =>
          refunds.addRefund(billId: id, amountCents: 8000, occurredAt: at);
      if (!after) {
        await refund();
      }
      try {
        final plan = await change(id, 5000);
        if (after) {
          await refund();
        }
        await agent.execute(plan);
      } on AgentActionException {
        /* 可拒绝过期预览。 */
      }
      final row = (await bills.getAllItems()).single;
      expect(row.refundedCents, 8000);
      expect(row.netAmountCents, greaterThanOrEqualTo(0));
    });
  }
  test('X02 账单预览后被人工修改，拒绝旧提交', () async {
    final id = await add();
    final plan = await change(id, 9000);
    await manual(id);
    await expectLater(
      agent.execute(plan),
      throwsA(isA<AgentActionException>()),
    );
    expect((await bills.getBill(id))!.amount, 12000);
  });
  for (final op in ['bill.update', 'reimburse.update', 'refund.create']) {
    test('X03 撤销 $op 应保留后续人工修改', () async {
      final id = await add();
      final plan = switch (op) {
        'bill.update' => await change(id, 9000),
        'reimburse.update' => await prepare(op, {
          'bill_id': id,
          'status': 'done',
          'reimbursed_amount_cents': 1000,
        }),
        _ => await prepare(op, {'bill_id': id, 'amount_cents': 1000}),
      };
      final result = await agent.execute(plan);
      switch (op) {
        case 'bill.update':
          await manual(id);
        case 'reimburse.update':
          await bills.updateReimbursement(
            billId: id,
            status: ReimburseStatus.done,
            reimbursedCents: 3000,
            reimburseNote: '人工核对',
          );
        case 'refund.create':
          await refunds.updateRefund(
            id: (await refunds.getRefunds(id)).single.id,
            amountCents: 3000,
            occurredAt: at,
            reason: '人工核对',
          );
      }
      await undoIfAllowed(result);
      final row = (await bills.getBill(id))!;
      switch (op) {
        case 'bill.update':
          expect([row.amount, row.note], [12000, '人工核对']);
        case 'reimburse.update':
          expect([row.reimbursedAmount, row.reimburseNote], [3000, '人工核对']);
        case 'refund.create':
          expect((await refunds.getRefunds(id)).map((r) => r.amount), [3000]);
      }
    });
  }
  for (final stage in ['preview', 'undo', 'created']) {
    test('X04 预算人工修改后保留最新金额 $stage', () async {
      if (stage != 'created') {
        await budgets.createBudget(
          ledgerId: ledger,
          period: BudgetPeriod.monthly,
          amountCents: 10000,
        );
      }
      final plan = await prepare('budget.set', {
        'amount_cents': 20000,
        'period': 'monthly',
      });
      final result = stage == 'preview' ? null : await agent.execute(plan);
      final id = (await budgets.getBudgets()).single.id;
      await budgets.updateBudget(
        id: id,
        period: BudgetPeriod.monthly,
        amountCents: 30000,
      );
      if (result != null) {
        await undoIfAllowed(result);
      } else {
        try {
          await agent.execute(plan);
        } on AgentActionException {
          /* 拒绝过期提交。 */
        }
      }
      expect((await budgets.getBudgets()).map((b) => b.amount), [30000]);
    });
  }
  test('X05 批量报销预览和完成笔数与实际变更一致', () async {
    final ids = [await add(), await add()];
    await refunds.addRefund(
      billId: ids.last,
      amountCents: 10000,
      occurredAt: at,
    );
    final plan = await batch(ids);
    final result = await agent.execute(plan);
    final done = (await bills.getBillsByIds(ids))
        .where((b) => b.reimburseStatus == ReimburseStatus.done)
        .map((b) => b.id)
        .toList();
    expect(done, [ids.first]);
    expect(
      plan.billIds,
      done,
      reason: '${plan.summary} / ${result.cardSummary}',
    );
  });
  for (final stage in ['stale', 'abort', 'undo']) {
    test('X06 批量修改事务和撤销 $stage', () async {
      final ids = [await add(), await add()];
      final plan = await batch(ids);
      if (stage == 'stale') {
        await manual(ids.last);
        await expectLater(
          agent.execute(plan),
          throwsA(isA<AgentActionException>()),
        );
      } else if (stage == 'abort') {
        await db.customStatement('DELETE FROM sync_outbox');
        await db.customStatement(
          """CREATE TRIGGER stop_second BEFORE UPDATE ON bills WHEN (SELECT count(*) FROM bills WHERE reimburse_status='done')=1 BEGIN SELECT RAISE(ABORT,'second write'); END""",
        );
        await expectLater(
          agent.execute(plan),
          throwsA(predicate((e) => e.toString().contains('second write'))),
        );
        expect(await db.select(db.syncOutbox).get(), isEmpty);
      } else {
        final result = await agent.execute(plan);
        await manual(ids.last);
        await agent.undo(result.undo);
      }
      final rows = await bills.getBillsByIds(ids);
      expect(
        rows.singleWhere((b) => b.id == ids.first).reimburseStatus,
        ReimburseStatus.none,
      );
      final last = rows.singleWhere((b) => b.id == ids.last);
      expect(last.amount, stage == 'abort' ? 10000 : 12000);
      expect(
        last.reimburseStatus,
        stage == 'undo' ? ReimburseStatus.done : ReimburseStatus.none,
      );
    });
  }
  for (final input in [
    {'period': 'weekly', 'amount_cents': 500},
    {'period': 'monthly', 'amount_cents': 12.9},
  ]) {
    test('X07 拒绝无效预算参数 $input', () async {
      try {
        final plan = await prepare('budget.set', input);
        fail('无效输入被转换为 ${plan.normalized}');
      } on AgentActionException {
        expect(await budgets.getBudgets(), isEmpty);
      }
    });
  }
  for (final fault in [
    'double',
    'log',
    'replay',
    'both',
    'expiry',
    'undoLog',
  ]) {
    test('X08 退款确认与日志故障 $fault', () async {
      // ignore: invalid_use_of_visible_for_testing_member
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final id = await add();
      final plan = await prepare('refund.create', {
        'bill_id': id,
        'amount_cents': 1000,
      });
      final msg = AssistantMessage(
        id: 1,
        fromUser: false,
        text: '退款',
        createdAt: at,
      )..actions = [AssistantAction(plan)];
      await db.customStatement(
        'INSERT INTO assistant_messages(id,body_json) VALUES(1,?)',
        [jsonEncode(msg.toJson())],
      );
      Future<ProviderContainer> boot({bool initial = true}) async {
        final c = ProviderContainer(
          overrides: [
            appDatabaseProvider.overrideWithValue(db),
            sharedPreferencesProvider.overrideWithValue(prefs),
            ledgerIdentityProvider.overrideWithValue(LedgerIdentity.local),
          ],
        );
        await c.read(assistantProvider.notifier).syncWithStorage();
        if (initial) {
          expect(
            c.read(assistantProvider).single.actions.single.status,
            AgentCardStatus.pending,
          );
        }
        return c;
      }

      final c = await boot();
      final ctl = c.read(assistantProvider.notifier);
      if (fault == 'log' || fault == 'both') {
        await db.customStatement(
          """CREATE TRIGGER stop_log BEFORE UPDATE ON ai_action_logs WHEN NEW.status='done' BEGIN SELECT RAISE(ABORT,'log write'); END""",
        );
      }
      if (['replay', 'both', 'expiry'].contains(fault)) {
        await db.customStatement(
          """CREATE TRIGGER stop_card BEFORE INSERT ON assistant_messages BEGIN SELECT RAISE(ABORT,'card write'); END""",
        );
      }
      await Future.wait([
        ctl.confirmAction(1, 'a'),
        if (fault == 'double') ctl.confirmAction(1, 'a'),
      ]);
      await ctl.syncWithStorage();
      final card = c.read(assistantProvider).single.actions.single;
      final status = card.status;
      final log = (await agent.recentLogs()).single;
      final count = (await refunds.getRefunds(id)).length;
      debugPrint('X08 $fault card=$status log=${log.status} refunds=$count');
      if (fault == 'undoLog') {
        await db.customStatement(
          """CREATE TRIGGER stop_undo BEFORE UPDATE ON ai_action_logs WHEN NEW.status='undone' BEGIN SELECT RAISE(ABORT,'undo log write'); END""",
        );
        await ctl.undoAction(1, 'a');
        await ctl.syncWithStorage();
        final state = [
          card.status.name,
          (await agent.recentLogs()).single.status,
          (await refunds.getRefunds(id)).length,
        ];
        c.dispose();
        expect(
          state,
          anyOf(equals(['undone', 'undone', 0]), equals(['done', 'done', 1])),
        );
        return;
      }
      c.dispose();
      if (fault == 'log') {
        expect([
          status.name,
          log.status,
          count,
        ], anyOf(equals(['failed', 'failed', 0]), equals(['done', 'done', 1])));
        return;
      }
      if (fault == 'double') {
        expect([status.name, log.status, count], ['done', 'done', 1]);
        return;
      }
      await db.customStatement('DROP TRIGGER stop_card');
      if (fault == 'both') {
        await db.customStatement('DROP TRIGGER stop_log');
      }
      if (fault == 'expiry') {
        for (int i = 0; i < 200; i++) {
          final next = await agent.createLog(
            messageId: 'later$i',
            action: plan.action,
            argsHash: agent.argsHash(plan.action),
            previewJson: '{}',
          );
          await agent.markLogFailed(next, 'synthetic');
        }
        final recent = await agent.recentLogs();
        expect(recent, hasLength(200));
        expect(recent.where((l) => l.name == 'refund.create' && l.status == 'done'), isEmpty);
      }
      final restarted = await boot(initial: false);
      addTearDown(restarted.dispose);
      final retry = restarted.read(assistantProvider.notifier);
      await retry.confirmAction(1, 'a');
      await retry.syncWithStorage();
      expect((await refunds.getRefunds(id)).map((r) => r.amount), [1000]);
    });
  }

  test('X09 撤销旧删除不能复活后续独立删除的账单', () async {
    final id = await add();
    final result = await agent.execute(
      await prepare('bill.delete', {
        'bill_ids': [id],
      }),
    );
    expect(await bills.restoreBills([id]), 1);
    await manual(id);
    await bills.softDeleteBill(id);
    await undoIfAllowed(result);
    expect(await bills.getAllItems(), isEmpty);
  });
  test('X10 批量预览后目标账户被删除，不能继续关联', () async {
    final accounts = AccountRepository(db);
    final account = await accounts.createAccount(ledgerId: ledger, name: '临时卡');
    final ids = [await add(), await add()];
    final plan = await prepare('bill.batch_update', {
      'bill_ids': ids,
      'patch': {'account': '临时卡'},
    });
    await accounts.deleteAccount(account);
    try {
      await agent.execute(plan);
    } on AgentActionException {
      /* 应拒绝目标失效。 */
    }
    final rows = await bills.getBillsByIds(ids);
    expect(rows.map((b) => b.accountId), [null, null]);
  });
  test('X11 调高金额后新增退款，撤销不能造成负净额', () async {
    final id = await add();
    final result = await agent.execute(await change(id, 15000));
    await refunds.addRefund(billId: id, amountCents: 12000, occurredAt: at);
    await undoIfAllowed(result);
    final row = (await bills.getAllItems()).single;
    expect(row.refundedCents, 12000);
    expect(row.netAmountCents, greaterThanOrEqualTo(0));
  });
  test('X12 超过批量上限应在预览阶段拒绝', () async {
    await expectLater(
      prepare('bill.delete', {
        'bill_ids': List.generate(
          AgentActionExecutor.maxBatchBills + 1,
          (i) => i + 1,
        ),
      }),
      throwsA(
        isA<AgentActionException>().having(
          (e) => e.message,
          'message',
          contains('最多'),
        ),
      ),
    );
  });
  test('X13 非整数账单编号不能截断后指向另一笔账单', () async {
    final id = await add();
    try {
      final plan = await prepare('bill.delete', {
        'bill_ids': [id + 0.9],
      });
      fail('输入 ${id + 0.9} 得到删除目标 ${plan.billIds}');
    } on AgentActionException {
      expect(await bills.getBill(id), isNotNull);
    }
  });
  test('P16 批量删除和批量修改预览耗时与快照大小', () async {
    await db.customStatement(
      """WITH RECURSIVE nums(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM nums WHERE i<1000)
 INSERT INTO bills(uuid,ledger_id,type,amount,occurred_at,created_at,updated_at,device_id)
 SELECT 'preview-'||i,$ledger,'expense',100,1700000000,1700000000,1700000000,'test' FROM nums""",
    );
    final ids = (await db.select(db.bills).get()).map((b) => b.id);
    for (final n in [100, 1000]) {
      final selected = ids.take(n).toList();
      for (final op in ['bill.delete', 'bill.batch_update']) {
        final times = <int>[];
        int size = 0;
        for (int i = 0; i < 6; i++) {
          final watch = Stopwatch()..start();
          final plan = op == 'bill.delete'
              ? await prepare(op, {'bill_ids': selected})
              : await batch(selected);
          if (i > 0) {
            times.add(watch.elapsedMicroseconds);
          }
          expect(plan.billIds.toSet(), selected.toSet());
          size = utf8.encode(jsonEncode(plan.toPreviewJson())).length;
        }
        times.sort();
        debugPrint(
          'P16 n=$n op=$op median_ms=${times[2] / 1000} preview_bytes=$size',
        );
      }
    }
    expect(await bills.getAllItems(), hasLength(1000));
  });

  test('P17 批量操作撤销日志达到上限后的读取与保留范围', () async {
    await db.customStatement(
      """WITH RECURSIVE nums(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM nums WHERE i<1000)
 INSERT INTO bills(uuid,ledger_id,type,amount,occurred_at,created_at,updated_at,device_id)
 SELECT 'history-'||i,$ledger,'expense',100,1700000000,1700000000,1700000000,'test' FROM nums""",
    );
    final ids = (await db.select(db.bills).get()).map((b) => b.id).toList();
    final plan = await batch(ids);
    final result = await agent.execute(plan);
    final undo = jsonEncode(result.undo);
    final hash = agent.argsHash(plan.action);
    final preview = jsonEncode(plan.toPreviewJson());
    // 只执行一次实际业务操作，复制生成的快照以隔离日志体积和读取成本。
    for (int i = 0; i < 201; i++) {
      final id = await agent.createLog(
        messageId: 'm$i',
        action: plan.action,
        argsHash: hash,
        previewJson: preview,
      );
      await agent.markLogDone(id, undo);
      if (i != 9 && i != 200) continue;
      for (final limit in (i == 9 ? [200] : [20, 200])) {
        final expected = i == 9 ? 10 : limit;
        final times = <int>[];
        for (int j = 0; j < 6; j++) {
          final watch = Stopwatch()..start();
          final logs = await agent.recentLogs(limit: limit);
          if (j > 0) {
            times.add(watch.elapsedMicroseconds);
          }
          expect(logs, hasLength(expected));
          expect(logs.last.messageId, 'm${i + 1 - expected}');
          expect(logs.first.undoJson, undo);
        }
        final summaryTimes = <int>[];
        for (var j = 0; j < 6; j++) {
          final watch = Stopwatch()..start();
          final summaries = await agent.readRecentLogSummaries(limit: limit);
          if (j > 0) summaryTimes.add(watch.elapsedMicroseconds);
          expect(summaries, hasLength(expected));
          expect(summaries.every((row) => row.status == 'done' && row.name == plan.action.name), isTrue);
        }
        summaryTimes.sort();
        times.sort();
        debugPrint(
          'P17 read=$expected inserted=${i + 1} undo_bytes=${utf8.encode(undo).length} summary_ms=${summaryTimes[2] / 1000} full_ms=${times[2] / 1000}',
        );
      }
    }
  });
}
