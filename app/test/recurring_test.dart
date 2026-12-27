import 'dart:convert';

import 'package:drift/drift.dart' show OrderingTerm, Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/recurring/recurring_generator.dart';
import 'package:chengtuan_ledger/data/recurring/recurring_schedule.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/recurring_repository.dart';
import 'package:chengtuan_ledger/data/repositories/tag_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/features/recurring/recurring_management_page.dart';

import 'sync_test_helpers.dart';

Future<({AppDatabase db, int ledgerId, int milkTeaId, int tagId})> _openSeeded() async {
  final db = AppDatabase(NativeDatabase.memory(), deviceId: 'rec-device');
  await seedIfNeeded(db, now: DateTime(2026, 12, 1));
  final ledger = (await db.select(db.ledgers).get()).first;
  final categories = await db.select(db.categories).get();
  final milkTea = categories.firstWhere(
    (c) => c.name == '奶茶' && c.kind == CategoryKind.expense,
  );
  final tagId = await TagRepository(db).createTag(ledgerId: ledger.id, name: '固定支出');
  return (db: db, ledgerId: ledger.id, milkTeaId: milkTea.id, tagId: tagId);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('规则卡片的「下一期」：从明天算起，月末按小月处理，过了结束日期返回 null', () async {
    final s = await _openSeeded();
    addTearDown(s.db.close);
    final repo = RecurringRepository(s.db);
    Future<RecurringRule> rule(RecurringFrequency f, DateTime start, {int everyN = 1, DateTime? end}) =>
        repo.createRule(
          ledgerId: s.ledgerId,
          frequency: f,
          everyN: everyN,
          startDate: start,
          endDate: end,
          type: BillType.expense,
          amountCents: 100,
          categoryId: s.milkTeaId,
        );
    String? next(RecurringRule r, DateTime now) {
      final d = recurringNextOccurrence(r, now);
      return d == null ? null : occurrenceDateKey(d);
    }

    final monthly = await rule(RecurringFrequency.monthly, DateTime(2026, 1, 31));
    expect(next(monthly, DateTime(2026, 12, 19, 9)), '2026-12-31');
    expect(next(monthly, DateTime(2027, 2, 1)), '2027-02-28');
    // 今天这一期已经补齐，下一期是下个月。
    expect(next(monthly, DateTime(2026, 12, 31, 23)), '2027-01-31');
    // 还没开始：第一期就是开始日期。
    expect(next(monthly, DateTime(2025, 6, 1)), '2026-01-31');

    final daily = await rule(RecurringFrequency.daily, DateTime(2020, 1, 1), everyN: 3);
    expect(next(daily, DateTime(2020, 1, 1)), '2020-01-04');
    expect(next(daily, DateTime(2026, 12, 19)), isNotNull);

    final ended = await rule(
      RecurringFrequency.weekly,
      DateTime(2026, 6, 1),
      everyN: 2,
      end: DateTime(2026, 9, 1),
    );
    expect(next(ended, DateTime(2026, 8, 20)), '2026-08-24');
    expect(next(ended, DateTime(2026, 12, 19)), isNull);
  });

  group('周期日期与确定性 uuid', () {
    test('月末边界：每月 31 日按小月取月末，闰年 2 月取 29 日', () {
      DateTime at(DateTime start, int index) => recurringOccurrenceAt(
            frequency: RecurringFrequency.monthly,
            everyN: 1,
            startDate: start,
            index: index,
          );
      final start = DateTime(2026, 1, 31);
      expect(
        [for (var i = 0; i < 5; i++) occurrenceDateKey(at(start, i))],
        ['2026-01-31', '2026-02-28', '2026-03-31', '2026-04-30', '2026-05-31'],
      );
      final leap = DateTime(2024, 1, 31);
      expect(occurrenceDateKey(at(leap, 1)), '2024-02-29');
      expect(occurrenceDateKey(at(DateTime(2026, 3, 31), 2)), '2026-05-31');

      // 每年 2 月 29 日：平年落到 2 月 28 日，闰年回到 29 日。
      String yearly(DateTime s, int i) => occurrenceDateKey(recurringOccurrenceAt(
            frequency: RecurringFrequency.yearly,
            everyN: 1,
            startDate: s,
            index: i,
          ));
      final yStart = DateTime(2024, 2, 29);
      expect(yearly(yStart, 0), '2024-02-29');
      expect(yearly(yStart, 1), '2025-02-28');
      expect(yearly(yStart, 4), '2028-02-29');

      // 每 2 周 / 每 3 天。
      expect(
        occurrenceDateKey(recurringOccurrenceAt(
          frequency: RecurringFrequency.weekly,
          everyN: 2,
          startDate: DateTime(2026, 12, 1),
          index: 2,
        )),
        '2026-12-29',
      );
      expect(
        occurrenceDateKey(recurringOccurrenceAt(
          frequency: RecurringFrequency.daily,
          everyN: 3,
          startDate: DateTime(2026, 12, 30),
          index: 2,
        )),
        '2027-01-05',
      );
      expect(daysInMonth(2024, 2), 29);
      expect(daysInMonth(2026, 2), 28);
    });

    test('uuid 严格按协议 3.6：UUIDv5(namespace, "<rule.uuid>|<yyyy-MM-dd>")', () {
      expect(
        recurringBillUuid('rule-uuid', '2026-12-31'),
        '8c00490a-66cd-5bd0-919a-4695de5e06e9',
      );
      expect(
        recurringBillUuid(
          '11111111-2222-4333-8444-555555555555',
          '2026-01-31',
        ),
        'e8437c21-e679-52ef-b528-7a28f3471d2f',
      );
      expect(
        recurringBillUuid('rule-uuid', '2026-12-31'),
        recurringBillUuid('rule-uuid', '2026-12-31'),
      );
      expect(
        recurringBillUuid('rule-uuid', '2026-12-31'),
        isNot(recurringBillUuid('rule-uuid', '2027-01-31')),
      );
      expect(occurrenceDateKey(tryParseOccurrenceDateKey('2026-02-28')!), '2026-02-28');
      expect(tryParseOccurrenceDateKey('2026-02-30'), isNull);
    });
  });

  group('周期账单生成器', () {
    test('到期补齐（月末边界、模板标签、结束日期）且重复运行幂等', () async {
      final h = await _openSeeded();
      final db = h.db;
      addTearDown(db.close);
      final repo = RecurringRepository(db);
      final rule = await repo.createRule(
        ledgerId: h.ledgerId,
        frequency: RecurringFrequency.monthly,
        everyN: 1,
        startDate: DateTime(2026, 1, 31),
        endDate: DateTime(2026, 4, 30),
        type: BillType.expense,
        amountCents: 1200,
        categoryId: h.milkTeaId,
        account: '微信支付',
        note: '每月订阅',
        merchant: '视频会员',
        tagIds: [h.tagId],
      );
      expect(rule.tagUuids, jsonEncode([(await db.select(db.tags).get()).first.uuid]));

      final gen = RecurringGenerator(db);
      final first = await gen.generateDue(now: DateTime(2026, 5, 15, 10));
      expect(first.generatedCount, 4);
      final bills = (await db.select(db.bills).get())
        ..sort((a, b) => a.occurredAt.compareTo(b.occurredAt));
      expect(
        bills.map((b) => b.recurringOccurrence),
        ['2026-01-31', '2026-02-28', '2026-03-31', '2026-04-30'],
      );
      expect(
        bills.every((b) => b.recurringRuleId == rule.id && b.merchant == '视频会员'),
        isTrue,
      );
      expect(bills.first.uuid, recurringBillUuid(rule.uuid, '2026-01-31'));
      // 模板标签跟着生成。
      final links = await db.select(db.billTags).get();
      expect(links.length, 4);
      expect(links.every((l) => l.tagId == h.tagId), isTrue);
      // 结束后不再生成；再次运行同一时间也不会重复。
      expect((await gen.generateDue(now: DateTime(2026, 5, 15))).generatedCount, 0);
      expect((await gen.generateDue(now: DateTime(2027, 1, 1))).generatedCount, 0);
    });

    test('删掉某一期后不会被重新生成；暂停后不再生成；删除规则保留已生成账单', () async {
      final h = await _openSeeded();
      final db = h.db;
      addTearDown(db.close);
      final repo = RecurringRepository(db);
      final gen = RecurringGenerator(db);
      final billRepo = BillRepository(db);
      final rule = await repo.createRule(
        ledgerId: h.ledgerId,
        frequency: RecurringFrequency.monthly,
        everyN: 1,
        startDate: DateTime(2026, 1, 31),
        type: BillType.expense,
        amountCents: 800,
        merchant: '房租',
      );
      await gen.generateDue(now: DateTime(2026, 3, 31));
      final activeBefore = (await db.select(db.bills).get())
          .where((b) => b.deletedAt == null)
          .toList();
      expect(activeBefore.length, 3);

      // 删掉 2 月那一期（软删除）。
      final feb = activeBefore.firstWhere((b) => b.recurringOccurrence == '2026-02-28');
      await billRepo.softDeleteBill(feb.id);
      final rerun = await gen.generateDue(now: DateTime(2026, 3, 31));
      expect(rerun.generatedCount, 0);
      final afterDelete = (await db.select(db.bills).get())
          .where((b) => b.deletedAt == null)
          .toList();
      expect(afterDelete.length, 2);
      // 被删的那笔仍在数据库里（已软删除），uuid 未被重新建出活账单。
      final febUuid = recurringBillUuid(rule.uuid, '2026-02-28');
      final febRows = await (db.select(db.bills)..where((b) => b.uuid.equals(febUuid))).get();
      expect(febRows.length, 1);
      expect(febRows.single.deletedAt, isNotNull);

      // 暂停后不再生成 4 月。
      await repo.setRuleEnabled(rule.id, false);
      expect((await gen.generateDue(now: DateTime(2026, 4, 30))).generatedCount, 0);
      // 恢复后补齐 4 月（2 月仍保持删除）。
      await repo.setRuleEnabled(rule.id, true);
      final resumed = await gen.generateDue(now: DateTime(2026, 4, 30));
      expect(resumed.generatedCount, 1);
      final activeAfterResume = (await db.select(db.bills).get())
          .where((b) => b.deletedAt == null)
          .toList();
      expect(activeAfterResume.length, 3);
      expect(
        activeAfterResume.map((b) => b.recurringOccurrence).toSet(),
        {'2026-01-31', '2026-03-31', '2026-04-30'},
      );

      // 删除规则：已生成账单保留，之后不再生成。
      await repo.softDeleteRule(rule.id);
      expect(await repo.getRules(), isEmpty);
      expect((await gen.generateDue(now: DateTime(2026, 12, 31))).generatedCount, 0);
      final afterRuleDelete = (await db.select(db.bills).get())
          .where((b) => b.deletedAt == null)
          .toList();
      expect(afterRuleDelete.length, 3);
      expect(afterRuleDelete.every((b) => b.recurringRuleId == rule.id), isTrue);
    });

    test('参数校验：间隔 <1、金额 <=0、结束日期早于开始日期会被拒绝', () async {
      final h = await _openSeeded();
      final db = h.db;
      addTearDown(db.close);
      final repo = RecurringRepository(db);
      await expectLater(
        repo.createRule(
          ledgerId: h.ledgerId,
          frequency: RecurringFrequency.monthly,
          everyN: 0,
          startDate: DateTime(2026, 1, 1),
          type: BillType.expense,
          amountCents: 100,
        ),
        throwsArgumentError,
      );
      await expectLater(
        repo.createRule(
          ledgerId: h.ledgerId,
          frequency: RecurringFrequency.monthly,
          startDate: DateTime(2026, 1, 1),
          type: BillType.expense,
          amountCents: 0,
        ),
        throwsArgumentError,
      );
      await expectLater(
        repo.createRule(
          ledgerId: h.ledgerId,
          frequency: RecurringFrequency.monthly,
          startDate: DateTime(2026, 2, 1),
          endDate: DateTime(2026, 1, 31),
          type: BillType.expense,
          amountCents: 100,
        ),
        throwsArgumentError,
      );
    });

    test('编辑规则后只影响之后生成的期次', () async {
      final h = await _openSeeded();
      final db = h.db;
      addTearDown(db.close);
      final repo = RecurringRepository(db);
      final rule = await repo.createRule(
        ledgerId: h.ledgerId,
        frequency: RecurringFrequency.monthly,
        everyN: 1,
        startDate: DateTime(2026, 1, 31),
        type: BillType.expense,
        amountCents: 1000,
        merchant: '旧模板',
      );
      await repo.updateRule(
        id: rule.id,
        frequency: RecurringFrequency.weekly,
        everyN: 2,
        startDate: DateTime(2026, 2, 1),
        endDate: DateTime(2026, 2, 28),
        type: BillType.expense,
        amountCents: 1500,
        categoryId: h.milkTeaId,
        account: '微信支付',
        note: '新模板',
        merchant: '新商户',
        memberId: null,
      );
      final updated = await repo.getRule(rule.id);
      expect(updated!.frequency, RecurringFrequency.weekly);
      expect(updated.everyN, 2);
      expect(updated.amount, 1500);
      expect(updated.merchant, '新商户');
      expect(updated.endDate, DateTime(2026, 2, 28));

      final result = await RecurringGenerator(db).generateDue(now: DateTime(2026, 3, 15));
      expect(result.generatedCount, 2);
      final bills = await (db.select(db.bills)
            ..orderBy([(b) => OrderingTerm.asc(b.occurredAt)]))
          .get();
      expect(
        bills.map((b) => b.recurringOccurrence),
        ['2026-02-01', '2026-02-15'],
      );
      expect(bills.every((b) => b.amount == 1500 && b.merchant == '新商户'), isTrue);
    });

    test('每次同步完成后自动补齐到期周期账单并排队上传', () async {
      final backend = FakeSyncBackend();
      final a = await createTestDevice(backend, 'rec-sync');
      addTearDown(a.dispose);
      await a.service.login(
        serverUrl: 'https://ledger.test',
        username: 'demo',
        password: 'demo-pass',
      );
      final ledger = (await a.db.select(a.db.ledgers).get()).first;
      final now = DateTime.now();
      final today = DateTime(now.year, now.month, now.day);
      final rule = await RecurringRepository(a.db).createRule(
        ledgerId: ledger.id,
        frequency: RecurringFrequency.monthly,
        everyN: 1,
        startDate: today,
        type: BillType.expense,
        amountCents: 600,
        note: '同步触发生成',
        merchant: '同步商户',
      );
      await a.service.syncNow();

      final expectedUuid = recurringBillUuid(rule.uuid, occurrenceDateKey(today));
      final deadline = DateTime.now().add(const Duration(seconds: 8));
      List<Bill> periodic = const [];
      var uploaded = false;
      while (DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 30));
        final all = await a.db.select(a.db.bills).get();
        periodic = all
            .where((b) => b.deletedAt == null && b.recurringRuleId == rule.id)
            .toList();
        uploaded = backend.recordsForTable('bills').any((r) => r.uuid == expectedUuid);
        if (periodic.isNotEmpty && uploaded) break;
      }
      expect(periodic.length, 1);
      expect(periodic.single.uuid, expectedUuid);
      expect(periodic.single.recurringOccurrence, occurrenceDateKey(today));
      expect(uploaded, isTrue);
      // 再次同步不会重复生成。
      await a.service.syncNow();
      final again = (await a.db.select(a.db.bills).get())
          .where((b) => b.deletedAt == null && b.recurringRuleId == rule.id)
          .toList();
      expect(again.length, 1);
    });

    test('别的手机删了分类：新一期归为未分类，规则和已有账单不动', () async {
      final h = await _openSeeded();
      final db = h.db;
      addTearDown(db.close);
      final milk = (await db.select(db.categories).get()).firstWhere((c) => c.id == h.milkTeaId);
      final oldBillId = await BillRepository(db).createBill(
        ledgerId: h.ledgerId,
        type: BillType.expense,
        amountCents: 500,
        occurredAt: DateTime(2026, 12, 1),
        categoryId: milk.id,
      );
      final rule = await RecurringRepository(db).createRule(
        ledgerId: h.ledgerId,
        frequency: RecurringFrequency.daily,
        startDate: DateTime(2026, 12, 2),
        endDate: DateTime(2026, 12, 2),
        type: BillType.expense,
        amountCents: 100,
        categoryId: milk.id,
      );
      final deletedAt = DateTime(2026, 12, 2, 9);
      await (db.update(db.categories)..where((c) => c.id.equals(milk.id))).write(
        CategoriesCompanion(
          deletedAt: Value(deletedAt),
          updatedAt: Value(deletedAt),
          rev: Value(milk.rev + 1),
        ),
      );
      final beforeRules = await db.select(db.recurringRules).get();
      await db.customStatement('DELETE FROM sync_outbox');

      final result = await RecurringGenerator(db).generateDue(now: DateTime(2026, 12, 2, 10));
      expect(result.generatedCount, 1);
      final generated = await (db.select(db.bills)..where((b) => b.id.equals(result.generatedBillIds.single))).getSingle();
      expect(generated.uuid, recurringBillUuid(rule.uuid, '2026-12-02'));
      expect(generated.categoryId, isNull);
      expect(generated.recurringRuleId, rule.id);
      // 已有账单和规则都不改，也不进同步队列。
      expect((await db.select(db.bills).get()).firstWhere((b) => b.id == oldBillId).categoryId, milk.id);
      expect(await db.select(db.recurringRules).get(), beforeRules);
      expect((await db.select(db.syncOutbox).get()).where((o) => o.tableKey == 'recurring_rules'), isEmpty);
    });

    test('别的手机删了账户：新一期不挂账户，名字保留，规则不动', () async {
      final h = await _openSeeded();
      final db = h.db;
      addTearDown(db.close);
      final account = (await db.select(db.accounts).get()).first;
      final rule = await RecurringRepository(db).createRule(
        ledgerId: h.ledgerId,
        frequency: RecurringFrequency.daily,
        startDate: DateTime(2026, 12, 2),
        endDate: DateTime(2026, 12, 2),
        type: BillType.expense,
        amountCents: 100,
        accountId: account.id,
      );
      expect(rule.account, account.name);
      final deletedAt = DateTime(2026, 12, 2, 9);
      await (db.update(db.accounts)..where((a) => a.id.equals(account.id))).write(
        AccountsCompanion(
          deletedAt: Value(deletedAt),
          updatedAt: Value(deletedAt),
          rev: Value(account.rev + 1),
        ),
      );
      final beforeRules = await db.select(db.recurringRules).get();
      await db.customStatement('DELETE FROM sync_outbox');

      final result = await RecurringGenerator(db).generateDue(now: DateTime(2026, 12, 2, 10));
      expect(result.generatedCount, 1);
      final generated = (await db.select(db.bills).get()).single;
      expect(generated.accountId, isNull);
      expect(generated.account, account.name);
      expect(await db.select(db.recurringRules).get(), beforeRules);
      expect((await db.select(db.syncOutbox).get()).where((o) => o.tableKey == 'recurring_rules'), isEmpty);
    });

    test('别的手机删了成员：新一期保留成员归属，规则不动', () async {
      final h = await _openSeeded();
      final db = h.db;
      addTearDown(db.close);
      final member = (await db.select(db.members).get()).first;
      await RecurringRepository(db).createRule(
        ledgerId: h.ledgerId,
        frequency: RecurringFrequency.daily,
        startDate: DateTime(2026, 12, 2),
        endDate: DateTime(2026, 12, 2),
        type: BillType.expense,
        amountCents: 100,
        memberId: member.id,
      );
      final deletedAt = DateTime(2026, 12, 2, 9);
      await (db.update(db.members)..where((m) => m.id.equals(member.id))).write(
        MembersCompanion(
          deletedAt: Value(deletedAt),
          updatedAt: Value(deletedAt),
          rev: Value(member.rev + 1),
        ),
      );
      final beforeRules = await db.select(db.recurringRules).get();
      await db.customStatement('DELETE FROM sync_outbox');

      final result = await RecurringGenerator(db).generateDue(now: DateTime(2026, 12, 2, 10));
      expect(result.generatedCount, 1);
      final generated = (await db.select(db.bills).get()).single;
      expect(generated.memberId, member.id);
      expect(await db.select(db.recurringRules).get(), beforeRules);
      expect((await db.select(db.syncOutbox).get()).where((o) => o.tableKey == 'recurring_rules'), isEmpty);
    });

    test('别的手机删了标签：新一期不带这个标签，规则不动', () async {
      final h = await _openSeeded();
      final db = h.db;
      addTearDown(db.close);
      final tag = (await db.select(db.tags).get()).firstWhere((t) => t.id == h.tagId);
      await RecurringRepository(db).createRule(
        ledgerId: h.ledgerId,
        frequency: RecurringFrequency.daily,
        startDate: DateTime(2026, 12, 2),
        endDate: DateTime(2026, 12, 2),
        type: BillType.expense,
        amountCents: 100,
        tagIds: [tag.id],
      );
      final deletedAt = DateTime(2026, 12, 2, 9);
      await (db.update(db.tags)..where((t) => t.id.equals(tag.id))).write(
        TagsCompanion(
          deletedAt: Value(deletedAt),
          updatedAt: Value(deletedAt),
          rev: Value(tag.rev + 1),
        ),
      );
      final beforeRules = await db.select(db.recurringRules).get();
      await db.customStatement('DELETE FROM sync_outbox');

      final result = await RecurringGenerator(db).generateDue(now: DateTime(2026, 12, 2, 10));
      expect(result.generatedCount, 1);
      expect(await db.select(db.billTags).get(), isEmpty);
      expect(await db.select(db.recurringRules).get(), beforeRules);
      expect((await db.select(db.syncOutbox).get()).where((o) => o.tableKey == 'recurring_rules'), isEmpty);
    });

    test('按库记下补齐成功的日子：失败清掉，跨天重新补齐', () async {
      final h = await _openSeeded();
      final db = h.db;
      addTearDown(db.close);
      final gen = RecurringGenerator(db);
      await gen.generateDue(now: DateTime(2026, 3, 1));
      expect(RecurringGenerator.doneDayFor(db), DateTime(2026, 3, 1));

      await RecurringRepository(db).createRule(
        ledgerId: h.ledgerId,
        frequency: RecurringFrequency.daily,
        startDate: DateTime(2026, 3, 1),
        type: BillType.expense,
        amountCents: 100,
      );
      await db.customStatement("CREATE TRIGGER block_due BEFORE INSERT ON bills BEGIN SELECT RAISE(ABORT,'stop'); END");
      await expectLater(gen.generateDue(now: DateTime(2026, 3, 1)), throwsA(anything));
      expect(RecurringGenerator.doneDayFor(db), isNull, reason: '失败要清掉，回前台才会重试');

      await db.customStatement('DROP TRIGGER block_due');
      expect((await gen.generateDue(now: DateTime(2026, 3, 1))).generatedCount, 1);
      expect(RecurringGenerator.doneDayFor(db), DateTime(2026, 3, 1));
      // 跨天后照常补新的那一期。
      expect((await gen.generateDue(now: DateTime(2026, 3, 2))).generatedCount, 1);
      expect(RecurringGenerator.doneDayFor(db), DateTime(2026, 3, 2));
    });

    test('两台设备各自生成相同 uuid，同步后同一期只有一笔', () async {
      final backend = FakeSyncBackend();
      final a = await createTestDevice(backend, 'rec-a');
      final b = await createTestDevice(backend, 'rec-b');
      addTearDown(() async {
        await a.dispose();
        await b.dispose();
      });
      await a.service.login(
        serverUrl: 'https://ledger.test',
        username: 'demo',
        password: 'demo-pass',
      );
      await b.service.login(
        serverUrl: 'https://ledger.test',
        username: 'xiaotuan',
        password: 'tt-pass',
      );

      final ledgerA = (await a.db.select(a.db.ledgers).get()).first;
      final rule = await RecurringRepository(a.db).createRule(
        ledgerId: ledgerA.id,
        frequency: RecurringFrequency.monthly,
        everyN: 1,
        startDate: DateTime(2027, 1, 31),
        endDate: DateTime(2027, 3, 31),
        type: BillType.expense,
        amountCents: 5000,
        note: '共同订阅',
        merchant: '云端相册',
      );
      await a.service.syncNow();
      await b.service.syncNow();
      final rulesOnB = await RecurringRepository(b.db).getRules();
      expect(rulesOnB.length, 1);
      expect(rulesOnB.single.uuid, rule.uuid);

      // 同一时刻两台手机各自补齐到期的 3 期。
      final dueNow = DateTime(2027, 4, 1, 9);
      final genA = await RecurringGenerator(a.db).generateDue(now: dueNow);
      final genB = await RecurringGenerator(b.db).generateDue(now: dueNow);
      expect(genA.generatedCount, 3);
      expect(genB.generatedCount, 3);

      // 互相同步，LWW 按同一个确定性 uuid 合并。
      await a.service.syncNow();
      await b.service.syncNow();
      await a.service.syncNow();

      Future<List<Bill>> periodicBills(TestDevice device) async {
        final rows = await (device.db.select(device.db.bills).get());
        return rows.where((b) => b.deletedAt == null && b.recurringRuleId != null).toList()
          ..sort((x, y) => x.occurredAt.compareTo(y.occurredAt));
      }

      final billsA = await periodicBills(a);
      final billsB = await periodicBills(b);
      expect(billsA.length, 3);
      expect(billsB.length, 3);
      final uuidsA = billsA.map((b) => b.uuid).toSet();
      final uuidsB = billsB.map((b) => b.uuid).toSet();
      expect(uuidsB, uuidsA);
      expect(uuidsA.length, 3);
      expect(
        billsA.map((b) => b.recurringOccurrence),
        ['2027-01-31', '2027-02-28', '2027-03-31'],
      );
      expect(
        billsB.map((b) => b.recurringOccurrence),
        ['2027-01-31', '2027-02-28', '2027-03-31'],
      );
      expect(
        uuidsA,
        {
          for (final key in ['2027-01-31', '2027-02-28', '2027-03-31'])
            recurringBillUuid(rule.uuid, key),
        },
      );
    });
  });
}
