import 'dart:io';

import 'package:chengtuan_ledger/ai/agent_actions.dart';
import 'package:chengtuan_ledger/ai/assistant_api.dart';
import 'package:chengtuan_ledger/data/backup/ledger_backup.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/repositories/item_repository.dart';
import 'package:chengtuan_ledger/sync/sync_engine.dart';
import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:flutter_test/flutter_test.dart';

import 'p2p_test_helpers.dart';
import 'sync_test_helpers.dart';

typedef _State = (String name, int quantity, int cost, int used);

final _at = DateTime(2026, 12, 18);

Future<_State> _state(AppDatabase db) async {
  final item = (await ItemRepository(db).getItemDetails()).single.item;
  return (item.name, item.quantity, item.totalCost, item.usedCount);
}

Future<int> _itemId(AppDatabase db) async => (await db.select(db.items).get()).single.id;

Future<void> _buy(AppDatabase db, int cents) async => ItemRepository(db).addBuy(
  itemId: await _itemId(db),
  quantity: 1,
  amountCents: cents,
  occurredAt: _at,
);

/// 更新时间只到秒，把这台的物品行往后拨，让它一定胜出。
Future<void> _newer(AppDatabase db) =>
    db.customStatement('UPDATE items SET updated_at = updated_at + 60');

/// 撤销一笔买入：流水删掉，行上的库存和花费改回去。
Future<void> _undoBuy(AppDatabase db, int logId) async {
  final item = (await db.select(db.items).get()).single;
  final log = await (db.select(db.itemLogs)..where((l) => l.id.equals(logId))).getSingle();
  await (db.update(db.items)..where((i) => i.id.equals(item.id))).write(
    ItemsCompanion(
      quantity: Value(item.quantity - log.deltaQuantity),
      totalCost: Value(item.totalCost - log.amount),
      updatedAt: Value(DateTime.now()),
      deviceId: Value(db.deviceId),
      rev: Value(item.rev + 1),
    ),
  );
  await ItemRepository(db).removeLog(logId);
}

Future<int> _count(AppDatabase db, String from) async =>
    (await db.customSelect('SELECT COUNT(*) AS c FROM $from').getSingle()).read<int>('c');

Future<int> _create(AppDatabase db, {int ledgerId = 1}) => ItemRepository(db).createItem(
  ledgerId: ledgerId,
  name: '茶包',
  quantity: 1,
  totalCostCents: 100,
  purchasedAt: _at,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  group('服务器同步', () {
    late FakeSyncBackend backend;
    late TestDevice a, b;

    Future<TestDevice> phone(String name) async {
      final d = await createTestDevice(backend, name);
      addTearDown(d.dispose);
      await d.service.login(
        serverUrl: 'https://ledger.test',
        username: 'demo',
        password: 'demo-pass',
      );
      await syncUntilIdle(d);
      return d;
    }

    Future<void> sync([List<TestDevice>? order]) async {
      for (final d in order ?? [a, b, a, b]) {
        await syncUntilIdle(d);
        expect(d.service.lastError, isNull);
      }
    }

    /// 两台和一台全新的设备结果一样，之后再同步没有东西可推。
    Future<void> expectAll(_State want) async {
      final c = await phone('third${backend.tokenCounter}');
      final pushes = backend.pushCalls;
      await sync([a, b, c, a]);
      expect(backend.pushCalls, pushes);
      for (final d in [a, b, c]) {
        expect(await _state(d.db), want, reason: d.name);
        expect(await _count(d.db, 'sync_outbox'), 0, reason: d.name);
      }
    }

    setUp(() async {
      backend = FakeSyncBackend();
      a = await phone('chengzi');
      b = await phone('tuanzi');
      final ledger = (await a.db.select(a.db.ledgers).get()).single;
      await _create(a.db, ledgerId: ledger.id);
      await sync();
    });

    for (final aWins in [true, false]) {
      for (final aFirst in [true, false]) {
        test('两端各补货：${aWins ? 'A' : 'B'} 的行较新，${aFirst ? 'A' : 'B'} 先推', () async {
          await _buy(a.db, 200);
          await _buy(b.db, 300);
          await _newer(aWins ? a.db : b.db);
          await sync(aFirst ? [a, b, a, b] : [b, a, b, a]);
          await expectAll(('茶包', 3, 600, 0));
        });
      }
    }

    test('一端补货一端使用', () async {
      await _buy(a.db, 200);
      await ItemRepository(b.db).addUse(itemId: await _itemId(b.db), occurredAt: _at);
      await _newer(b.db);
      await sync();
      await expectAll(('茶包', 1, 300, 1));
    });

    test('一端补货一端改名：名字和库存都保留', () async {
      await _buy(a.db, 200);
      await ItemRepository(b.db).renameItem(await _itemId(b.db), '红茶包');
      await _newer(b.db);
      await sync();
      await expectAll(('红茶包', 2, 300, 0));
    });

    test('一端撤销买入、一端随后补货：新设备靠删掉的流水得到同样花费', () async {
      final log = await ItemRepository(a.db).addBuy(
        itemId: await _itemId(a.db),
        quantity: 1,
        amountCents: 200,
        occurredAt: _at,
      );
      await sync();
      final same = (await b.db.select(b.db.itemLogs).get()).singleWhere((l) => l.amount == 200);
      expect(log, isPositive);
      await _undoBuy(b.db, same.id);
      await _buy(a.db, 50);
      await _newer(a.db);
      await sync();
      await expectAll(('茶包', 2, 150, 0));

      final c = await phone('fresh');
      expect(await _count(c.db, 'item_logs WHERE deleted_at IS NOT NULL'), 1);
      final detail = (await ItemRepository(c.db).getItemDetails()).single;
      expect([for (final l in detail.logs) l.amount]..sort(), [50, 100]);
      expect(await _count(c.db, 'sync_outbox'), 0);
    });

    test('流水和物品行分批到达', () async {
      await _buy(a.db, 200);
      await _buy(b.db, 300);
      backend.pageLimit = 1;
      await sync();
      await expectAll(('茶包', 3, 600, 0));
    });

    test('分页时删掉的流水先于物品行到达：新设备照样存下来', () async {
      await ItemRepository(a.db).addBuy(
        itemId: await _itemId(a.db),
        quantity: 1,
        amountCents: 200,
        occurredAt: _at,
      );
      await sync();
      final same = (await b.db.select(b.db.itemLogs).get()).singleWhere((l) => l.amount == 200);
      await _undoBuy(b.db, same.id);
      await sync([b]);
      // 这之后才改物品行，它在服务器上排到删掉的流水后面。
      await _buy(a.db, 50);
      await _newer(a.db);
      await sync();
      backend.pageLimit = 1;
      await expectAll(('茶包', 2, 150, 0));
    });

    test('删掉的物品：新设备和老设备都能应用，不留暂存', () async {
      await _buy(a.db, 200);
      await sync();
      await ItemRepository(a.db).deleteItem(await _itemId(a.db));
      backend.pageLimit = 1;
      await sync();
      final c = await phone('third');
      for (final d in [a, b, c]) {
        await sync([d]);
        expect(await ItemRepository(d.db).getItemDetails(), isEmpty);
        expect(await _count(d.db, 'item_logs WHERE deleted_at IS NULL'), 0);
        expect(await _count(d.db, 'sync_outbox'), 0);
        expect(d.service.lastError, isNull);
        expect(await SyncEngine(db: d.db, mediaStore: d.store).metaGet('deferred_records'), isNull);
      }
    });

    test('旧版手动改过花费（没有流水）的物品保持手动值；没有创建流水的物品不动', () async {
      await a.db.customStatement('UPDATE items SET total_cost = 80, rev = rev + 1');
      await _newer(a.db);
      await a.db.customStatement(
        'INSERT INTO items (uuid, created_at, updated_at, ledger_id, name, quantity, total_cost, purchased_at) '
        "SELECT 'old-item', 1, 1, ledger_id, '老物品', 8, 900, 1 FROM items",
      );
      await a.db.customStatement(
        'INSERT INTO item_logs (uuid, created_at, updated_at, item_id, kind, delta_quantity, amount, occurred_at) '
        "SELECT 'old-log', 1, 1, id, 'buy', 1, 100, 1 FROM items WHERE uuid = 'old-item'",
      );
      await sync();
      final c = await phone('third');

      final dir = await Directory.systemTemp.createTemp('item_backup_');
      addTearDown(() => dir.delete(recursive: true));
      final backup = LedgerBackupService(db: c.db, mediaStore: c.store);
      final file = File('${dir.path}/ledger.zip');
      await backup.exportTo(file);
      await backup.importFile(file);

      for (final d in [a, b, c]) {
        final items = await ItemRepository(d.db).getItemDetails();
        expect(
          {for (final i in items) i.item.name: (i.item.quantity, i.item.totalCost)},
          {'茶包': (1, 80), '老物品': (8, 900)},
          reason: d.name,
        );
      }
    });

    test('手动改花费留下流水，两端一致；助手撤销后花费和流水都还原', () async {
      final executor = AgentActionExecutor(a.db);
      final prep = await executor.prepare(
        AgentAction(
          id: 'act_cost',
          name: 'config.update',
          risk: agentActionRisk('config.update'),
          arguments: const {
            'changes': [
              {'do': 'item.update', 'item': '茶包', 'cost_cents': 400, 'quantity': 2},
            ],
          },
        ),
      );
      final done = await executor.execute(prep);
      await sync();
      var log = (await ItemRepository(b.db).getItemDetails()).single.logs.singleWhere(
        (l) => l.kind == 'adjust',
      );
      expect((log.deltaQuantity, log.amount), (1, 300));
      await expectAll(('茶包', 2, 400, 0));

      await executor.undo(done.undo);
      await sync();
      expect((await ItemRepository(b.db).getItemDetails()).single.logs, hasLength(1));
      await expectAll(('茶包', 1, 100, 0));
    });

    test('手动改花费和别处补货都不丢', () async {
      await ItemRepository(a.db).updateItem(
        id: await _itemId(a.db),
        name: '茶包',
        totalCostCents: 80,
        purchasedAt: _at,
      );
      await _buy(b.db, 300);
      await _newer(a.db);
      await sync();
      await expectAll(('茶包', 2, 380, 0));
    });
  });

  group('设备直连', () {
    late P2pDevice a, b;

    setUp(() async {
      a = await P2pDevice.open('a');
      b = await P2pDevice.open('b');
      addTearDown(a.close);
      addTearDown(b.close);
      await _create(a.db);
      await settle([a, b]);
    });

    Future<void> expectAll(_State want) async {
      final c = await P2pDevice.open('c');
      addTearDown(c.close);
      await settle([a, b, c]);
      for (final d in [a, b, c]) {
        expect(await _state(d.db), want, reason: d.name);
      }
    }

    test('两端各补货，花费对得上', () async {
      await _buy(a.db, 200);
      await _buy(b.db, 300);
      await syncBoth(a, b);
      await expectAll(('茶包', 3, 600, 0));
    });

    test('两端各补货不记冲突，同时改名仍记', () async {
      await _buy(a.db, 200);
      await _buy(b.db, 300);
      await syncBoth(a, b);
      await settle([a, b]);
      expect(await a.conflicts(), isEmpty);
      expect(await b.conflicts(), isEmpty);
      await ItemRepository(a.db).renameItem(1, '红茶包');
      await ItemRepository(b.db).renameItem(1, '绿茶包');
      await syncBoth(a, b);
      expect([...await a.conflicts(), ...await b.conflicts()], isNotEmpty);
    });

    test('一端撤销买入、一端随后补货：后加入的设备也收到删掉的流水', () async {
      await _buy(a.db, 200);
      await settle([a, b]);
      final same = (await b.db.select(b.db.itemLogs).get()).singleWhere((l) => l.amount == 200);
      await _undoBuy(b.db, same.id);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await _buy(a.db, 50);
      await syncBoth(a, b);
      await expectAll(('茶包', 2, 150, 0));
    });
  });
}
