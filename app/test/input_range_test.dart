import 'package:chengtuan_ledger/ai/agent_actions.dart';
import 'package:chengtuan_ledger/ai/assistant_api.dart';
import 'package:chengtuan_ledger/ai/assistant_query_runner.dart';
import 'package:chengtuan_ledger/ai/bill_export.dart';
import 'package:chengtuan_ledger/core/utils/money.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

Future<({AppDatabase db, int ledgerId})> _setup() async {
  final db = AppDatabase(NativeDatabase.memory(), deviceId: 'input-range');
  await seedIfNeeded(db, now: DateTime(2026, 12, 1));
  final ledger = (await db.select(db.ledgers).get()).first;
  return (db: db, ledgerId: ledger.id);
}

AgentAction _action(String name, Map<String, dynamic> args) =>
    AgentAction(id: 'a', name: name, risk: agentActionRisk(name), arguments: args);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('金额元转分：int64 上限内精确，越界返回 null', () {
    expect(parseYuanToCents('0.01'), 1);
    expect(parseYuanToCents('18.5'), 1850);
    expect(parseYuanToCents('92233720368547758.07'), 0x7fffffffffffffff);
    expect(parseYuanToCents('92233720368547758.08'), isNull);
    expect(parseYuanToCents('184467440737095516.17'), isNull);
    expect(parseYuanToCents('99999999999999999999'), isNull);
    expect(parseYuanToCents('abc'), isNull);
    expect(yuanNumberToCents(12.5), 1250);
    expect(yuanNumberToCents(1e20), isNull);
  });

  test('搜索超长数字只当文字，不命中一分钱也不崩溃', () async {
    final s = await _setup();
    addTearDown(s.db.close);
    await BillRepository(s.db).createBill(
      ledgerId: s.ledgerId,
      type: BillType.expense,
      amountCents: 1,
      occurredAt: DateTime(2026),
      title: '一分钱',
    );
    final items = await BillRepository(s.db).getAllItems();
    for (final query in ['184467440737095516.17', '99999999999999999999']) {
      expect(filterBills(items, const [], query: query), isEmpty);
    }
    expect(filterBills(items, const [], query: '0.01').single.bill.title, '一分钱');
  });

  test('导出 CSV 按整数分格式化，保留引号、换行和空值', () async {
    final s = await _setup();
    addTearDown(s.db.close);
    const cents = 9007199254740993;
    await BillRepository(s.db).createBill(
      ledgerId: s.ledgerId,
      type: BillType.expense,
      amountCents: cents,
      occurredAt: DateTime(2026),
      title: '茶,"热"\n杯',
    );
    final csv = billsToCsv(
      await BillRepository(s.db).getAllItems(),
      await AssistantBillMatcher.load(s.db),
    );
    expect(csv, contains('"茶,""热""\n杯"'));
    final amount = formatCents(cents);
    expect(csv, contains(',$amount,,,$amount,'));
  });

  test('助手日期范围拒绝无效和倒序，有效范围保留', () {
    expect(
      AssistantRange.fromJson({'start': '2026-02-29', 'end': '2026-03-02'}),
      isNull,
    );
    expect(
      AssistantRange.fromJson({'start': '2026-12-31', 'end': '2026-12-01'}),
      isNull,
    );
    final ok = AssistantRange.fromJson({
      'label': '闰日',
      'start': '2024-02-29',
      'end': '2024-02-29',
    });
    expect(ok?.toJson(), {
      'label': '闰日',
      'start': '2024-02-29',
      'end': '2024-02-29',
    });
  });

  test('全部时间覆盖 2100 年以后的账单且 JSON 往返不变', () async {
    final s = await _setup();
    addTearDown(s.db.close);
    final all = AssistantRange.all();
    final round = AssistantRange.fromJson(all.toJson());
    expect(round, isNotNull);
    expect(round!.isAll, isTrue);
    expect(round.toJson(), all.toJson());
    await BillRepository(s.db).createBill(
      ledgerId: s.ledgerId,
      type: BillType.expense,
      amountCents: 501,
      occurredAt: DateTime(2100, 12, 31),
    );
    final result = await runAssistantQuery(
      s.db,
      AssistantQuery(type: 'all', ranges: [all]),
    );
    expect(result.ranges.single.expenseNet, 501);
    final payloadRange = (result.payload['ranges'] as List).single as Map;
    expect(payloadRange.containsKey('start'), isFalse);
    expect(payloadRange.containsKey('end'), isFalse);
  });

  test('助手查询拒绝无效或倒序日期，并把原因报给模型', () async {
    final s = await _setup();
    addTearDown(s.db.close);
    final executor = AgentActionExecutor(s.db);
    for (final args in [
      {
        'ranges': [
          {'label': 'x', 'start': '2026-02-29', 'end': '2026-03-02'},
        ],
      },
      {
        'ranges': [
          {'label': 'x', 'start': '2026-12-31', 'end': '2026-12-01'},
        ],
      },
      {'date_from': '2026-02-29'},
      {'date_from': '2026-12-31', 'date_to': '2026-12-01'},
    ]) {
      final name = args.containsKey('ranges') ? 'bill.query' : 'bill.find';
      await expectLater(
        executor.runRead(_action(name, args)),
        throwsA(
          isA<AgentActionException>().having(
            (e) => e.message,
            'message',
            contains('日期'),
          ),
        ),
      );
    }
    final ok = await executor.runRead(
      _action('bill.query', {
        'ranges': [
          {'label': 'x', 'start': '2024-02-29', 'end': '2024-02-29'},
        ],
        'type': 'all',
      }),
    );
    expect(ok.data['ranges'], hasLength(1));
  });

  test('助手动作参数拒绝非整数编号、金额和数量，接受整数值 double', () async {
    final s = await _setup();
    addTearDown(s.db.close);
    final executor = AgentActionExecutor(s.db);
    final billId = await BillRepository(s.db).createBill(
      ledgerId: s.ledgerId,
      type: BillType.expense,
      amountCents: 10000,
      occurredAt: DateTime(2026, 1, 1),
    );
    Future<AgentPreparedAction> prepare(
      String name,
      Map<String, dynamic> args,
    ) => executor.prepare(_action(name, args));

    for (final input in [
      {'period': 'weekly', 'amount_cents': 500},
      {'period': 'monthly', 'amount_cents': 12.9},
      {'period': 'monthly', 'amount_cents': '12.9'},
    ]) {
      await expectLater(
        prepare('budget.set', input),
        throwsA(isA<AgentActionException>()),
      );
    }
    final budget = await prepare('budget.set', {
      'period': 'monthly',
      'amount_cents': 500.0,
    });
    expect(budget.normalized['amount_cents'], 500);
    expect(budget.normalized['period'], 'monthly');

    for (final id in [billId + 0.9, '${billId + 0.9}']) {
      await expectLater(
        prepare('bill.delete', {
          'bill_ids': [id],
        }),
        throwsA(isA<AgentActionException>()),
      );
    }
    final deleted = await prepare('bill.delete', {
      'bill_ids': [billId.toDouble()],
    });
    expect(deleted.billIds, [billId]);

    await expectLater(
      prepare('bill.update', {
        'bill_id': billId,
        'patch': {'amount_cents': '12.9'},
      }),
      throwsA(isA<AgentActionException>()),
    );
    await expectLater(
      prepare('bill.update', {
        'bill_id': billId + 0.5,
        'patch': {'note': 'x'},
      }),
      throwsA(isA<AgentActionException>()),
    );
    await expectLater(
      prepare('refund.create', {'bill_id': billId, 'amount_cents': 10.5}),
      throwsA(isA<AgentActionException>()),
    );
    await expectLater(
      prepare('config.update', {
        'changes': [
          {'do': 'item.add', 'name': '纸尿裤', 'quantity': 1.5},
        ],
      }),
      throwsA(isA<AgentActionException>()),
    );
    final item = await prepare('config.update', {
      'changes': [
        {'do': 'item.add', 'name': '纸尿裤', 'quantity': 2.0},
      ],
    });
    expect((item.normalized['changes'] as List).single['quantity'], 2);
  });
}
