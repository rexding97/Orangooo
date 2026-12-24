import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/recurring/recurring_generator.dart';
import 'package:chengtuan_ledger/data/recurring/recurring_schedule.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/recurring_repository.dart';
import 'package:chengtuan_ledger/data/repositories/tag_repository.dart';
import 'package:flutter_test/flutter_test.dart';

import 'sync_test_helpers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeSyncBackend backend;
  late TestDevice a, b;

  Future<void> login(TestDevice d, String user, String password) =>
      d.service.login(serverUrl: 'https://sync.example', username: user, password: password);

  /// 一轮同步产生了新改动时会自动再跑一轮，等它全部结束。
  Future<void> sync(TestDevice d) async {
    await d.service.syncNow();
    do {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    } while (d.service.syncing);
  }

  Future<List<BillTag>> links(TestDevice d) async => [
        for (final l in await d.db.select(d.db.billTags).get())
          if (l.deletedAt == null) l,
      ];

  /// 两台手机都有同一条带标签的周期规则，但都还没生成账单。
  setUp(() async {
    backend = FakeSyncBackend();
    a = await createTestDevice(backend, 'a');
    b = await createTestDevice(backend, 'b');
    addTearDown(a.dispose);
    addTearDown(b.dispose);
    await login(a, 'demo', 'demo-pass');
    await login(b, 'xiaotuan', 'tt-pass');
    final ledger = (await a.db.select(a.db.ledgers).get()).first;
    final tagId = await TagRepository(a.db).createTag(ledgerId: ledger.id, name: '固定支出');
    // 开始日期在很远的将来，同步时不会自动生成。
    await RecurringRepository(a.db).createRule(
      ledgerId: ledger.id,
      frequency: RecurringFrequency.monthly,
      startDate: DateTime(2090, 1, 1),
      type: BillType.expense,
      amountCents: 350000,
      tagIds: [tagId],
    );
    await sync(a);
    await sync(b);
  });

  test('两台手机离线各生成一次带标签的周期账单，同步后标签只有一份', () async {
    for (final d in [a, b]) {
      final result = await RecurringGenerator(d.db).generateDue(now: DateTime(2090, 1, 2));
      expect(result.generatedCount, 1);
    }
    for (final d in [a, b, a]) {
      await sync(d);
    }
    expect(await links(a), hasLength(1));
    expect(await links(b), hasLength(1));
    expect((await links(a)).single.uuid, (await links(b)).single.uuid);
  });

  test('旧版本留下的重复标签会清掉，两台手机留下的是同一条', () async {
    // 旧版本：两台手机各用随机编号给同一笔周期账单挂了同一个标签。
    await RecurringGenerator(a.db).generateDue(now: DateTime(2090, 1, 2));
    await a.db.customStatement("UPDATE bill_tags SET uuid = 'random-b'");
    await a.db.customStatement(
      "INSERT INTO bill_tags (uuid, created_at, updated_at, bill_id, tag_id) "
      "SELECT 'random-a', created_at, updated_at, bill_id, tag_id FROM bill_tags",
    );
    await sync(a);
    await sync(b);
    for (final d in [a, b, a, b]) {
      await RecurringGenerator(d.db).generateDue(now: DateTime(2090, 1, 2));
      await sync(d);
    }
    for (final d in [a, b]) {
      expect((await links(d)).map((l) => l.uuid), ['random-a']);
    }
    // 重复执行不再改动任何行。
    final before = await a.db.select(a.db.billTags).get();
    await RecurringGenerator(a.db).generateDue(now: DateTime(2090, 1, 2));
    expect(await a.db.select(a.db.billTags).get(), before);
  });

  test('重复标签的时间比本机时钟还新，清理一次就停，不会反复同步', () async {
    await sync(a);
    await RecurringGenerator(a.db).generateDue(now: DateTime(2090, 1, 2));
    await a.db.customStatement(
      "INSERT INTO bill_tags (uuid, created_at, updated_at, bill_id, tag_id) "
      "SELECT 'random-a', created_at, updated_at, bill_id, tag_id FROM bill_tags",
    );
    // 同步过程中会按真实时间（早于 2090 年）自动清理。
    await sync(a).timeout(const Duration(seconds: 10));
    await sync(b).timeout(const Duration(seconds: 10));
    expect(await links(a), hasLength(1));
    expect(await links(b), hasLength(1));
    expect(a.service.pendingCount, 0);
  });

  test('用户自己挂的标签不动', () async {
    final ledger = (await a.db.select(a.db.ledgers).get()).first;
    final tag = (await a.db.select(a.db.tags).get()).first;
    final repo = BillRepository(a.db);
    for (var i = 0; i < 2; i++) {
      await repo.createBill(
        ledgerId: ledger.id,
        type: BillType.expense,
        amountCents: 100,
        occurredAt: DateTime(2026, 12, 1),
        tagIds: [tag.id],
      );
    }
    await RecurringGenerator(a.db).generateDue(now: DateTime(2026, 12, 2));
    expect(await links(a), hasLength(2));
  });

  test('标签关联编号的公式固定', () {
    expect(
      recurringBillTagUuid('bill-1', 'tag-1'),
      'ac643167-e32b-56da-ac55-063d2fc32181',
    );
  });
}
