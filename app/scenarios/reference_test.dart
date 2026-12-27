import 'dart:async';
import 'dart:io';

import 'package:chengtuan_ledger/ai/assistant_query_runner.dart';
import 'package:chengtuan_ledger/ai/bill_export.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/recurring/recurring_generator.dart';
import 'package:chengtuan_ledger/data/repositories/account_repository.dart';
import 'package:chengtuan_ledger/data/repositories/attachment_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/budget_repository.dart';
import 'package:chengtuan_ledger/data/repositories/category_repository.dart';
import 'package:chengtuan_ledger/data/repositories/models.dart';
import 'package:chengtuan_ledger/data/repositories/recurring_repository.dart';
import 'package:chengtuan_ledger/data/repositories/stream_utils.dart';
import 'package:chengtuan_ledger/data/repositories/tag_repository.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';

import 'fixture.dart';

void main() {
  late ScenarioPhone phone;
  late AppDatabase db;
  late int ledger;
  late BillRepository bills;
  late AccountRepository accounts;
  late CategoryRepository cats;
  late TagRepository tags;
  final at = DateTime(2026, 1, 1);
  setUp(() async {
    final tmp = await Directory.systemTemp.createTemp('references_');
    addTearDown(() => tmp.delete(recursive: true));
    phone = await ScenarioPhone.create(tmp, 'local');
    db = phone.db;
    ledger = (await db.select(db.ledgers).get()).single.id;
    bills = BillRepository(db);
    accounts = AccountRepository(db);
    cats = CategoryRepository(db);
    tags = TagRepository(db);
  });
  Future<int> bill({
    int? account,
    String name = '',
    int? category,
    List<int> tagIds = const [],
    BillType type = BillType.expense,
  }) => bills.createBill(
    ledgerId: ledger,
    type: type,
    amountCents: 1234,
    occurredAt: at,
    accountId: account,
    account: name,
    categoryId: category,
    tagIds: tagIds,
  );
  Future<List<BillListItem>> list({int? account, int? tag}) =>
      bills.getBillList(
        start: at,
        end: DateTime(2027),
        accountId: account,
        tagId: tag,
      );
  Future<int> category(String name) =>
      cats.createCategory(ledgerId: ledger, name: name);
  Future<int> tag(String name) => tags.createTag(ledgerId: ledger, name: name);
  test('C03 期初与期间结余分开，停用和改名不丢历史', () async {
    final id = await accounts.createAccount(
      ledgerId: ledger,
      name: '旧卡',
      initialBalanceCents: -500,
    );
    await bill(account: id);
    await bill(name: '旧卡');
    await accounts.updateAccount(
      id: id,
      name: '新卡',
      kind: AccountKind.other,
      initialBalanceCents: -500,
    );
    await accounts.setArchived(id, true);
    final rows = await list(account: id);
    expect(rows, hasLength(2));
    expect(
      rows.every((r) => r.bill.account == '新卡' && r.bill.accountId == id),
      isTrue,
    );
    expect(summarizeBillItems(rows).balanceCents, -2468);
    expect((await accounts.getAccount(id))!.initialBalance, -500);
  });
  test('C04 旧账名称有空白时账户详情与删除保护一致', () async {
    final id = await accounts.createAccount(ledgerId: ledger, name: '交通卡');
    await bill(name: ' 交通卡 ');
    expect(await list(account: id), hasLength(1));
    final references = await accounts.countBillsUsingAccount(id);
    try {
      await accounts.deleteAccount(id);
    } on StateError {
      /* 使用中的账户应拒绝删除。 */
    }
    expect([references, await accounts.getAccount(id) != null], [1, true]);
  });
  test('C05 转账不计入支出，CSV 保留类型', () async {
    await bill(type: BillType.transfer);
    final rows = await list();
    expect(rows.single.bill.type, BillType.transfer);
    expect(summarizeBillItems(rows).balanceCents, 0);
    expect(budgetSpentCents(rows, null, []), 0);
    expect(
      billsToCsv(rows, await AssistantBillMatcher.load(db)),
      contains(',转账,'),
    );
  });
  for (final conflict in [false, true]) {
    test('K01 分类迁移后有效预算应指向有效分类，目标已有预算=$conflict', () async {
      final a = await category('旧预算类'), b = await category('新预算类');
      final budgets = BudgetRepository(db);
      for (final id in [a, if (conflict) b]) {
        await budgets.createBudget(
          ledgerId: ledger,
          categoryId: id,
          period: BudgetPeriod.monthly,
          amountCents: id == a ? 5000 : 8000,
        );
      }
      await bill(category: a);
      await RecurringRepository(db).createRule(
        ledgerId: ledger,
        frequency: RecurringFrequency.monthly,
        startDate: at,
        categoryId: a,
        type: BillType.expense,
        amountCents: 50,
      );
      await cats.deleteCategoryTree(categoryId: a, targetCategoryId: b);
      expect((await list()).single.bill.categoryId, b);
      expect((await db.select(db.recurringRules).get()).single.categoryId, b);
      final active = await cats.getCategories(includeHidden: true);
      final ids = active.map((c) => c.id).toSet();
      final current = await budgets.getBudgets();
      debugPrint(
        'K01 target=$b budgets=${current.map((x) => [x.categoryId, x.amount])}',
      );
      expect(
        current
            .where((x) => x.categoryId != null && !ids.contains(x.categoryId))
            .map((x) => x.amount),
        isEmpty,
      );
    });
  }
  test('K02 软删账单后迁移分类，再撤销不应恢复到已删分类', () async {
    final a = await category('旧分类'), b = await category('新分类');
    final id = await bill(category: a);
    await bills.softDeleteBill(id);
    await cats.deleteCategoryTree(categoryId: a, targetCategoryId: b);
    await bills.restoreBills([id]);
    final row = (await list()).single;
    expect(row.bill.categoryId, isIn([null, b]));
  });
  test('K03 子分类移动后重新计算两个一级预算和总支出', () async {
    final a = await category('旧父'), b = await category('新父');
    final child = await cats.createCategory(
      ledgerId: ledger,
      name: '子项',
      parentId: a,
    );
    await bill(category: child);
    Future<List<int>> totals() async {
      final rows = await list();
      final active = await cats.getCategories();
      return [
        for (final id in [a, b, null]) budgetSpentCents(rows, id, active),
      ];
    }

    expect(await totals(), [1234, 0, 1234]);
    await cats.moveCategory(id: child, parentId: b);
    expect(await totals(), [0, 1234, 1234]);
  });
  test('K04 合并标签后历史账单与下一期周期账单都使用新标签', () async {
    final a = await tag('旧标签'), b = await tag('新标签');
    await RecurringRepository(db).createRule(
      ledgerId: ledger,
      frequency: RecurringFrequency.daily,
      startDate: at,
      type: BillType.expense,
      amountCents: 100,
      tagIds: [a],
    );
    final gen = RecurringGenerator(db);
    await gen.generateDue(now: at);
    expect(await tags.mergeTag(fromId: a, toId: b), 1);
    expect(await list(tag: b), hasLength(1));
    await gen.generateDue(now: DateTime(2026, 1, 2));
    expect(await list(), hasLength(2));
    expect(await list(tag: b), hasLength(2));
  });
  test('K05 合并父子标签，已有目标标签只保留一次', () async {
    final a = await tag('旧父'), b = await tag('目标');
    final child = await tags.createTag(
      ledgerId: ledger,
      name: '旧子',
      parentId: a,
    );
    final id = await bill(tagIds: [a, child, b]);
    expect(await list(tag: a), hasLength(1));
    expect(await tags.mergeTag(fromId: a, toId: b), 1);
    expect((await tags.getTagsForBill(id)).map((t) => t.id), [b]);
  });
  for (final image in [true, false]) {
    test('B04 同秒撤销不应恢复独立移除的${image ? '附件' : '标签'}', () async {
      await phone.bill('临时', 100);
      final id = (await list()).single.bill.id;
      if (image) {
        await AttachmentRepository(
          db,
        ).removeAttachment((await db.select(db.attachments).get()).single.id);
      } else {
        await bills.setBillTags(id, [await tag('旧标签')]);
        await bills.setBillTags(id, []);
      }
      await bills.softDeleteBill(id);
      final table = image ? 'attachments' : 'bill_tags';
      await db.customStatement(
        'UPDATE $table SET deleted_at=(SELECT deleted_at FROM bills WHERE id=?)',
        [id],
      );
      expect(
        (await db
            .customSelect('SELECT * FROM $table WHERE deleted_at IS NOT NULL')
            .get()),
        hasLength(1),
      );
      await bills.restoreBills([id]);
      final row = (await list()).single;
      expect(image ? row.attachments : row.tags, isEmpty);
    });
  }
  for (final cancel in [false, true]) {
    test('U01 异步旧读完成前有更新，退出页面=$cancel', () async {
      final started = Completer<void>(),
          release = Completer<void>(),
          fresh = Completer<void>();
      final seen = <int>[];
      final sub =
          watchWithTableUpdates(db, () async {
            final n = (await list()).length;
            if (!started.isCompleted) {
              started.complete();
              await release.future;
            }
            return n;
          }).listen((n) {
            seen.add(n);
            if (n == 1 && !fresh.isCompleted) fresh.complete();
          });
      addTearDown(sub.cancel);
      await started.future.timeout(const Duration(seconds: 2));
      await bill();
      await Future<void>.delayed(Duration.zero);
      if (cancel) {
        await sub.cancel();
      }
      release.complete();
      if (cancel) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      } else {
        await fresh.future.timeout(const Duration(seconds: 2));
      }
      expect(seen, cancel ? <int>[] : [1]);
    });
  }
  test('P14 周期规则写失败后账户和多批账单一起回滚，重试只涨一版', () async {
    final id = await accounts.createAccount(ledgerId: ledger, name: 'old');
    await db.customStatement(
      """WITH RECURSIVE nums(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM nums WHERE i<501)
      INSERT INTO bills(uuid,ledger_id,type,amount,occurred_at,created_at,updated_at,device_id,account_id,account,rev)
      SELECT 'batch-'||i,$ledger,'expense',100,1000,1000,1000,'local',$id,'old',i FROM nums""",
    );
    await bill(name: '　old　');
    await RecurringRepository(db).createRule(
      ledgerId: ledger, accountId: id, account: 'old',
      frequency: RecurringFrequency.monthly, startDate: at,
      type: BillType.expense, amountCents: 100,
    );
    Future<void> rename() => accounts.updateAccount(id: id, name: 'new', kind: AccountKind.other);
    final before = await db.select(db.bills).get();
    final versions = {for (final b in before) b.id: b.rev};
    final rule = await db.select(db.recurringRules).getSingle();
    await db.customStatement('DELETE FROM sync_outbox');
    await db.customStatement("CREATE TRIGGER fail_rule BEFORE UPDATE ON recurring_rules BEGIN SELECT RAISE(ABORT,'rule fault'); END");
    await expectLater(rename(), throwsA(predicate((e) => e.toString().contains('rule fault'))));
    expect(await db.customSelect('SELECT * FROM sync_outbox').get(), isEmpty);
    expect((await accounts.getAccount(id))!.name, 'old');
    expect(await db.select(db.bills).get(), unorderedEquals(before));
    expect(await db.select(db.recurringRules).getSingle(), rule);
    await db.customStatement('DROP TRIGGER fail_rule');
    await rename();
    final account = (await accounts.getAccount(id))!;
    final after = await db.select(db.bills).get();
    expect(after, hasLength(502));
    expect(after.every((b) => b.accountId == id && b.account == 'new' &&
        b.rev == versions[b.id]! + 1 && b.updatedAt == account.updatedAt), isTrue);
    final updated = await db.select(db.recurringRules).getSingle();
    expect(updated.account, 'new');
    expect(updated.rev, rule.rev + 1);
    expect(updated.updatedAt, account.updatedAt);
    final queued = await db.customSelect('SELECT table_name, row_uuid FROM sync_outbox').get();
    expect(queued.map((r) => (r.read<String>('table_name'), r.read<String>('row_uuid'))),
      unorderedEquals([
        ('accounts', account.uuid),
        ('recurring_rules', updated.uuid),
        for (final b in after) ('bills', b.uuid),
      ]),
    );
  });

  test('P14 大批量账户改名级联与单账户筛选', () async {
    for (final n in [500, 5000]) {
      final id = await accounts.createAccount(ledgerId: ledger, name: 'card$n');
      await db.customStatement(
        """WITH RECURSIVE nums(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM nums WHERE i<$n)
 INSERT INTO bills(uuid,ledger_id,type,amount,occurred_at,created_at,updated_at,device_id,account_id,account)
 SELECT 'card$n-'||i,$ledger,'expense',100,${at.millisecondsSinceEpoch ~/ 1000},1000,1000,'local',$id,'card$n' FROM nums""",
      );
      final updates = <int>[], reads = <int>[];
      for (int round = 0; round < 6; round++) {
        final name = 'renamed$n-$round';
        final sw = Stopwatch()..start();
        await accounts.updateAccount(
          id: id,
          name: name,
          kind: AccountKind.other,
        );
        final update = sw.elapsedMicroseconds;
        sw.reset();
        final rows = await list(account: id);
        final read = sw.elapsedMicroseconds;
        expect(rows, hasLength(n));
        expect(rows.every((r) => r.bill.account == name), isTrue);
        if (round > 0) {
          updates.add(update);
          reads.add(read);
        }
      }
      updates.sort();
      reads.sort();
      debugPrint(
        'P14 n=$n rename_ms=${updates[2] / 1000} read_ms=${reads[2] / 1000}',
      );
    }
  });

  for (final table in ['accounts', 'categories', 'tags']) {
    test('K06 同一账本并发创建同名 $table 应只成功一次', () async {
      const name = '同名并发项';
      Future<bool> create() async {
        try {
          switch (table) {
            case 'accounts':
              await accounts.createAccount(ledgerId: ledger, name: name);
            case 'categories':
              await category(name);
            case 'tags':
              await tag(name);
            default:
              throw ArgumentError(table);
          }
          return true;
        } on StateError catch (e) {
          if (!e.toString().contains('同名')) rethrow;
          return false;
        }
      }

      final result = await Future.wait([create(), create()]);
      final rows = await db
          .customSelect(
            "SELECT id FROM $table WHERE name='同名并发项' AND deleted_at IS NULL",
          )
          .get();
      expect([result.where((ok) => ok).length, rows.length], [1, 1]);
    });
  }
  test('P15 单账户结果固定为一笔，增加同年其他账户的账单', () async {
    final id = await accounts.createAccount(ledgerId: ledger, name: '仅一笔');
    final other = await accounts.createAccount(ledgerId: ledger, name: '其他卡');
    final expected = await bill(account: id);
    int previous = 0;
    for (final n in [1000, 10000, 50000]) {
      await db.customStatement(
        """WITH RECURSIVE nums(i) AS (SELECT ${previous + 1} UNION ALL SELECT i+1 FROM nums WHERE i<$n)
 INSERT INTO bills(uuid,ledger_id,type,amount,occurred_at,created_at,updated_at,device_id,account_id,account)
 SELECT 'other-'||i,$ledger,'expense',100,${at.millisecondsSinceEpoch ~/ 1000},1000,1000,'local',$other,'其他卡' FROM nums""",
      );
      previous = n;
      final samples = <int>[];
      for (int i = 0; i < 6; i++) {
        final sw = Stopwatch()..start();
        final rows = await list(account: id);
        if (i > 0) samples.add(sw.elapsedMicroseconds);
        expect(rows.single.bill.id, expected);
      }
      samples.sort();
      debugPrint('P15 unrelated=$n median_ms=${samples[2] / 1000}');
    }
  });
}
