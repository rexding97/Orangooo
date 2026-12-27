import 'dart:io';

import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:chengtuan_ledger/ai/import/import_file.dart';
import 'package:chengtuan_ledger/ai/import/import_workspace.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/repositories/account_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/item_repository.dart';
import 'package:chengtuan_ledger/data/repositories/refund_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late AppDatabase db;
  late int ledger;
  late BillRepository repo;
  final at = DateTime(2026, 12, 18, 23, 59, 30);
  setUp(() async {
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'operations');
    addTearDown(db.close);
    await seedIfNeeded(db, now: at);
    ledger = (await db.select(db.ledgers).get()).single.id;
    repo = BillRepository(db);
  });
  Future<int> bill({int? accountId}) => repo.createBill(
    ledgerId: ledger,
    amountCents: 1200,
    occurredAt: at,
    type: BillType.expense,
    accountId: accountId,
  );
  Future<ImportWorkspace> workspace(List<List<String>> rows) async {
    final file = ImportFile(
      name: '样例.csv',
      tables: [
        ImportTable('样例', [
          ['日期', '金额'],
          ...rows,
        ]),
      ],
    );
    final w = ImportWorkspace(id: 'sample', db: db, file: file);
    await w.open();
    await w.run(
      'draft = objects(tables[0], 0).map((o) => ({ row: o._row, time: o["日期"], type: "expense", amount: Number(o["金额"]), category: "餐饮/正餐" }));',
    );
    return w;
  }

  test('F01 同一份导入并发确认只写一次', () async {
    final w = await workspace([
      ['2026-12-02 09:00', '12'],
    ]);
    expect(w.chosen, hasLength(1));
    Future<void> submit() async {
      try {
        await w.commit();
      } on StateError catch (e) {
        expect(e.message, contains('已经导入'));
      }
    }

    await Future.wait([submit(), submit()]);
    expect((await db.select(db.bills).get()).length, 1);
  });
  test('F02 单行文件也能识别跨午夜一分钟的重复账单', () async {
    await bill();
    final w = await workspace([
      ['2026-12-19 00:00:30', '12'],
    ]);
    expect(w.ready.single.time.difference(at), const Duration(minutes: 1));
    expect(w.chosen, isEmpty);
  });
  test('F03 导入第二行写入失败时回滚，解除故障后可重试', () async {
    final w = await workspace([
      ['2026-12-02', '12'],
      ['2026-12-03', '13'],
    ]);
    expect(w.chosen, hasLength(2));
    await db.customStatement(
      "CREATE TRIGGER fail_insert BEFORE INSERT ON bills WHEN NEW.amount=1300 BEGIN SELECT RAISE(ABORT,'simulated_write'); END",
    );
    await expectLater(
      w.commit(),
      throwsA(predicate((e) => e.toString().contains('simulated_write'))),
    );
    expect(await db.select(db.bills).get(), isEmpty);
    expect(w.committed, isFalse);
    await db.customStatement('DROP TRIGGER fail_insert');
    expect(await w.commit(), hasLength(2));
    expect((await db.select(db.bills).get()).length, 2);
  });
  test('B01 同秒先删退款再删账单，撤销账单不能复活退款', () async {
    final id = await bill();
    final r = RefundRepository(db);
    final rid = await r.addRefund(billId: id, amountCents: 300, occurredAt: at);
    await r.softDeleteRefund(rid);
    await repo.batchDeleteBills([id]);
    // 强制两个独立操作落在相同的持久化秒，避免依赖测试启动时刻。
    await db.customStatement(
      'UPDATE refunds SET deleted_at=(SELECT deleted_at FROM bills WHERE id=?) WHERE id=?',
      [id, rid],
    );
    expect(await repo.restoreBills([id]), 1);
    expect((await r.getRefunds(id)).length, 0);
  });
  test('B02 批量编辑中途失败不保留前半批或新增同步任务', () async {
    final ids = [await bill(), await bill(), await bill()];
    await db.customStatement('DELETE FROM sync_outbox');
    await db.customStatement(
      "CREATE TRIGGER fail_update BEFORE UPDATE ON bills WHEN NEW.id=${ids[1]} BEGIN SELECT RAISE(ABORT,'simulated_batch'); END",
    );
    await expectLater(
      repo.batchSetReimbursement(ids, ReimburseStatus.done),
      throwsA(predicate((e) => e.toString().contains('simulated_batch'))),
    );
    expect(
      (await db.select(db.bills).get()).every(
        (b) => b.reimburseStatus == ReimburseStatus.none,
      ),
      isTrue,
    );
    expect(await db.customSelect('SELECT * FROM sync_outbox').get(), isEmpty);
  });
  test('B03 大批量读取不超过 SQLite 绑定参数上限', () async {
    final id = await bill();
    final ids = List.generate(40000, (i) => id + i);
    try {
      final result = await repo.getBillsByIds(ids);
      expect(result.single.id, id);
    } catch (e) {
      if (!e.toString().contains('too many SQL variables')) rethrow;
      fail('40000 个 ID 导致 too many SQL variables');
    }
  });
  test('C01 迁移账户后两端期初余额不变，月结余只算收支', () async {
    final accounts = AccountRepository(db);
    final from = await accounts.createAccount(
      ledgerId: ledger,
      name: '旧卡',
      initialBalanceCents: 10000,
    );
    final to = await accounts.createAccount(
      ledgerId: ledger,
      name: '新卡',
      initialBalanceCents: -500,
    );
    await bill(accountId: from);
    expect(await accounts.migrateAccount(fromId: from, toId: to), 1);
    expect((await accounts.getAccount(from))!.initialBalance, 10000);
    expect((await accounts.getAccount(to))!.initialBalance, -500);
    final summary = await repo.getMonthSummary(
      start: DateTime(2026, 12),
      end: DateTime(2027),
    );
    expect(summary.balanceCents, -1200);
    expect((await db.select(db.bills).get()).single.accountId, to);
  });
  test('C02 删除账单后删除账户，撤销账单不应挂回已删账户', () async {
    final accounts = AccountRepository(db);
    final id = await accounts.createAccount(ledgerId: ledger, name: '旧卡');
    final b = await bill(accountId: id);
    await repo.softDeleteBill(b);
    await accounts.deleteAccount(id);
    await repo.restoreBills([b]);
    final restored = (await repo.getBill(b))!;
    expect(
      restored.accountId == null ||
          await accounts.getAccount(restored.accountId!) != null,
      isTrue,
    );
  });
  test('I01 并发补货后的库存、累计成本应与流水一致', () async {
    final r = ItemRepository(db);
    final id = await r.createItem(
      ledgerId: ledger,
      name: '茶包',
      quantity: 1,
      totalCostCents: 100,
      purchasedAt: at,
    );
    await Future.wait([
      for (final cents in [200, 300])
        r.addBuy(itemId: id, quantity: 1, amountCents: cents, occurredAt: at),
    ]);
    final d = (await r.getItemDetail(id))!;
    expect(d.buyLogs, hasLength(3));
    expect((d.item.quantity, d.item.totalCost), (3, 600));
  });
  test('F04 附件关联写入失败不能同时留下已入账、报错和未释放的文件', () async {
    final tmp = await Directory.systemTemp.createTemp('import_');
    addTearDown(() => tmp.delete(recursive: true));
    final store = MediaStore(tmp);
    await store.ensureDirectories();
    var closed = false;
    final file = ImportFile(
      name: '账单.zip',
      tables: [
        const ImportTable('表格', [
          ['日期', '金额'],
          ['2026-12-01', '12'],
        ]),
      ],
      images: {'1.png': File('assets/demo/demo_1.png').readAsBytesSync},
      close: () {
        closed = true;
      },
    );
    final w = ImportWorkspace(id: 'f4', file: file, db: db);
    await w.open();
    await w.run(
      'draft=[{row:2,time:"2026-12-01",amount:12,type:"expense",category:"餐饮/正餐",images:["1.png"]}];',
    );
    expect(w.chosen.single.images, hasLength(1));
    await db.customStatement(
      "CREATE TRIGGER fail_attachment BEFORE INSERT ON attachments BEGIN SELECT RAISE(ABORT,'attachment_write'); END",
    );
    var failed = false;
    try {
      await w.commit(mediaStore: store);
    } catch (e) {
      if (!e.toString().contains('attachment_write')) rethrow;
      failed = true;
    }
    final count = (await db.select(db.bills).get()).length;
    debugPrint(
      'F04 error=$failed bills=$count committed=${w.committed} closed=$closed',
    );
    if (failed) {
      expect(count, 0, reason: '返回整体失败时应可重试且没有已写入账单');
      expect(w.committed, isFalse);
    } else {
      expect(count, 1);
      expect(closed, isTrue);
    }
  });
  test('F05 用户排除的行，助手仅修改标题后不能自动重新勾选', () async {
    final w = await workspace([
      ['2026-12-03', '12'],
    ]);
    w.ready.single.pick(false);
    expect(w.chosen, isEmpty);
    final report = await w.run('draft[0].title="午饭";');
    expect(report.containsKey('error'), isFalse);
    expect(w.ready.single.title, '午饭');
    expect(w.chosen, isEmpty);
  });
  test('P10 固定 500 行导入，改变同日历史账单规模', () async {
    final rows = List.generate(500, (i) => ['2026-12-18 12:00', '12']);
    final seconds = at.millisecondsSinceEpoch ~/ 1000;
    var prev = 0;
    for (final n in [100, 1000, 10000]) {
      await db.customStatement(
        """WITH RECURSIVE nums(i) AS (SELECT ${prev + 1} UNION ALL SELECT i+1 FROM nums WHERE i<$n)
 INSERT INTO bills(uuid,ledger_id,type,amount,occurred_at,created_at,updated_at,device_id)
 SELECT 'perf-'||i,$ledger,'expense',100,$seconds,$seconds,$seconds,'test' FROM nums""",
      );
      prev = n;
      final times = <int>[];
      for (var i = 0; i < 4; i++) {
        final sw = Stopwatch()..start();
        final w = await workspace(rows);
        if (i > 0) times.add(sw.elapsedMilliseconds);
        expect(w.chosen.length, 500);
        w.file.close();
      }
      times.sort();
      debugPrint('P10 history=$n median_ms=${times[1]} samples=$times');
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
}
