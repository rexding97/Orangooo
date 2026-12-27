import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/recurring/recurring_generator.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/budget_repository.dart';
import 'package:chengtuan_ledger/data/repositories/category_repository.dart';
import 'package:chengtuan_ledger/data/repositories/recurring_repository.dart';
import 'package:chengtuan_ledger/sync/sync_service.dart';

import 'sync_test_helpers.dart';

const _server = 'https://ledger.test';

/// 同步途中、断网、服务器恢复这些时候，账不能丢、不能多、不能复活。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeSyncBackend backend;
  setUp(() => backend = FakeSyncBackend());

  Future<TestDevice> phone(String name) async {
    final d = await createTestDevice(backend, name);
    addTearDown(d.dispose);
    await d.service.login(serverUrl: _server, username: 'demo', password: 'demo-pass');
    await syncUntilIdle(d);
    return d;
  }

  Future<Bill> bill(TestDevice d, int id) =>
      (d.db.select(d.db.bills)..where((b) => b.id.equals(id))).getSingle();

  Future<void> rename(TestDevice d, int id, String note) async {
    final now = await bill(d, id);
    await (d.db.update(d.db.bills)..where((b) => b.id.equals(id))).write(
      BillsCompanion(note: Value(note), updatedAt: Value(DateTime.now()), rev: Value(now.rev + 1)),
    );
  }

  String? serverNote(String uuid) =>
      backend.recordsForTable('bills').where((r) => r.uuid == uuid).single.data['note'] as String?;

  test('跨批次出队保留上传期间的变更，外键和整库导出一致', () async {
    final a = await phone('batches');
    final engine = a.service.engine;
    final ledger = await a.db.select(a.db.ledgers).getSingle();
    await a.db.customStatement('''
      WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<513)
      INSERT INTO bills(uuid,ledger_id,type,amount,occurred_at,created_at,updated_at,device_id)
      SELECT 'batch-'||i,?,'expense',i,1700000000,1700000000,1700000000,'seed' FROM n
    ''', [ledger.id]);
    final sent = await engine.pendingRecords();
    final bills = sent.where((e) => e.table == 'bills').toList();
    expect(bills, hasLength(513));
    final exported = {for (final row in await engine.exportAllRecords()) row.uuid: row};
    for (final row in bills) {
      expect(row.data['ledger_uuid'], ledger.uuid);
      expect(row.toJson(), exported[row.uuid]!.toJson());
    }
    await a.db.customStatement("UPDATE bills SET rev=rev+1, note='edited' WHERE uuid=?", [bills.last.uuid]);
    await engine.clearPushed(sent);
    final remaining = (await engine.pendingRecords()).single;
    expect(remaining.uuid, bills.last.uuid);
    expect(remaining.data['note'], 'edited');
  });

  test('上传途中又改了这笔：改动留得住，也传得上去', () async {
    final a = await phone('a');
    final id = await addTestBill(a, merchant: '早餐', amountCents: 500, attachmentCount: 0);
    await syncUntilIdle(a);
    await rename(a, id, '第一次改');
    backend.duringPush = () => rename(a, id, '第二次改');
    await syncUntilIdle(a);

    expect((await bill(a, id)).note, '第二次改');
    expect(serverNote((await bill(a, id)).uuid), '第二次改');
    expect(await a.service.engine.pendingCount(), 0);
  });

  test('上传途中删掉这笔：不会又回来', () async {
    final a = await phone('a');
    final id = await addTestBill(a, merchant: '早餐', amountCents: 500, attachmentCount: 0);
    await syncUntilIdle(a);
    await rename(a, id, '改一下');
    backend.duringPush = () => BillRepository(a.db).softDeleteBill(id);
    await syncUntilIdle(a);

    expect((await bill(a, id)).deletedAt, isNotNull);
    final uuid = (await bill(a, id)).uuid;
    expect(backend.recordsForTable('bills').where((r) => r.uuid == uuid).single.isDeleted, isTrue);
  });

  test('两台手机各建了一个同周期预算：同步照常，最后只留一个', () async {
    final a = await phone('a');
    final b = await phone('b');
    for (final (d, cents) in [(a, 100000), (b, 200000)]) {
      final ledger = (await d.db.select(d.db.ledgers).get()).single;
      await BudgetRepository(d.db).createBudget(ledgerId: ledger.id, period: BudgetPeriod.monthly, amountCents: cents);
    }
    await syncUntilIdle(a);
    await syncUntilIdle(b);
    await syncUntilIdle(a);
    await addTestBill(a, merchant: '之后记的', amountCents: 700, attachmentCount: 0);
    await syncUntilIdle(a);
    await syncUntilIdle(b);

    expect(b.service.state, SyncState.idle, reason: b.service.lastError);
    expect((await activeBills(b)).map((x) => x.merchant), contains('之后记的'));
    Future<List<String>> budgets(TestDevice d) async => [
      for (final x in await d.db.select(d.db.budgets).get())
        if (x.deletedAt == null) '${x.uuid}:${x.amount}',
    ];
    expect(await budgets(a), hasLength(1));
    expect(await budgets(b), await budgets(a));
  });

  test('拉到一半断网：缺上级的账单下次还在', () async {
    final a = await phone('a');
    final b = await phone('b');
    final ledger = (await a.db.select(a.db.ledgers).get()).single;
    final categories = CategoryRepository(a.db);
    final category = await categories.createCategory(
      ledgerId: ledger.id,
      kind: CategoryKind.expense,
      name: '露营',
      iconType: 'builtin',
      iconRef: 'other',
    );
    await syncUntilIdle(a);
    for (var i = 0; i < 3; i++) {
      await BillRepository(a.db).createBill(
        ledgerId: ledger.id,
        type: BillType.expense,
        amountCents: 100 + i,
        categoryId: category,
        occurredAt: DateTime(2026, 12, 18),
        note: '露营$i',
      );
    }
    await syncUntilIdle(a);
    // 改名让分类排到账单后面去。
    await categories.updateCategory(id: category, name: '露营装备');
    await syncUntilIdle(a);

    backend.pageLimit = 3;
    backend.failPullAt = backend.pullCalls + 2;
    await syncUntilIdle(b);
    backend.failPullAt = null;
    await syncUntilIdle(b);

    expect((await activeBills(b)).where((x) => x.note.startsWith('露营')), hasLength(3));
  });

  test('服务器从备份恢复：新账照样收得到，备份之后的账会补传回去', () async {
    final a = await phone('a');
    final b = await phone('b');
    await addTestBill(a, merchant: '备份前', amountCents: 100, attachmentCount: 0);
    await syncUntilIdle(a);
    await syncUntilIdle(b);
    final saved = backend.snapshot();
    for (var i = 0; i < 3; i++) {
      await addTestBill(a, merchant: '备份后$i', amountCents: 200 + i, attachmentCount: 0);
    }
    await syncUntilIdle(a);
    await syncUntilIdle(b);

    backend.restore(saved);
    await addTestBill(b, merchant: '恢复后', amountCents: 300, attachmentCount: 0);
    await syncUntilIdle(b);
    await syncUntilIdle(a);
    await syncUntilIdle(b);

    const all = ['备份前', '备份后0', '备份后1', '备份后2', '恢复后'];
    for (final d in [a, b]) {
      expect((await activeBills(d)).map((x) => x.merchant).where(all.contains).toList()..sort(), [...all]..sort());
    }
    expect(backend.recordsForTable('bills').map((r) => r.data['merchant']), containsAll(all));
  });

  test('删掉的周期账单，另一台手机补生成时不会让它复活', () async {
    final a = await phone('a');
    final b = await phone('b');
    final ledger = (await a.db.select(a.db.ledgers).get()).single;
    final start = DateTime.now().subtract(const Duration(days: 3));
    await RecurringRepository(a.db).createRule(
      ledgerId: ledger.id,
      frequency: RecurringFrequency.monthly,
      startDate: DateTime(start.year, start.month, start.day),
      type: BillType.expense,
      amountCents: 3000,
      merchant: '房租',
    );
    // B 早就同步到了这条规则，但这一期还没生成。
    final rules = [
      for (final r in await a.service.engine.pendingRecords())
        if (r.table == 'recurring_rules') r,
    ];
    await b.service.engine.applyRemoteRecords(rules);
    await RecurringGenerator(a.db).generateDue();
    final generated = (await activeBills(a)).singleWhere((x) => x.merchant == '房租');
    await BillRepository(a.db).softDeleteBill(generated.id);
    await syncUntilIdle(a);

    // B 过一会儿才打开 App：先补生成，再同步。
    final made = await RecurringGenerator(b.db).generateDue(now: DateTime.now().add(const Duration(seconds: 5)));
    expect(made.generatedCount, 1);
    await syncUntilIdle(b);
    await syncUntilIdle(a);

    expect((await activeBills(a)).where((x) => x.merchant == '房租'), isEmpty);
    expect((await activeBills(b)).where((x) => x.merchant == '房租'), isEmpty);
  });
}
