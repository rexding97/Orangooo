// 手动量性能用：PERF=1 flutter test test/perf_probe_test.dart
import 'dart:io';
import 'dart:math';

import 'package:chengtuan_ledger/ai/agent_actions.dart';
import 'package:chengtuan_ledger/ai/assistant_api.dart';
import 'package:chengtuan_ledger/ai/ai_context_builder.dart';
import 'package:chengtuan_ledger/ai/ai_duplicate_checker.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> main() async {
  test('量一量', () async {
    final n = int.parse(Platform.environment['PERF_BILLS'] ?? '20000');
    final dir = await Directory.systemTemp.createTemp('perf_');
    addTearDown(() => dir.delete(recursive: true));
    final db = AppDatabase(NativeDatabase.createInBackground(File('${dir.path}/a.sqlite')), deviceId: 'd');
    addTearDown(db.close);
    await seedIfNeeded(db, now: DateTime(2020));
    final cats = await db.select(db.categories).get();
    final tags = await db.select(db.tags).get();
    final members = await db.select(db.members).get();
    final ledger = (await db.select(db.ledgers).get()).first;
    final rnd = Random(1);
    final now = DateTime.now();
    final shops = ['瑞幸咖啡', '美团外卖', '滴滴出行', '盒马鲜生', '全家便利店', '中国石化', '淘宝', '京东'];
    var sw = Stopwatch()..start();
    void lap(String s) {
      // ignore: avoid_print
      print('${s.padRight(28)} ${sw.elapsedMilliseconds} ms');
      sw = Stopwatch()..start();
    }

    await db.transaction(() async {
      await db.batch((b) {
        for (var i = 0; i < n; i++) {
          final at = now.subtract(Duration(minutes: (i * 5 * 365 * 24 * 60 / n).round()));
          b.insert(db.bills, BillsCompanion.insert(uuid: 'b$i', ledgerId: ledger.id, type: BillType.expense, amount: 100 + rnd.nextInt(20000), categoryId: Value(cats[rnd.nextInt(cats.length)].id), occurredAt: at, title: Value('买东西 $i'), merchant: Value(shops[i % shops.length]), memberId: Value(members[i % members.length].id), createdAt: at, updatedAt: at));
          if (tags.isNotEmpty && i % 2 == 0) {
            b.insert(db.billTags, BillTagsCompanion.insert(uuid: 't$i', billId: i + 1, tagId: tags[i % tags.length].id, createdAt: at, updatedAt: at));
          }
          if (i % 3 == 0) {
            b.insert(db.attachments, AttachmentsCompanion.insert(uuid: 'a$i', ownerType: AttachmentOwnerType.bill, ownerId: i + 1, sha256: 'x$i', originalPath: 'p$i', thumbPath: 't$i', sortKey: 1, createdAt: at, updatedAt: at));
          }
        }
      });
    });
    lap('插入 $n 笔');
    final repo = BillRepository(db);
    final m = DateTime(now.year, now.month);
    for (var k = 0; k < 2; k++) {
      final items = await repo.getBillList(start: m, end: DateTime(now.year, now.month + 1));
      lap('首页一个月 ${items.length} 笔');
    }
    final y = await repo.getBillList(start: DateTime(now.year), end: DateTime(now.year + 1));
    lap('统计一年 ${y.length} 笔');
    final all = await repo.getAllItems();
    lap('读整本账 ${all.length} 笔');
    for (final q in ['瑞', '瑞幸', '瑞幸咖啡', '瑞幸 23.5', '没有的']) {
      final r = filterBills(all, cats, query: q);
      lap('搜索「$q」 ${r.length} 笔');
    }
    await repo.getReimbursementItems();
    lap('报销列表');
    await repo.watchHasBills().first;
    lap('有没有账单');
    await buildAiImportContext(db, relevantTo: '瑞幸咖啡 生椰拿铁 -23.50 支付成功');
    lap('识别前准备');
    await buildAiImportContext(db, relevantTo: '瑞幸咖啡花了多少', forAssistant: true);
    lap('助手提问前准备');
    for (var i = 0; i < 10; i++) {
      await findDuplicateBills(db, type: BillType.expense, amountCents: 2350, occurredAt: now, imageShas: ['x3']);
    }
    lap('查重 10 条');
    final ex = AgentActionExecutor(db);
    for (final a in [
      {'keyword': '瑞幸'},
      {'keyword': '瑞幸', 'limit': 5},
    ]) {
      await ex.runRead(AgentAction(id: 'f', name: 'bill.find', risk: 'L0', arguments: a));
      lap('助手找账单');
    }
    final ids = y.take(200).map((e) => e.bill.id).toList();
    await repo.batchSetCategory(ids, cats.first.id);
    lap('批量改分类 200 笔');
    await repo.batchDeleteBills(ids);
    lap('批量删 200 笔');
    for (var i = 0; i < 20; i++) {
      await repo.createBill(ledgerId: ledger.id, type: BillType.expense, amountCents: 100, occurredAt: now);
    }
    lap('新增 20 笔');
    // ignore: avoid_print
    print(await db.customSelect('PRAGMA journal_mode').get().then((r) => r.first.data));
  }, skip: Platform.environment['PERF'] == null, timeout: const Timeout(Duration(minutes: 3)));
}
