import 'package:chengtuan_ledger/ai/agent_actions.dart';
import 'package:chengtuan_ledger/ai/assistant_api.dart';
import 'package:chengtuan_ledger/data/repositories/refund_repository.dart';
import 'package:chengtuan_ledger/data/repositories/item_repository.dart';
import 'package:chengtuan_ledger/data/repositories/savings_repository.dart';
import 'package:flutter_test/flutter_test.dart';

import '../test/sync_test_helpers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeSyncBackend backend;
  late TestDevice a;
  late TestDevice b;
  final at = DateTime(2026, 12, 18);
  Future<TestDevice> phone(String name) async {
    final d = await createTestDevice(backend, name);
    addTearDown(d.dispose);
    await d.service.login(
      serverUrl: 'https://ledger.test',
      username: 'demo',
      password: 'demo-pass',
    );
    await syncUntilIdle(d);
    return d;
  }

  setUp(() async {
    backend = FakeSyncBackend();
    a = await phone('first');
    b = await phone('second');
  });
  Future<void> sync() async {
    backend.online = true;
    for (final d in [a, b, a, b]) {
      await syncUntilIdle(d);
      expect(d.service.lastError, isNull);
    }
  }

  test('两端同步：删除预览后另一台新增退款，旧确认不能级联删除', () async {
    final id = await addTestBill(a, merchant: '橙子早餐', amountCents: 1000, memberId: await myMemberId(a));
    await sync();
    final agent = AgentActionExecutor(a.db);
    final plan = await agent.prepare(AgentAction(
      id: 'delete', name: 'bill.delete', risk: agentActionRisk('bill.delete'),
      arguments: {'bill_ids': [id]},
    ));
    final peerBill = (await activeBills(b)).single;
    await RefundRepository(b.db).addRefund(billId: peerBill.id, amountCents: 300, occurredAt: at);
    await sync();
    expect(await RefundRepository(a.db).getRefunds(id), hasLength(1));
    await expectLater(agent.execute(plan), throwsA(isA<AgentActionException>()));
    await sync();
    for (final device in [a, b]) {
      final bill = (await activeBills(device)).single;
      expect((await RefundRepository(device.db).getRefunds(bill.id)).single.amount, 300);
    }
  });

  test('I02 两台设备各自补货，合并库存和金额应能对上买入日志', () async {
    final ledger = (await a.db.select(a.db.ledgers).get()).single;
    await ItemRepository(a.db).createItem(
      ledgerId: ledger.id,
      name: '茶包',
      quantity: 1,
      totalCostCents: 100,
      purchasedAt: at,
    );
    await sync();
    backend.online = false;
    for (final (d, cost) in [(a, 200), (b, 300)]) {
      final r = ItemRepository(d.db);
      final id = (await r.getItemDetails()).single.item.id;
      await r.addBuy(
        itemId: id,
        quantity: 1,
        amountCents: cost,
        occurredAt: at,
      );
    }
    await sync();
    final results = <(int, int)>[];
    for (final d in [a, b]) {
      final detail = (await ItemRepository(d.db).getItemDetails()).single;
      expect(detail.buyLogs, hasLength(3));
      results.add((detail.item.quantity, detail.item.totalCost));
    }
    expect(results, [(3, 600), (3, 600)]);
  });
  test('G01 两台设备分别按本地余额取款，合并不能静默透支', () async {
    final ledger = (await a.db.select(a.db.ledgers).get()).single;
    final r = SavingsRepository(a.db);
    final id = await r.createGoal(
      ledgerId: ledger.id,
      name: '旅行',
      targetAmountCents: 50000,
    );
    await r.addEntry(goalId: id, amountCents: 10000, occurredAt: at);
    await sync();
    backend.online = false;
    for (final d in [a, b]) {
      final local = SavingsRepository(d.db);
      final goal = (await local.getGoalDetails()).single;
      expect(goal.savedCents, 10000);
      await local.addEntry(
        goalId: goal.goal.id,
        amountCents: -6000,
        occurredAt: at,
      );
    }
    await sync();
    final balances = <int>[];
    for (final d in [a, b]) {
      final result = (await SavingsRepository(d.db).getGoalDetails()).single;
      expect(result.entries, hasLength(3));
      balances.add(result.savedCents);
      // 2026-12-27 用户定的规则：余额照实为负，首页的「待核对」查询查得出目标和差额。
      final over = (await SavingsRepository(d.db).getOverdrawnGoals()).single;
      expect(over.goal.name, '旅行');
      expect(over.overdrawnCents, 2000);
    }
    expect(
      balances,
      everyElement(-2000),
      reason: '两笔流水都保留，不能只隐藏负值',
    );
  });
}
