import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:uuid/uuid.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/tag_repository.dart';
import 'package:chengtuan_ledger/sync/sync_engine.dart';
import 'package:chengtuan_ledger/sync/sync_service.dart';

import 'sync_test_helpers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('同步 v4：两级标签、报销字段、周期规则往返，并按依赖顺序落库', () async {
    final backend = FakeSyncBackend();
    TestDevice? cleanupA;
    TestDevice? cleanupB;
    TestDevice? cleanupC;
    try {
      final a = await createTestDevice(backend, 'A');
      cleanupA = a;
      await a.service.login(
        serverUrl: 'https://ledger.test',
        username: 'demo',
        password: 'demo-pass',
      );

      final ledger = (await a.db.select(a.db.ledgers).get()).first;
      final cats = await a.db.select(a.db.categories).get();
      final milkTea =
          cats.firstWhere((c) => c.name == '奶茶' && c.kind == CategoryKind.expense);
      final tagRepo = TagRepository(a.db);
      final parentTagId = await tagRepo.createTag(ledgerId: ledger.id, name: '饮食');
      final childTagId =
          await tagRepo.createTag(ledgerId: ledger.id, name: '奶茶', parentId: parentTagId);
      final tags = await tagRepo.getTags();
      final parentTag = tags.firstWhere((t) => t.id == parentTagId);
      final childTag = tags.firstWhere((t) => t.id == childTagId);
      final aMe = await myMemberId(a);

      final ruleUuid = const Uuid().v4();
      final now = DateTime(2026, 12, 18, 8);
      // 规则不能到期，到期会自动生成账单再同步一轮。
      final startDate = DateTime(2098, 12, 1);
      final endDate = DateTime(2099, 12, 1);
      await a.db.into(a.db.recurringRules).insert(
            RecurringRulesCompanion.insert(
              uuid: ruleUuid,
              ledgerId: ledger.id,
              enabled: const Value(true),
              frequency: RecurringFrequency.monthly,
              everyN: const Value(1),
              startDate: startDate,
              endDate: Value(endDate),
              lastOccurrence: const Value('2098-12-01'),
              type: BillType.expense,
              amount: 2500,
              categoryId: Value(milkTea.id),
              account: const Value('微信支付'),
              note: const Value('每月奶茶订阅'),
              merchant: const Value('奶茶店'),
              memberId: Value(aMe),
              tagUuids: Value('["${parentTag.uuid}","${childTag.uuid}"]'),
              createdAt: now,
              updatedAt: now,
              deviceId: Value(a.db.deviceId),
            ),
          );
      final ruleRow = (await a.db.select(a.db.recurringRules).get()).single;

      final billId = await BillRepository(a.db).createBill(
        ledgerId: ledger.id,
        type: BillType.expense,
        amountCents: 3000,
        categoryId: milkTea.id,
        account: '微信支付',
        occurredAt: DateTime(2026, 12, 18, 12),
        note: '已报销的一笔',
        merchant: '出差餐费',
        memberId: aMe,
        tagIds: [parentTagId, childTagId],
      );
      final reimbursedAt = DateTime(2026, 12, 18, 18);
      await (a.db.update(a.db.bills)..where((b) => b.id.equals(billId))).write(
        BillsCompanion(
          reimburseStatus: const Value(ReimburseStatus.done),
          reimbursedAmount: const Value(1200),
          reimbursedAt: Value(reimbursedAt),
          reimburseNote: const Value('公司报销 12 元'),
          recurringRuleId: Value(ruleRow.id),
          recurringOccurrence: const Value('2026-12-18'),
        ),
      );
      final aBillUuid =
          (await a.db.select(a.db.bills).get()).firstWhere((b) => b.id == billId).uuid;

      await a.service.syncNow();
      expect(a.service.state, SyncState.idle);
      expect(a.service.pendingCount, 0);

      // ---- 推送到服务端的记录：v4 字段齐全 ----
      final serverTags = backend.recordsForTable('tags').where((r) => !r.isDeleted).toList();
      final srvParent = serverTags.firstWhere((r) => r.uuid == parentTag.uuid);
      final srvChild = serverTags.firstWhere((r) => r.uuid == childTag.uuid);
      expect(srvParent.data['parent_uuid'], isNull);
      expect(srvChild.data['parent_uuid'], parentTag.uuid);

      final srvRule = backend.recordsForTable('recurring_rules').single;
      expect(srvRule.uuid, ruleUuid);
      expect(srvRule.data['ledger_uuid'], 'ledger-home');
      expect(srvRule.data['enabled'], isTrue);
      expect(srvRule.data['frequency'], 'monthly');
      expect(srvRule.data['every_n'], 1);
      expect(srvRule.data['start_date'], isA<String>());
      expect(srvRule.data['end_date'], isA<String>());
      expect(srvRule.data['last_occurrence'], '2098-12-01');
      expect(srvRule.data['type'], 'expense');
      expect(srvRule.data['amount'], 2500);
      expect(srvRule.data['category_uuid'], milkTea.uuid);
      expect(srvRule.data['member_uuid'], 'member-demo');
      expect(srvRule.data['account'], '微信支付');
      expect(srvRule.data['note'], '每月奶茶订阅');
      expect(srvRule.data['merchant'], '奶茶店');
      expect(srvRule.data['tag_uuids'], [parentTag.uuid, childTag.uuid]);

      final srvBill = backend.recordsForTable('bills').firstWhere((r) => r.uuid == aBillUuid);
      expect(srvBill.data['reimburse_status'], 'done');
      expect(srvBill.data['reimbursed_amount'], 1200);
      expect(srvBill.data['reimbursed_at'], isA<String>());
      expect(srvBill.data['reimburse_note'], '公司报销 12 元');
      expect(srvBill.data['recurring_rule_uuid'], ruleUuid);
      expect(srvBill.data['recurring_occurrence'], '2026-12-18');
      expect(srvBill.data['tag_uuids'], isNull, reason: '账单标签仍走 bill_tags 关联');

      // ---- 设备 B 首次登录拉取：父子标签、规则、账单字段映射回本地 id ----
      final b = await createTestDevice(backend, 'B');
      cleanupB = b;
      await b.service.login(
        serverUrl: 'https://ledger.test',
        username: 'xiaotuan',
        password: 'tt-pass',
      );
      expect(b.service.state, SyncState.idle);
      final bTags = await TagRepository(b.db).getTags();
      final bParent = bTags.firstWhere((t) => t.uuid == parentTag.uuid);
      final bChild = bTags.firstWhere((t) => t.uuid == childTag.uuid);
      expect(bParent.parentId, isNull);
      expect(bChild.parentId, bParent.id);

      final bRule = (await b.db.select(b.db.recurringRules).get()).single;
      expect(bRule.uuid, ruleUuid);
      expect(bRule.enabled, isTrue);
      expect(bRule.frequency, RecurringFrequency.monthly);
      expect(bRule.everyN, 1);
      expect(
        bRule.startDate.millisecondsSinceEpoch ~/ 1000,
        startDate.millisecondsSinceEpoch ~/ 1000,
      );
      expect(bRule.endDate, isNotNull);
      expect(
        bRule.endDate!.millisecondsSinceEpoch ~/ 1000,
        endDate.millisecondsSinceEpoch ~/ 1000,
      );
      expect(bRule.lastOccurrence, '2098-12-01');
      expect(bRule.type, BillType.expense);
      expect(bRule.amount, 2500);
      expect(bRule.account, '微信支付');
      expect(bRule.note, '每月奶茶订阅');
      expect(bRule.merchant, '奶茶店');
      expect(bRule.tagUuids, '["${parentTag.uuid}","${childTag.uuid}"]');
      final bCats = await b.db.select(b.db.categories).get();
      expect(bRule.categoryId, bCats.firstWhere((c) => c.uuid == milkTea.uuid).id);
      final bMembers = await activeMembers(b);
      expect(
        bRule.memberId,
        bMembers.firstWhere((m) => m.uuid == 'member-demo').id,
      );

      final bBill = (await activeBills(b)).firstWhere((x) => x.uuid == aBillUuid);
      expect(bBill.reimburseStatus, ReimburseStatus.done);
      expect(bBill.reimbursedAmount, 1200);
      expect(bBill.reimbursedAt, isNotNull);
      expect(
        bBill.reimbursedAt!.millisecondsSinceEpoch ~/ 1000,
        reimbursedAt.millisecondsSinceEpoch ~/ 1000,
      );
      expect(bBill.reimburseNote, '公司报销 12 元');
      expect(bBill.recurringRuleId, bRule.id);
      expect(bBill.recurringOccurrence, '2026-12-18');
      expect(bBill.categoryId, bCats.firstWhere((c) => c.uuid == milkTea.uuid).id);
      final bLinks = (await b.db.select(b.db.billTags).get())
          .where((l) => l.deletedAt == null && l.billId == bBill.id)
          .map((l) => l.tagId)
          .toSet();
      expect(bLinks, {bParent.id, bChild.id});

      // ---- 反向：B 改回报销状态为待报销，A 拉到 ----
      await (b.db.update(b.db.bills)..where((x) => x.id.equals(bBill.id))).write(
        const BillsCompanion(
          reimburseStatus: Value(ReimburseStatus.pending),
          reimbursedAmount: Value(0),
          reimbursedAt: Value(null),
          reimburseNote: Value(''),
        ),
      );
      await b.service.syncNow();
      expect(b.service.state, SyncState.idle);
      await a.service.syncNow();
      expect(a.service.state, SyncState.idle);
      final aBillAfter =
          (await a.db.select(a.db.bills).get()).firstWhere((x) => x.uuid == aBillUuid);
      expect(aBillAfter.reimburseStatus, ReimburseStatus.pending);
      expect(aBillAfter.reimbursedAmount, 0);
      expect(aBillAfter.reimbursedAt, isNull);
      expect(aBillAfter.recurringRuleId, ruleRow.id);

      // ---- 新设备 C：把服务端记录按 seq 倒序交给同步引擎，仍应按依赖顺序落库 ----
      final c = await createTestDevice(backend, 'C');
      cleanupC = c;
      final reversed = [...backend.records.values]
        ..sort((x, y) => y.seq.compareTo(x.seq));
      final deferred = await SyncEngine(db: c.db, mediaStore: c.store)
          .applyRemoteRecords([for (final e in reversed) e.record]);
      expect(deferred, isEmpty);
      final cTags = await TagRepository(c.db).getTags();
      final cParent = cTags.firstWhere((t) => t.uuid == parentTag.uuid);
      final cChild = cTags.firstWhere((t) => t.uuid == childTag.uuid);
      expect(cChild.parentId, cParent.id);
      final cRule = (await c.db.select(c.db.recurringRules).get()).single;
      expect(cRule.uuid, ruleUuid);
      final cBill = (await c.db.select(c.db.bills).get()).firstWhere((x) => x.uuid == aBillUuid);
      expect(cBill.recurringRuleId, cRule.id);
      expect(cBill.reimburseStatus, ReimburseStatus.pending);
      expect(cBill.recurringOccurrence, '2026-12-18');
    } finally {
      await cleanupA?.dispose();
      await cleanupB?.dispose();
      await cleanupC?.dispose();
    }
  });
}
