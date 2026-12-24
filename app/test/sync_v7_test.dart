import 'package:flutter_test/flutter_test.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/repositories/attachment_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/budget_repository.dart';
import 'package:chengtuan_ledger/data/repositories/item_repository.dart';
import 'package:chengtuan_ledger/data/repositories/savings_repository.dart';
import 'package:chengtuan_ledger/data/repositories/tag_repository.dart';
import 'package:chengtuan_ledger/sync/sync_engine.dart';
import 'package:chengtuan_ledger/sync/sync_service.dart';

import 'sync_test_helpers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('同步 v7：优惠字段、预算、存钱计划、物品/日志在 A→服务端→B 往返', () async {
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
      expect(a.service.state, SyncState.idle);

      final ledger = (await a.db.select(a.db.ledgers).get()).first;
      final cats = await a.db.select(a.db.categories).get();
      final meal = cats.firstWhere((c) => c.name == '餐饮' && c.kind == CategoryKind.expense);
      final tagId = await TagRepository(a.db).createTag(
        ledgerId: ledger.id,
        name: '下午茶',
        emoji: '🍰',
        color: '#FF8A80',
      );
      final tagUuid =
          (await a.db.select(a.db.tags).get()).firstWhere((t) => t.id == tagId).uuid;

      final billId = await BillRepository(a.db).createBill(
        ledgerId: ledger.id,
        type: BillType.expense,
        amountCents: 25341,
        originalAmountCents: 59900,
        discountAmountCents: 34559,
        categoryId: meal.id,
        occurredAt: DateTime(2026, 12, 18, 12),
        title: '外套',
      );
      final billUuid =
          (await a.db.select(a.db.bills).get()).firstWhere((b) => b.id == billId).uuid;

      final budgetRepo = BudgetRepository(a.db);
      final overallId = await budgetRepo.createBudget(
        ledgerId: ledger.id,
        period: BudgetPeriod.monthly,
        amountCents: 300000,
      );
      await budgetRepo.createBudget(
        ledgerId: ledger.id,
        categoryId: meal.id,
        period: BudgetPeriod.monthly,
        amountCents: 50000,
      );

      final savingsRepo = SavingsRepository(a.db);
      final goalId = await savingsRepo.createGoal(
        ledgerId: ledger.id,
        name: '旅行基金',
        targetAmountCents: 500000,
        deadline: DateTime(2027, 6, 1),
        note: '去海边',
      );
      await savingsRepo.addEntry(
        goalId: goalId,
        amountCents: 30000,
        occurredAt: DateTime(2026, 12, 18, 9),
        note: '第一笔',
      );
      final goalUuid =
          (await a.db.select(a.db.savingsGoals).get()).firstWhere((g) => g.id == goalId).uuid;

      await seedDefaultItemTypes(a.db);
      final types = await ItemRepository(a.db).getTypes();
      final diaper = types.firstWhere((t) => t.name == '纸尿裤');
      final itemId = await ItemRepository(a.db).createItem(
        ledgerId: ledger.id,
        typeId: diaper.id,
        name: '好奇小森林纸尿裤',
        unit: '片',
        quantity: 197,
        totalCostCents: 24088,
        purchasedAt: DateTime(2026, 12, 1, 10),
        channel: '淘宝',
        location: '婴儿房',
      );
      await ItemRepository(a.db).addBuy(
        itemId: itemId,
        quantity: 2,
        amountCents: 500,
        occurredAt: DateTime(2026, 12, 2, 10),
        note: '补货',
      );
      final itemUuid =
          (await a.db.select(a.db.items).get()).firstWhere((i) => i.id == itemId).uuid;

      final attachRepo = AttachmentRepository(a.db);
      await attachRepo.addAttachments(
        ownerType: AttachmentOwnerType.item,
        ownerId: itemId,
        items: const [
          NewAttachment(
            sha256: '1111111111111111111111111111111111111111111111111111111111111111',
            originalPath: 'media/originals/11/item.jpg',
            thumbPath: 'media/thumbs/item.jpg',
            kind: 'item',
          ),
        ],
      );
      await attachRepo.addAttachments(
        ownerType: AttachmentOwnerType.savingsGoal,
        ownerId: goalId,
        items: const [
          NewAttachment(
            sha256: '2222222222222222222222222222222222222222222222222222222222222222',
            originalPath: 'media/originals/22/goal.jpg',
            thumbPath: 'media/thumbs/goal.jpg',
            kind: 'savings',
          ),
        ],
      );

      await a.service.syncNow();
      expect(a.service.state, SyncState.idle);
      expect(a.service.pendingCount, 0);

      // 服务端记录字段齐全。
      final srvBill =
          backend.recordsForTable('bills').firstWhere((r) => r.uuid == billUuid);
      expect(srvBill.data['amount'], 25341);
      expect(srvBill.data['original_amount'], 59900);
      expect(srvBill.data['discount_amount'], 34559);

      final srvBudgets = backend.recordsForTable('budgets').where((r) => !r.isDeleted).toList();
      expect(srvBudgets.length, 2);
      final srvCatBudget = srvBudgets.firstWhere((r) => r.data['category_uuid'] == meal.uuid);
      expect(srvCatBudget.data['ledger_uuid'], 'ledger-home');
      expect(srvCatBudget.data['period'], 'monthly');
      expect(srvCatBudget.data['amount'], 50000);

      final srvGoal =
          backend.recordsForTable('savings_goals').where((r) => !r.isDeleted).single;
      expect(srvGoal.uuid, goalUuid);
      expect(srvGoal.data['target_amount'], 500000);
      final srvEntry =
          backend.recordsForTable('savings_entries').where((r) => !r.isDeleted).single;
      expect(srvEntry.data['goal_uuid'], goalUuid);
      expect(srvEntry.data['amount'], 30000);

      final srvTag = backend.recordsForTable('tags').firstWhere((r) => r.uuid == tagUuid);
      expect(srvTag.data['emoji'], '🍰');
      expect(srvTag.data['color'], '#FF8A80');

      final srvTypes = backend.recordsForTable('item_types').where((r) => !r.isDeleted).toList();
      expect(srvTypes.length, defaultItemTypes.length);
      for (final r in srvTypes) {
        // 时间戳必须是合法 4 位年份，否则真服务端会返回 invalid_record。
        expect(RegExp(r'^\d{4}-\d{2}-\d{2}T').hasMatch(r.updatedAt), isTrue, reason: r.updatedAt);
      }
      final srvItem =
          backend.recordsForTable('items').where((r) => !r.isDeleted).single;
      expect(srvItem.uuid, itemUuid);
      expect(srvItem.data['type_uuid'], diaper.uuid);
      expect(srvItem.data['quantity'], 199);
      expect(srvItem.data['total_cost'], 24588);
      final srvLogs =
          backend.recordsForTable('item_logs').where((r) => !r.isDeleted).toList();
      expect(srvLogs.length, 2);
      expect(srvLogs.every((r) => r.data['item_uuid'] == itemUuid), isTrue);
      final attRecords =
          backend.recordsForTable('attachments').where((r) => !r.isDeleted).toList();
      final itemAtt = attRecords.firstWhere((r) => r.data['owner_type'] == 'item');
      expect(itemAtt.data['owner_uuid'], itemUuid);
      final goalAtt = attRecords.firstWhere((r) => r.data['owner_type'] == 'savingsGoal');
      expect(goalAtt.data['owner_uuid'], goalUuid);

      // ---- 设备 B 首次登录拉取 ----
      final b = await createTestDevice(backend, 'B');
      cleanupB = b;
      await b.service.login(
        serverUrl: 'https://ledger.test',
        username: 'xiaotuan',
        password: 'tt-pass',
      );
      expect(b.service.state, SyncState.idle);

      final bBill =
          (await BillRepository(b.db).getBillList(
            start: DateTime(2026, 12),
            end: DateTime(2027, 1),
          ))
              .firstWhere((x) => x.bill.uuid == billUuid);
      expect(bBill.bill.amount, 25341);
      expect(bBill.bill.originalAmount, 59900);
      expect(bBill.bill.discountAmount, 34559);
      expect(bBill.originalAmountCents, 59900);
      expect(bBill.discountCents, 34559);

      final bBudgets = await BudgetRepository(b.db).getBudgets();
      expect(bBudgets.length, 2);
      final bCatBudget = bBudgets.firstWhere((x) => x.categoryId != null);
      final bCats = await b.db.select(b.db.categories).get();
      expect(bCatBudget.categoryId, bCats.firstWhere((c) => c.uuid == meal.uuid).id);
      expect(bCatBudget.amount, 50000);
      final bOverallId =
          bBudgets.firstWhere((x) => x.categoryId == null).id;
      expect(bBudgets.firstWhere((x) => x.id == bOverallId).amount, 300000);

      final bSavings = await SavingsRepository(b.db).getGoalDetails();
      expect(bSavings.single.goal.uuid, goalUuid);
      expect(bSavings.single.savedCents, 30000);
      expect(bSavings.single.entries.single.note, '第一笔');
      expect(bSavings.single.attachments.length, 1);
      expect(bSavings.single.attachments.single.kind, 'savings');

      final bTag = (await TagRepository(b.db).getTags()).firstWhere((t) => t.uuid == tagUuid);
      expect(bTag.name, '下午茶');
      expect(bTag.emoji, '🍰');
      expect(bTag.color, '#FF8A80');

      final bItem = (await ItemRepository(b.db).getItemDetails()).single;
      expect(bItem.item.uuid, itemUuid);
      expect(bItem.item.quantity, 199);
      expect(bItem.item.totalCost, 24588);
      expect(bItem.typeName, '纸尿裤');
      expect(bItem.logs.length, 2);
      expect(bItem.logs.map((l) => l.kind).toSet(), {'create', 'buy'});
      final bItemDetail = (await ItemRepository(b.db).getItemDetail(bItem.item.id))!;
      expect(bItemDetail.attachments.length, 1);
      expect(bItemDetail.attachments.single.kind, 'item');
      expect(
        (await ItemRepository(b.db).getTypes()).map((t) => t.name).toSet(),
        defaultItemTypes.toSet(),
      );

      // ---- 反向：B 改预算金额，A 拉到 ----
      await BudgetRepository(b.db).updateBudget(
        id: bOverallId,
        period: BudgetPeriod.monthly,
        amountCents: 350000,
      );
      await b.service.syncNow();
      expect(b.service.state, SyncState.idle);
      await a.service.syncNow();
      expect(a.service.state, SyncState.idle);
      final aOverall = (await BudgetRepository(a.db).getBudgets())
          .firstWhere((x) => x.id == overallId);
      expect(aOverall.amount, 350000);
    } finally {
      await cleanupB?.dispose();
      await cleanupA?.dispose();
    }
  });

  test('切换账本前清空本地业务数据：不产生墓碑/待推送，保留同步服务器配置', () async {
    final backend = FakeSyncBackend();
    TestDevice? cleanup;
    try {
      final a = await createTestDevice(backend, 'Reset');
      cleanup = a;
      await a.service.login(
        serverUrl: 'https://ledger.test',
        username: 'demo',
        password: 'demo-pass',
      );
      final ledger = (await a.db.select(a.db.ledgers).get()).first;
      final cats = await a.db.select(a.db.categories).get();
      final meal = cats.firstWhere((c) => c.name == '餐饮' && c.kind == CategoryKind.expense);
      await BillRepository(a.db).createBill(
        ledgerId: ledger.id,
        type: BillType.expense,
        amountCents: 1000,
        categoryId: meal.id,
        occurredAt: DateTime(2026, 12, 18, 12),
      );
      await BudgetRepository(a.db).createBudget(
        ledgerId: ledger.id,
        period: BudgetPeriod.monthly,
        amountCents: 100000,
      );
      expect(await a.db.select(a.db.bills).get(), isNotEmpty);
      await SyncEngine(db: a.db, mediaStore: a.store).clearLocalBusinessData();
      expect(await a.db.select(a.db.bills).get(), isEmpty);
      expect(await a.db.select(a.db.categories).get(), isEmpty);
      expect(await a.db.select(a.db.budgets).get(), isEmpty);
      expect(await a.db.select(a.db.members).get(), isEmpty);
      expect(await a.db.select(a.db.ledgers).get(), isEmpty);
      expect(await a.db.select(a.db.syncOutbox).get(), isEmpty);
      expect(await a.db.select(a.db.syncTombstones).get(), isEmpty);
      final meta = (await a.db.select(a.db.syncMeta).get());
      expect(meta.any((m) => m.key == 'server_url'), isTrue);
      expect(meta.any((m) => m.key == 'since_seq'), isFalse);
    } finally {
      await cleanup?.dispose();
    }
  });
}
