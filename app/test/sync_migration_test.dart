import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:chengtuan_ledger/data/accounts/account_defaults.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/sync/sync_engine.dart';

void main() {
  late Directory tmp;
  late AppDatabase db;
  late SyncEngine engine;

  Future<void> openFixture() async {
    tmp = await Directory.systemTemp.createTemp('chengtuan_v2_to_v3_');
    final file = File('${tmp.path}/ledger.sqlite');
    File('test/fixtures/ledger_v2.sqlite').copySync(file.path);
    db = AppDatabase(NativeDatabase(file), deviceId: 'device-migrate');
    final store = MediaStore(tmp);
    await store.ensureDirectories();
    engine = SyncEngine(db: db, mediaStore: store);
  }

  tearDown(() async {
    await db.close();
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  test('真实的 v2 库升级到 v3：旧数据保留，同步表与触发器就绪', () async {
    await openFixture();

    // 旧数据原样保留。
    final bills = await db.select(db.bills).get();
    expect(bills.length, 2);
    expect(bills.any((b) => b.merchant == '喜茶 · 多肉葡萄'), isTrue);
    expect((await db.select(db.refunds).get()).length, 1);
    expect((await db.select(db.attachments).get()).length, 1);
    expect((await db.select(db.members).get()).length, 2);
    final cats = await db.select(db.categories).get();
    expect(cats.any((c) => c.name == '奶茶' && c.kind == CategoryKind.expense), isTrue);
    expect(cats.any((c) => c.name == '工资' && c.kind == CategoryKind.income), isTrue);

    // v3 新表可查询；迁移后除了 v5 新建的资产账户，业务数据没有进 outbox。
    expect(
      (await db.select(db.syncOutbox).get()).where((o) => o.tableKey != 'accounts'),
      isEmpty,
    );
    expect(await db.select(db.syncMeta).get(), isEmpty);
    expect(await db.select(db.syncTombstones).get(), isEmpty);
    await db.customStatement("DELETE FROM sync_outbox WHERE table_name = 'accounts'");

    // 普通 UPDATE 触发 outbox（Drift 生成查询）。
    final bill = bills.first;
    await (db.update(db.bills)..where((b) => b.id.equals(bill.id))).write(
      BillsCompanion(note: const Value('升级后改的备注')),
    );
    expect(await engine.pendingCount(), 1);
    final pending = await engine.pendingRecords();
    expect(pending.single.table, 'bills');
    expect(pending.single.uuid, bill.uuid);

    // applying_remote=1 时不入队。
    await engine.clearOutboxAndTombstones();
    await engine.metaSet('applying_remote', '1');
    await (db.update(db.bills)..where((b) => b.id.equals(bill.id))).write(
      BillsCompanion(note: const Value('远端覆盖')),
    );
    expect(await engine.pendingCount(), 0);
    await engine.metaDelete('applying_remote');
  });

  test('硬删除写墓碑并入队；软删除级联生成账单/退款/附件的删除记录', () async {
    await openFixture();

    // 硬删除附件（demo_cleanup 的方式）→ tombstone + outbox。
    // v5 迁移新建的资产账户会排队等推送，与本用例无关，先清掉。
    await db.customStatement("DELETE FROM sync_outbox WHERE table_name = 'accounts'");
    final attachment = (await db.select(db.attachments).get()).single;
    await (db.delete(db.attachments)..where((a) => a.id.equals(attachment.id))).go();
    final tombstones = await db.select(db.syncTombstones).get();
    expect(tombstones.length, 1);
    expect(tombstones.single.tableKey, 'attachments');
    expect(tombstones.single.rowUuid, attachment.uuid);
    expect(await engine.pendingCount(), 1);
    final pending = await engine.pendingRecords();
    expect(pending.single.table, 'attachments');
    expect(pending.single.isDeleted, isTrue);
    expect(pending.single.uuid, attachment.uuid);
    expect(pending.single.deletedAt, isNotNull);

    // 软删除账单：级联把退款、附件也标记删除并进 outbox。
    await engine.clearOutboxAndTombstones();
    final bill = (await db.select(db.bills).get()).firstWhere((b) => b.merchant == '喜茶 · 多肉葡萄');
    final refund = (await db.select(db.refunds).get()).single;
    // 重新插一个附件挂在账单上，验证级联。
    final sha = List.filled(64, 'b').join();
    await db.into(db.attachments).insert(AttachmentsCompanion.insert(
      uuid: 'att-test-1',
      ownerType: AttachmentOwnerType.bill,
      ownerId: bill.id,
      sha256: sha,
      originalPath: 'media/originals/bb/$sha.png',
      thumbPath: 'media/thumbs/$sha.jpg',
      sortKey: 2048,
      createdAt: DateTime.now(),
      updatedAt: DateTime.now(),
      deviceId: const Value('device-migrate'),
    ));
    await engine.clearOutboxAndTombstones();

    await BillRepository(db).softDeleteBill(bill.id);
    final pendingAfter = await engine.pendingRecords();
    final byUuid = {for (final r in pendingAfter) r.uuid: r};
    expect(byUuid[bill.uuid]?.isDeleted, isTrue);
    expect(byUuid[refund.uuid]?.isDeleted, isTrue);
    expect(byUuid['att-test-1']?.isDeleted, isTrue);
    expect(pendingAfter.length, greaterThanOrEqualTo(3));
    // 账单-标签关联也应级联删除（若有标签关联）。
    final billTagLinks = await db.select(db.billTags).get();
    for (final link in billTagLinks.where((l) => l.billId == bill.id)) {
      expect(byUuid[link.uuid]?.isDeleted, isTrue);
    }
  });

  test('真实的 v2 库一路升级到 v4：标签两级、报销字段、周期规则表与触发器', () async {
    await openFixture();

    // 旧账单默认"不报销"，不属于任何周期规则。
    final bills = await db.select(db.bills).get();
    expect(bills.length, 2);
    expect(bills.every((b) => b.reimburseStatus == ReimburseStatus.none), isTrue);
    expect(bills.every((b) => b.reimbursedAmount == 0 && b.recurringRuleId == null), isTrue);
    expect((await db.select(db.tags).get()).every((t) => t.parentId == null), isTrue);

    // recurring_rules 有同步触发器：本地新建规则会进入待推送队列。
    final triggers = await db
        .customSelect("SELECT name FROM sqlite_master WHERE type='trigger' AND name LIKE 'trg_recurring_rules_%'")
        .get();
    expect(triggers.length, 3);
    final ledger = (await db.select(db.ledgers).get()).first;
    final now = DateTime(2026, 12, 18);
    await db.into(db.recurringRules).insert(RecurringRulesCompanion.insert(
          uuid: 'rule-rent',
          createdAt: now,
          updatedAt: now,
          ledgerId: ledger.id,
          frequency: RecurringFrequency.monthly,
          startDate: DateTime(2026, 12, 1),
          type: BillType.expense,
          amount: 350000,
        ));
    final outbox = await db.select(db.syncOutbox).get();
    expect(outbox.any((o) => o.tableKey == 'recurring_rules' && o.rowUuid == 'rule-rent'), isTrue);

    // 同一规则同一期在本机只能有一笔。
    Future<int> insertOccurrence(String uuid) => db.into(db.bills).insert(BillsCompanion.insert(
          uuid: uuid,
          createdAt: now,
          updatedAt: now,
          ledgerId: ledger.id,
          type: BillType.expense,
          amount: 350000,
          occurredAt: DateTime(2026, 12, 1),
          recurringRuleId: const Value(1),
          recurringOccurrence: const Value('2026-12-01'),
        ));
    await insertOccurrence('occ-1');
    expect(() => insertOccurrence('occ-2'), throwsA(isA<SqliteException>()));
  });

  test('真实的 v2 库升级到 v5：老账户文本迁移成资产账户并关联，uuid 两台设备一致', () async {
    await openFixture();

    final accounts = await db.select(db.accounts).get();
    final names = accounts.map((a) => a.name).toSet();
    // 预置的四个账户一定在。
    expect(names.containsAll(['微信支付', '支付宝', '银行卡', '现金']), isTrue);
    // 每个账户的 uuid 只由名称决定，另一台手机迁移出来的是同一条记录。
    for (final a in accounts) {
      expect(a.uuid, accountUuidForName(a.name));
    }
    final wechat = accounts.firstWhere((a) => a.name == '微信支付');
    expect(wechat.kind, AccountKind.wechat);

    // 有账户名的老账单都关联上了对应账户。
    final byId = {for (final a in accounts) a.id: a};
    for (final b in await db.select(db.bills).get()) {
      if (b.account.isEmpty) continue;
      expect(b.accountId, isNotNull, reason: '账单 ${b.uuid} 的账户 ${b.account} 未关联');
      expect(byId[b.accountId]!.name, b.account);
    }

    // 新账户进入待推送队列；仅为关联账户而改动的老账单不进队列（另一台会自己迁移）。
    final outbox = await db.select(db.syncOutbox).get();
    expect(outbox.where((o) => o.tableKey == 'accounts').length, accounts.length);
    expect(outbox.where((o) => o.tableKey == 'bills'), isEmpty);

    // 再跑一次补齐是幂等的。
    await backfillAccounts(db);
    expect((await db.select(db.accounts).get()).length, accounts.length);
  });
}

