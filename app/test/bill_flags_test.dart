// 不计入收支、主从账单：本机读写、各处合计的口径、经服务器往返、新旧版本互通、备份和交接。
import 'package:chengtuan_ledger/ai/assistant_api.dart';
import 'package:chengtuan_ledger/ai/assistant_query_runner.dart';
import 'package:chengtuan_ledger/data/backup/handoff_snapshot.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart' hide RowVersion;
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/budget_repository.dart';
import 'package:chengtuan_ledger/data/repositories/ledger_repository.dart';
import 'package:chengtuan_ledger/data/repositories/models.dart';
import 'package:chengtuan_ledger/data/repositories/refund_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/features/stats/stats_models.dart';
import 'package:chengtuan_ledger/sync/sync_models.dart';
import 'package:chengtuan_ledger/sync/versions/record_schema.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'p2p_test_helpers.dart';
import 'sync_test_helpers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('本机', () {
    late AppDatabase db;
    late BillRepository bills;
    late int ledgerId;
    final day = DateTime(2026, 12, 18, 12);

    setUp(() async {
      db = AppDatabase(NativeDatabase.memory(), deviceId: 'dev-a');
      await seedIfNeeded(db, now: DateTime(2026, 12, 1));
      ledgerId = (await LedgerRepository(db).getDefaultLedger()).id;
      bills = BillRepository(db);
    });
    tearDown(() => db.close());

    Future<int> add(int cents, {BillType type = BillType.expense, String title = '', DateTime? at, bool excluded = false}) =>
        bills.createBill(
          ledgerId: ledgerId, type: type, amountCents: cents, occurredAt: at ?? day, title: title, excluded: excluded,
        );
    Future<List<BillListItem>> month() => bills.getBillList(start: DateTime(2026, 12), end: DateTime(2027, 1));
    Future<BillListItem> item(int id) async => (await month()).singleWhere((it) => it.bill.id == id);

    test('不计入收支：账单照常在列表里，汇总、预算、统计都不算它；改回来就又算了', () async {
      final lunch = await add(2500, title: '午饭');
      final paidForFriend = await add(30000, title: '帮同事垫的');
      await add(800000, type: BillType.income, title: '工资');
      final borrowed = await add(100000, type: BillType.income, title: '团子还我的钱');

      expect(await bills.setExcluded([paidForFriend, borrowed], true), unorderedEquals([paidForFriend, borrowed]));
      // 已经是这样的不再动，也不多推一次同步。
      expect(await bills.setExcluded([paidForFriend], true), isEmpty);

      final items = await month();
      expect(items, hasLength(4));
      final summary = summarizeBillItems(items);
      expect((summary.expenseNetCents, summary.incomeCents, summary.billCount, summary.excludedCount), (2500, 800000, 4, 2));
      expect(budgetSpentCents(items, null, const []), 2500);

      final stats = computeStatsSnapshot(
        current: items, previous: null, period: StatsPeriod.current(StatsMode.month, day),
        categories: const [], members: const [],
      );
      expect((stats.expense.totalCents, stats.expense.count), (2500, 1));
      expect((stats.income.totalCents, stats.income.count), (800000, 1));
      expect(stats.members.fold(0, (sum, m) => sum + m.expenseCents), 2500);
      final friend = items.singleWhere((it) => it.bill.id == paidForFriend);
      expect(
        billMatchesCategory(friend, kind: StatsKind.expense, topCategoryId: 0, categoryById: const {}),
        isFalse,
        reason: '点进分类看到的账单加起来要等于那一块的金额',
      );
      // 卡片上还是原来的金额，只是不算进合计。
      expect((friend.netAmountCents, friend.countedCents, friend.counted), (30000, 0, false));

      await bills.setExcluded([paidForFriend], false);
      expect(summarizeBillItems(await month()).expenseNetCents, 32500);
      expect((await item(lunch)).counted, isTrue);
    });

    test('不计入收支：退超了照样要提醒核对；转账本来就不算，不用标', () async {
      final id = await add(1000, excluded: true);
      await db.into(db.refunds).insert(RefundsCompanion.insert(
        uuid: 'r-over', billId: id, amount: 1500, occurredAt: day, createdAt: day, updatedAt: day,
      ));
      final transfer = await add(5000, type: BillType.transfer);
      expect(await bills.setExcluded([transfer], true), isEmpty);
      final summary = summarizeBillItems(await month());
      expect((summary.expenseNetCents, summary.overCents, summary.excludedCount), (0, 500, 1));
    });

    test('记的时候、改的时候都能标；不传就保持原样', () async {
      final id = await add(1200, excluded: true);
      Future<void> edit({bool? excluded, BillType type = BillType.expense}) => bills.updateBill(
        id: id, type: type, amountCents: 1200, account: '', occurredAt: day, note: '改过', merchant: '', excluded: excluded,
      );
      await edit();
      expect((await bills.getBill(id))!.excluded, isTrue, reason: '只改备注不能把标记弄丢');
      await edit(excluded: false);
      expect((await bills.getBill(id))!.excluded, isFalse);
    });

    test('助手查账：平时不把不计入收支的算进来，并说明有几笔没算；带上条件才只查它们', () async {
      await add(2500, title: '午饭');
      await add(30000, title: '帮同事垫的', excluded: true);
      Future<Map<String, dynamic>> ask([List<String> flags = const []]) async {
        final result = await runAssistantQuery(db, AssistantQuery(ranges: [AssistantRange.all()], flags: flags));
        return (result.payload['ranges'] as List).single as Map<String, dynamic>;
      }

      final usual = await ask();
      expect((usual['summary'] as Map)['expense'], '25.00');
      expect((usual['summary'] as Map)['count'], 1);
      expect((usual['summary'] as Map)['excluded_count'], 1);
      final only = await ask(['excluded']);
      expect((only['summary'] as Map)['expense'], '300.00');
      expect(((only['bills'] as List).single as Map)['excluded'], isTrue);
      expect((only['summary'] as Map).containsKey('excluded_count'), isFalse);
      expect(assistantFlagLabels['excluded'], '不计入收支');
    });

    test('主从账单：一笔主账单带几笔从账单，各自照常计入；主账单上有连同从账单的合计', () async {
      final dinner = await add(50000, title: '聚餐');
      final cake = await add(12000, title: '蛋糕', at: day.add(const Duration(hours: 1)));
      final fromTuanzi = await add(20000, type: BillType.income, title: '团子转我的', at: day.add(const Duration(hours: 2)));
      final gift = await add(8000, title: '代买的礼物', at: day.add(const Duration(hours: 3)), excluded: true);

      expect(await bills.linkSubBills(dinner, [cake, fromTuanzi, gift]), {cake: null, fromTuanzi: null, gift: null});
      // 已经挂在这笔下面的不动。
      expect(await bills.linkSubBills(dinner, [cake]), isEmpty);

      final main = await item(dinner);
      expect((main.isMain, main.subCount, main.isSub), (true, 3, false));
      // 聚餐 500 + 蛋糕 120 − 团子转回来的 200；不计入收支的礼物不算。
      expect(main.groupNetCents, 50000 + 12000 - 20000);
      final sub = await item(cake);
      expect((sub.isSub, sub.main!.id, sub.main!.title, sub.subCount), (true, dinner, '聚餐', 0));
      expect([for (final it in await bills.getSubBills(dinner)) it.bill.id], [cake, fromTuanzi, gift]);

      // 收支合计不因为关联而变：每一笔都是真实的一笔。
      final summary = summarizeBillItems(await month());
      expect((summary.expenseNetCents, summary.incomeCents), (62000, 20000));

      expect(await bills.unlinkSubBills([cake]), {cake: (await bills.getBill(dinner))!.uuid});
      expect((await item(cake)).main, isNull);
      expect((await item(dinner)).subCount, 2);
    });

    test('主从账单只有一层，也不能关联到自己', () async {
      final a = await add(1000, title: '甲');
      final b = await add(2000, title: '乙');
      final c = await add(3000, title: '丙');
      await bills.linkSubBills(a, [b]);
      Matcher refuses(String part) => throwsA(isA<BillLinkError>().having((e) => e.message, 'message', contains(part)));
      await expectLater(bills.linkSubBills(b, [c]), refuses('自己是从账单'));
      await expectLater(bills.linkSubBills(c, [a]), refuses('带着从账单'));
      await expectLater(bills.linkSubBills(a, [a]), refuses('它自己'));
      await expectLater(bills.linkSubBills(a, [99999]), refuses('不在了'));
      // 从账单可以直接换到另一笔主账单下面。
      expect(await bills.linkSubBills(c, [b]), {b: (await bills.getBill(a))!.uuid});
      expect((await item(a)).subCount, 0);
      expect((await item(b)).main!.id, c);
    });

    test('主账单删了，从账单变回独立的；从回收站找回来就又连上', () async {
      final a = await add(1000, title: '主');
      final b = await add(2000, title: '从');
      await bills.linkSubBills(a, [b]);
      final deleted = (await bills.batchDeleteBills([a])).single;
      expect((await item(b)).main, isNull);
      expect((await item(b)).bill.mainUuid, isNotNull, reason: '关联留着，主账单回来还认得');

      // 这时把「从」当成主账单用：留下的旧关联要清掉，不然「主」找回来以后就成了两层。
      final c = await add(500, title: '新的从');
      final before = await bills.linkSubBills(b, [c]);
      expect(before.keys, unorderedEquals([b, c]));
      await bills.restoreDeletions([deleted]);
      expect((await item(a)).subCount, 0);
      expect((await item(b)).subCount, 1);

      // 撤销这次关联：照原样放回去。
      await bills.setMainUuids(before);
      expect((await item(a)).subCount, 1);
      expect((await item(b)).main!.id, a);
      expect((await item(c)).main, isNull);
    });

    test('从账单删了就从主账单下面拿掉，退款照常算进合计', () async {
      final a = await add(10000, title: '主');
      final b = await add(4000, title: '从');
      await bills.linkSubBills(a, [b]);
      await RefundRepository(db).addRefund(billId: b, amountCents: 1000, occurredAt: day);
      expect((await item(a)).groupNetCents, 13000);
      await bills.softDeleteBill(b);
      final main = await item(a);
      expect((main.subCount, main.groupNetCents), (0, 0));
    });
  });

  group('同步', () {
    test('服务器同步：一部手机标的不计入收支和主从关联，另一部登录后一样；改回来也跟过去', () async {
      final backend = FakeSyncBackend();
      final a = await createTestDevice(backend, 'A');
      addTearDown(a.dispose);
      await a.service.login(serverUrl: 'https://ledger.test', username: 'demo', password: 'demo-pass');
      final ledger = await a.db.select(a.db.ledgers).getSingle();
      final repoA = BillRepository(a.db);
      final main = await repoA.createBill(
        ledgerId: ledger.id, type: BillType.expense, amountCents: 50000, occurredAt: DateTime(2026, 12, 20), title: '聚餐',
      );
      final sub = await repoA.createBill(
        ledgerId: ledger.id, type: BillType.income, amountCents: 20000, occurredAt: DateTime(2026, 12, 20, 13),
        title: '团子转我的', excluded: true,
      );
      await repoA.linkSubBills(main, [sub]);
      await a.service.syncNow();
      expect(a.service.pendingCount, 0);

      final mainUuid = (await repoA.getBill(main))!.uuid;
      final sent = backend.recordsForTable('bills').singleWhere((r) => r.data['title'] == '团子转我的');
      expect(sent.data, containsPair('excluded', true));
      expect(sent.data, containsPair('main_uuid', mainUuid));

      final b = await createTestDevice(backend, 'B');
      addTearDown(b.dispose);
      await b.service.login(serverUrl: 'https://ledger.test', username: 'xiaotuan', password: 'tt-pass');
      final repoB = BillRepository(b.db);
      Future<List<BillListItem>> onB() => repoB.getBillList(start: DateTime(2026, 12), end: DateTime(2027, 1));
      var got = await onB();
      final gotSub = got.singleWhere((it) => it.bill.title == '团子转我的');
      expect((gotSub.counted, gotSub.main!.title), (false, '聚餐'));
      expect(got.singleWhere((it) => it.bill.title == '聚餐').subCount, 1);

      await repoB.setExcluded([gotSub.bill.id], false);
      await repoB.unlinkSubBills([gotSub.bill.id]);
      await b.service.syncNow();
      await a.service.syncNow();
      final back = (await repoA.getBill(sub))!;
      expect((back.excluded, back.mainUuid), (false, null));
    });

    test('旧版手机发来的账单没有这两项：按没标、没关联；指着自己的关联不认', () async {
      final a = await P2pDevice.open('a', seeded: true);
      addTearDown(a.db.close);
      final ledger = await a.db.select(a.db.ledgers).getSingle();
      final id = await BillRepository(a.db).createBill(
        ledgerId: ledger.id, type: BillType.expense, amountCents: 1000, occurredAt: DateTime(2026, 12, 20), excluded: true,
      );
      final uuid = (await BillRepository(a.db).getBill(id))!.uuid;
      final record = (await a.engine.exportRows([('bills', uuid)])).values.single;
      SyncRecord withData(Map<String, dynamic> data, {int rev = 5}) => SyncRecord(
        table: record.table, uuid: record.uuid, rev: rev, updatedAt: '2027-01-01T00:00:00Z',
        deviceId: 'old-phone', deletedAt: null, data: data,
      );
      final old = {...record.data}..remove('excluded')..remove('main_uuid');

      // 设备直连的白名单：缺这一项不算格式错，补成没标。
      final clean = RecordSchema.normalize(withData(old));
      expect((clean.data['excluded'], clean.data['main_uuid']), (false, null));
      expect(() => RecordSchema.normalize(withData({...record.data, 'main_uuid': uuid})), throwsFormatException);
      expect(() => RecordSchema.normalize(withData({...record.data, 'excluded': 'yes'})), throwsFormatException);

      // 服务器同步：旧版改过这笔再推上来，这里照它的内容写，标记没了（整条以后改的为准）。
      await a.engine.applyRemoteRecords([withData(old)]);
      expect((await BillRepository(a.db).getBill(id))!.excluded, isFalse);
      await a.engine.applyRemoteRecords([withData({...record.data, 'main_uuid': uuid}, rev: 6)]);
      expect((await BillRepository(a.db).getBill(id))!.mainUuid, isNull);
    });

    test('整库导出带着这两项，供备份使用；主账单没了的关联在备份里照样留着', () async {
      final a = await P2pDevice.open('a', seeded: true);
      addTearDown(a.db.close);
      final ledger = await a.db.select(a.db.ledgers).getSingle();
      final repo = BillRepository(a.db);
      Future<int> add(String title) => repo.createBill(
        ledgerId: ledger.id, type: BillType.expense, amountCents: 1000, occurredAt: DateTime(2026, 12, 20), title: title,
      );
      final main = await add('主');
      final sub = await add('从');
      await repo.linkSubBills(main, [sub]);
      await repo.setExcluded([sub], true);
      await repo.softDeleteBill(main);

      final records = RecordSchema.dropDangling(await a.engine.exportAllRecords());
      final exported = records.singleWhere((r) => r.table == 'bills' && r.data['title'] == '从');
      expect(exported.data['excluded'], isTrue);
      expect(exported.data['main_uuid'], isNotNull);
    });
  });

  test('同机交接的快照定在旧格式，带不走这两项：有账单标了或关联了就拒绝交出，不悄悄丢下', () async {
    final a = await createTestDevice(FakeSyncBackend(), 'A');
    addTearDown(a.dispose);
    final ledger = await a.db.select(a.db.ledgers).getSingle();
    final repo = BillRepository(a.db);
    final id = await repo.createBill(
      ledgerId: ledger.id, type: BillType.expense, amountCents: 1000, occurredAt: DateTime(2026, 12, 20),
    );
    var n = 0;
    Future<Object?> export() async {
      final into = await a.dir.createTemp('handoff${n++}');
      await into.delete();
      return HandoffSnapshot.export(a.db, a.store, into);
    }

    // 没标的时候这本账交得出去，下面的拒绝才说明问题。
    await export();
    final carries = throwsA(isA<FormatException>().having((e) => e.message, 'message', contains('带不走')));
    await repo.setExcluded([id], true);
    await expectLater(export(), carries);
    await repo.setExcluded([id], false);
    await (a.db.update(a.db.bills)..where((b) => b.id.equals(id))).write(const BillsCompanion(mainUuid: Value('someone')));
    await expectLater(export(), carries);
    await repo.setMainUuids({id: null});
    await export();
  });
}
