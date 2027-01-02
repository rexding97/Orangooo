import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/recurring/recurring_generator.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/models.dart';
import 'package:chengtuan_ledger/data/repositories/recurring_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/sync/sync_engine.dart';
import 'package:chengtuan_ledger/sync/sync_models.dart';
import 'package:chengtuan_ledger/sync/sync_service.dart';

import 'sync_test_helpers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('billDisplayTitle：title 优先，否则分类名，再否则类型名；商户不参与', () async {
    final db = AppDatabase(NativeDatabase.memory(), deviceId: 'device-title');
    addTearDown(db.close);
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    final ledger = (await db.select(db.ledgers).get()).first;
    final cats = await db.select(db.categories).get();
    final coffee =
        cats.firstWhere((c) => c.name == '咖啡' && c.kind == CategoryKind.expense);
    final repo = BillRepository(db);
    final withTitle = await repo.createBill(
      ledgerId: ledger.id,
      type: BillType.expense,
      amountCents: 2350,
      categoryId: coffee.id,
      occurredAt: DateTime(2026, 12, 18),
      merchant: '瑞幸咖啡（滨江龙湖店）',
      title: '生椰拿铁',
    );
    final noTitle = await repo.createBill(
      ledgerId: ledger.id,
      type: BillType.expense,
      amountCents: 1000,
      categoryId: coffee.id,
      occurredAt: DateTime(2026, 12, 18),
      merchant: '星巴克咖啡',
    );
    final uncategorized = await repo.createBill(
      ledgerId: ledger.id,
      type: BillType.income,
      amountCents: 500,
      occurredAt: DateTime(2026, 12, 18),
      merchant: '神秘收入',
    );
    final rows = {for (final b in await db.select(db.bills).get()) b.id: b};
    expect(billDisplayTitle(rows[withTitle]!, coffee), '生椰拿铁');
    expect(billDisplayTitle(rows[noTitle]!, coffee), '咖啡');
    expect(billDisplayTitle(rows[uncategorized]!, null), '收入');
    expect(billDisplayTitle(rows[noTitle]!, null), '支出');

    // 搜索按 title 命中也命中（商户仍可搜）。
    expect(
      filterBills(await repo.getAllItems(), await db.select(db.categories).get(), query: '生椰').map((it) => it.bill.id),
      [withTitle],
    );
    expect(
      filterBills(await repo.getAllItems(), await db.select(db.categories).get(), query: '星巴克').map((it) => it.bill.id),
      [noTitle],
    );
  });

  test('v2 库升级到 v6：账单与周期规则有 title 列，老数据标题为空', () async {
    final tmp = await Directory.systemTemp.createTemp('chengtuan_v2_to_v6_');
    addTearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });
    final file = File('${tmp.path}/ledger.sqlite');
    File('test/fixtures/ledger_v2.sqlite').copySync(file.path);
    final db = AppDatabase(NativeDatabase(file), deviceId: 'device-migrate-v6');
    addTearDown(db.close);
    final bills = await db.select(db.bills).get();
    expect(bills.length, 2);
    expect(bills.every((b) => b.title == ''), isTrue, reason: '老账单 title 保持空');
    final rules = await db.select(db.recurringRules).get();
    expect(rules, isEmpty);

    // 新列可写，并进入同步记录。
    final target = bills.first;
    await (db.update(db.bills)..where((b) => b.id.equals(target.id))).write(
      const BillsCompanion(title: Value('改造后的标题')),
    );
    final engine = SyncEngine(db: db, mediaStore: MediaStore(tmp));
    final pending = await engine.pendingRecords();
    final record = pending.firstWhere((r) => r.uuid == target.uuid);
    expect(record.data['title'], '改造后的标题');
  });

  test('老客户端发来没有 title 字段的账单记录：按空标题落库', () async {
    final device = await createTestDevice(FakeSyncBackend(), 'old-client');
    addTearDown(device.dispose);
    final engine = SyncEngine(db: device.db, mediaStore: device.store);
    final deferred = await engine.applyRemoteRecords([
      const SyncRecord(
        table: 'bills',
        uuid: 'old-client-bill-1',
        rev: 1,
        updatedAt: '2026-12-19T00:00:00.000Z',
        deviceId: 'old-device',
        data: {
          'type': 'expense',
          'amount': 1200,
          'occurred_at': '2026-12-18T12:00:00.000Z',
          'note': '旧客户端账单',
          'merchant': '老商户',
          'account': '现金',
          'ledger_uuid': 'not-found',
        },
      ),
    ]);
    expect(deferred, isEmpty);
    final bill = (await device.db.select(device.db.bills).get())
        .firstWhere((b) => b.uuid == 'old-client-bill-1');
    expect(bill.title, '');
    expect(bill.merchant, '老商户');
    expect(bill.note, '旧客户端账单');
  });

  test('标题同步往返：账单与周期规则的 title 推送后另一台能拉到', () async {
    final backend = FakeSyncBackend();
    TestDevice? cleanupA;
    TestDevice? cleanupB;
    try {
      final a = await createTestDevice(backend, 'A');
      cleanupA = a;
      await a.service.login(
        serverUrl: 'https://ledger.test',
        username: 'demo',
        password: 'demo-pass',
      );
      final ledger = (await a.db.select(a.db.ledgers).get()).first;
      final coffee = (await a.db.select(a.db.categories).get())
          .firstWhere((c) => c.name == '咖啡' && c.kind == CategoryKind.expense);
      final billId = await BillRepository(a.db).createBill(
        ledgerId: ledger.id,
        type: BillType.expense,
        amountCents: 2350,
        categoryId: coffee.id,
        occurredAt: DateTime(2026, 12, 18, 12),
        merchant: '瑞幸咖啡（滨江龙湖店）',
        title: '生椰拿铁',
      );
      final rule = await RecurringRepository(a.db).createRule(
        ledgerId: ledger.id,
        frequency: RecurringFrequency.monthly,
        startDate: DateTime(2099, 1, 1), // 不能到期，到期会自动生成账单再同步一轮
        type: BillType.expense,
        amountCents: 300000,
        merchant: '房东',
        title: '12 月房租',
      );
      await a.service.syncNow();
      expect(a.service.state, SyncState.idle);
      expect(a.service.pendingCount, 0);

      final aBill = (await a.db.select(a.db.bills).get()).firstWhere((b) => b.id == billId);
      final srvBill =
          backend.recordsForTable('bills').firstWhere((r) => r.uuid == aBill.uuid);
      expect(srvBill.data['title'], '生椰拿铁');
      final srvRule =
          backend.recordsForTable('recurring_rules').firstWhere((r) => r.uuid == rule.uuid);
      expect(srvRule.data['title'], '12 月房租');

      final b = await createTestDevice(backend, 'B');
      cleanupB = b;
      await b.service.login(
        serverUrl: 'https://ledger.test',
        username: 'xiaotuan',
        password: 'tt-pass',
      );
      final bBill = (await activeBills(b)).firstWhere((x) => x.uuid == aBill.uuid);
      expect(bBill.title, '生椰拿铁');
      expect(bBill.merchant, '瑞幸咖啡（滨江龙湖店）');
      final bRule = (await b.db.select(b.db.recurringRules).get())
          .firstWhere((r) => r.uuid == rule.uuid);
      expect(bRule.title, '12 月房租');
      expect(bRule.merchant, '房东');
    } finally {
      await cleanupA?.dispose();
      await cleanupB?.dispose();
    }
  });

  test('周期生成器生成的账单继承规则模板的 title', () async {
    final db = AppDatabase(NativeDatabase.memory(), deviceId: 'device-recur-title');
    addTearDown(db.close);
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    final ledger = (await db.select(db.ledgers).get()).first;
    final rule = await RecurringRepository(db).createRule(
      ledgerId: ledger.id,
      frequency: RecurringFrequency.monthly,
      startDate: DateTime(2026, 12, 1),
      type: BillType.expense,
      amountCents: 300000,
      merchant: '房东',
      title: '房租',
    );
    expect(rule.title, '房租');
    final generated = await RecurringGenerator(db).generateDue(now: DateTime(2026, 12, 15));
    expect(generated.generatedCount, 1);
    final bill = (await db.select(db.bills).get()).single;
    expect(bill.title, '房租');
    expect(bill.merchant, '房东');

    // 编辑规则可以改标题，后续期次继承新标题。
    await RecurringRepository(db).updateRule(
      id: rule.id,
      frequency: RecurringFrequency.monthly,
      everyN: 1,
      startDate: DateTime(2026, 12, 1),
      type: BillType.expense,
      amountCents: 320000,
      account: rule.account,
      accountId: rule.accountId,
      note: rule.note,
      merchant: rule.merchant,
      title: '新房租',
    );
    expect((await db.select(db.recurringRules).get()).single.title, '新房租');
  });
}
