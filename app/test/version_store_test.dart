import 'dart:convert';
import 'dart:io';

import 'package:chengtuan_ledger/data/database/app_database.dart' hide RowVersion;
import 'package:chengtuan_ledger/data/recurring/recurring_generator.dart';
import 'package:chengtuan_ledger/data/repositories/budget_repository.dart';
import 'package:chengtuan_ledger/data/repositories/item_repository.dart';
import 'package:chengtuan_ledger/sync/sync_models.dart';
import 'package:chengtuan_ledger/sync/versions/drift_version_store.dart';
import 'package:chengtuan_ledger/sync/versions/version_contracts.dart';
import 'package:chengtuan_ledger/sync/versions/version_merge.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'p2p_test_helpers.dart';

const _replicaX = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late P2pDevice a, b, c;

  setUp(() async {
    a = await P2pDevice.open('a');
    b = await P2pDevice.open('b');
    c = await P2pDevice.open('c');
  });
  tearDown(() async {
    for (final d in [a, b, c]) {
      await d.close();
    }
  });

  const cols = 'uuid, created_at, updated_at, ledger_id';
  Future<void> addBill(P2pDevice d, int minute, String uuid, {int amount = 100}) => d.at(
    minute,
    "INSERT INTO bills ($cols, type, amount, occurred_at) "
    "VALUES ('$uuid', 1000, 1000, 1, 'expense', $amount, 1000)",
  );
  Future<Object?> amount(P2pDevice d, String uuid) =>
      d.value("SELECT amount FROM bills WHERE uuid = '$uuid' AND deleted_at IS NULL");
  Future<void> expectSame(List<P2pDevice> devices) async {
    final first = await devices.first.snapshot();
    for (final d in devices.skip(1)) {
      expect(await d.snapshot(), first, reason: '${d.name} 和 ${devices.first.name} 不一致');
    }
  }

  group('触发器（5.2）', () {
    test('只在直连账本里记版本；服务器和本机账本不记', () async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      for (final mode in [null, 'local', 'server']) {
        if (mode != null) {
          await db.customStatement(
            "INSERT OR REPLACE INTO sync_meta (key, value) VALUES ('sync_mode', '$mode')",
          );
        }
        await db.customStatement(
          "INSERT INTO ledgers (uuid, created_at, updated_at, name) VALUES ('l-$mode', 1, 1, 'x')",
        );
        await db.customStatement("UPDATE ledgers SET name = 'y'");
        await db.customStatement('DELETE FROM ledgers');
      }
      expect(await db.select(db.rowVersions).get(), isEmpty);
      expect(await db.select(db.p2pClock).get(), isEmpty);
    });

    test('19 张表都有触发器：增、改、软删、撤销、硬删的删除计数和序号', () async {
      final triggers = await a.rows(
        "SELECT name FROM sqlite_master WHERE type = 'trigger' AND name LIKE 'trg_p2p_%'",
      );
      expect(triggers, hasLength(AppDatabase.syncTables.length * 3));

      Future<Map<String, dynamic>> version() async =>
          (await a.rows("SELECT * FROM row_versions WHERE row_uuid = 'x'")).single;
      await addBill(a, 1, 'x');
      var v = await version();
      final replica = await a.store.replicaId();
      expect(v['cl'], 0);
      expect(VersionedRecord.hlcPattern.hasMatch(v['hlc'] as String), isTrue);
      expect(jsonDecode(v['vv'] as String), {replica: v['seq']});
      for (final (statement, cl) in [
        ("UPDATE bills SET amount = 2 WHERE uuid = 'x'", 0),
        ("UPDATE bills SET deleted_at = 5 WHERE uuid = 'x'", 1),
        ("UPDATE bills SET amount = 3 WHERE uuid = 'x'", 1),
        ("UPDATE bills SET deleted_at = NULL WHERE uuid = 'x'", 2),
        ("DELETE FROM bills WHERE uuid = 'x'", 3),
      ]) {
        final before = v;
        await a.sql(statement);
        v = await version();
        expect(v['cl'], cl, reason: statement);
        expect(v['seq'], (before['seq'] as int) + 1);
        expect((v['hlc'] as String).compareTo(before['hlc'] as String), greaterThan(0));
      }
    });

    test('外层语句带 OR IGNORE / OR REPLACE 时照样记版本', () async {
      const values = "VALUES ('t', 1, 1, 1, '玩具')";
      await a.sql('INSERT OR IGNORE INTO item_types ($cols, name) $values');
      await a.sql('INSERT OR IGNORE INTO item_types ($cols, name) $values');
      expect(await a.value("SELECT seq FROM row_versions WHERE row_uuid = 't'"), 2);
      await a.sql('INSERT OR REPLACE INTO item_types ($cols, name) $values');
      expect(await a.value("SELECT seq FROM row_versions WHERE row_uuid = 't'"), 3);
      expect(await a.value('SELECT COUNT(*) FROM p2p_clock'), 1);
    });

    test('计数器用满时借 1 毫秒，时间戳仍然定长且递增', () async {
      await a.setClock(5);
      await a.sql('UPDATE p2p_clock SET counter = 999999');
      final last = formatHlc(
        await a.value('SELECT wall_ms FROM p2p_clock') as int,
        999999,
        await a.store.replicaId(),
      );
      await a.sql("INSERT INTO item_types ($cols, name) VALUES ('t', 1, 1, 1, 'x')");
      final hlc = await a.value("SELECT hlc FROM row_versions WHERE row_uuid = 't'") as String;
      expect(VersionedRecord.hlcPattern.hasMatch(hlc), isTrue);
      expect(hlc.compareTo(last), greaterThan(0));
    });
  });

  group('合并规则（5.3）', () {
    setUp(() async {
      await addBill(a, 1, 'x');
      await settle([a, b, c]);
      await expectSame([a, b, c]);
    });

    test('B 看到 A 的修改后再改：B 的生效，不算冲突', () async {
      await a.at(100, "UPDATE bills SET amount = 200 WHERE uuid = 'x'");
      await settle([a, b]);
      // B 的手机时间比 A 慢，也要赢：它看过 A 的修改。
      await b.sql("UPDATE bills SET amount = 300 WHERE uuid = 'x'");
      await settle([a, b, c]);
      for (final d in [a, b, c]) {
        expect(await amount(d, 'x'), 300);
        expect(await d.conflicts(), isEmpty);
      }
      await expectSame([a, b, c]);
    });

    test('两边同时改同一笔的不同字段：较晚的整行生效，另一版可找回', () async {
      await a.at(10, "UPDATE bills SET amount = 200 WHERE uuid = 'x'");
      await b.at(20, "UPDATE bills SET note = '晚的' WHERE uuid = 'x'");
      await syncBoth(a, b);
      await settle([a, b, c]);
      await expectSame([a, b, c]);
      expect(await amount(c, 'x'), 100);
      expect(await c.value("SELECT note FROM bills WHERE uuid = 'x'"), '晚的');
      final onB = (await b.conflicts()).single;
      expect(onB.lostDevice, 'a');
      expect((jsonDecode(onB.lostJson) as Map)['data']['amount'], 200);
      expect((jsonDecode(onB.keptJson) as Map)['data']['note'], '晚的');
      expect(onB.state, 'new');
    });

    test('冲突里输的是本机那一版时，来源记为本机', () async {
      await a.at(10, "UPDATE bills SET amount = 200 WHERE uuid = 'x'");
      await b.at(20, "UPDATE bills SET amount = 300 WHERE uuid = 'x'");
      await pull(a, b);
      expect((await a.conflicts()).single.lostDevice, '');
      expect(await amount(a, 'x'), 300);
    });

    test('一边删、一边不知情地改：删除生效，修改可找回', () async {
      await a.at(10, "UPDATE bills SET deleted_at = 5 WHERE uuid = 'x'");
      await b.at(20, "UPDATE bills SET amount = 999 WHERE uuid = 'x'");
      await syncBoth(a, b);
      await settle([a, b, c]);
      for (final d in [a, b, c]) {
        expect(await amount(d, 'x'), isNull);
      }
      final conflict = (await b.conflicts()).single;
      expect((jsonDecode(conflict.lostJson) as Map)['data']['amount'], 999);
      expect((jsonDecode(conflict.keptJson) as Map)['deleted_at'], isNotNull);
      await expectSame([a, b, c]);
    });

    test('删除后又撤销：撤销生效，不会被另一台再删一次', () async {
      await a.at(10, "UPDATE bills SET deleted_at = 5 WHERE uuid = 'x'");
      await settle([a, b]);
      await b.at(20, "UPDATE bills SET deleted_at = NULL WHERE uuid = 'x'");
      await settle([a, b, c]);
      for (final d in [a, b, c]) {
        expect(await amount(d, 'x'), 100);
        expect(await d.conflicts(), isEmpty);
      }
    });

    test('合并后和本机一样就不记新序号', () async {
      final seq = await b.store.currentSeq();
      final batch = await a.store.changesSince(0, upTo: await a.store.currentSeq());
      final report = await b.store.apply(batch.records, fromDevice: 'a');
      expect(report.applied, 0);
      expect(report.unchanged, batch.records.length);
      expect(await b.store.currentSeq(), seq);
    });

    test('sort 和 hit_count 不同不算冲突，仍按较晚的为准', () async {
      await a.sql("INSERT INTO ai_rules ($cols, rule_text) VALUES ('r', 1, 1, 1, '规则')");
      await a.sql("INSERT INTO item_types ($cols, name) VALUES ('t', 1, 1, 1, '玩具')");
      await a.sql(
        "INSERT INTO ai_memories ($cols, merchant_key) VALUES ('m', 1, 1, 1, '喜茶')",
      );
      await settle([a, b]);
      for (final (d, minute, n) in [(a, 10, 5), (b, 20, 6)]) {
        await d.at(minute, "UPDATE ai_rules SET hit_count = $n WHERE uuid = 'r'");
        await d.at(minute, "UPDATE ai_memories SET hit_count = $n WHERE uuid = 'm'");
        await d.at(minute, "UPDATE item_types SET sort = $n WHERE uuid = 't'");
      }
      await syncBoth(a, b);
      await settle([a, b]);
      expect(await a.conflicts(), isEmpty);
      expect(await b.conflicts(), isEmpty);
      expect(await a.value("SELECT hit_count FROM ai_rules WHERE uuid = 'r'"), 6);
      expect(await a.value("SELECT sort FROM item_types WHERE uuid = 't'"), 6);
    });

    test('decide 是纯函数：交换两边结果相同，和自己合并不变', () {
      VersionedRecord v(int cl, String hlc, Map<String, int> vv) => VersionedRecord(
        table: 'item_types',
        uuid: 'x',
        version: RowVersion(cl: cl, hlc: hlc, vv: vv),
        record: recordOf('item_types', 'x', {
          'ledger_uuid': 'l',
          'name': hlc,
          'sort': 0,
        }, deletedAt: cl.isOdd ? '2026-12-01T00:00:00.000Z' : null),
      );
      final x = v(0, 'b', {'a': 1}), y = v(1, 'a', {'b': 1});
      expect(decide(x, y).takeRemote, isTrue);
      expect(decide(y, x).takeRemote, isFalse);
      expect(decide(x, y).result.version.vv, {'a': 1, 'b': 1});
      expect(decide(x, y).conflict && decide(y, x).conflict, isTrue);
      expect(decide(x, x).changed, isFalse);
      expect(decide(x, x).conflict, isFalse);
    });
  });

  group('周期账单（5.2 origin、5.3）', () {
    setUp(() async {
      await a.sql(
        "INSERT INTO recurring_rules ($cols, frequency, start_date, type, amount) "
        "VALUES ('rule', 1, 1, 1, 'monthly', ${DateTime(2026, 11, 1).millisecondsSinceEpoch ~/ 1000}, "
        "'expense', 3500)",
      );
      await settle([a, b, c]);
    });
    final due = DateTime(2026, 11, 2);

    test('A 生成后改过，B 晚几天自动生成同一期：只有一笔，人工改过的优先', () async {
      await RecurringGenerator(a.db).generateDue(now: due);
      await a.sql('UPDATE bills SET amount = 4000');
      final generated = await RecurringGenerator(b.db).generateDue(now: DateTime(2026, 11, 20));
      expect(generated.generatedCount, 1);
      await syncBoth(a, b);
      await settle([a, b, c]);
      for (final d in [a, b, c]) {
        expect(await d.rows('SELECT amount FROM bills WHERE deleted_at IS NULL'), [
          {'amount': 4000},
        ]);
        expect(await d.value('SELECT COUNT(*) FROM sync_meta WHERE key = \'stamp_origin\''), 0);
      }
      await expectSame([a, b, c]);
    });

    test('两边都自动生成、都没改：只有一笔，也不报冲突', () async {
      await RecurringGenerator(a.db).generateDue(now: due);
      await RecurringGenerator(b.db).generateDue(now: DateTime(2026, 11, 20));
      await syncBoth(a, b);
      await settle([a, b, c]);
      expect(await a.value('SELECT COUNT(*) FROM bills'), 1);
      expect(await a.conflicts(), isEmpty);
      expect(await b.conflicts(), isEmpty);
      await expectSame([a, b, c]);
    });

    test('A 删了某期（软删或彻底删），B 后来才生成：保持删除', () async {
      for (final statement in ['UPDATE bills SET deleted_at = 5', 'DELETE FROM bills']) {
        await RecurringGenerator(a.db).generateDue(now: due);
        await a.sql(statement);
        await RecurringGenerator(b.db).generateDue(now: due);
        await syncBoth(a, b);
        await settle([a, b, c]);
        for (final d in [a, b, c]) {
          expect(await d.value('SELECT COUNT(*) FROM bills WHERE deleted_at IS NULL'), 0);
        }
      }
    });

    test('只收到删除记录、没有内容时，自动生成也不会把它带回来', () async {
      await RecurringGenerator(a.db).generateDue(now: due);
      await a.sql('DELETE FROM bills');
      await pull(b, a);
      expect(await b.value('SELECT COUNT(*) FROM bills'), 0);
      expect((await RecurringGenerator(b.db).generateDue(now: due)).generatedCount, 0);
    });

    test('默认物品类型在另一台改过名：自动补齐不会盖掉', () async {
      await seedDefaultItemTypes(a.db);
      final uuid = itemTypeUuidForName('衣服');
      await a.sql("UPDATE item_types SET name = '服装' WHERE uuid = '$uuid'");
      await seedDefaultItemTypes(b.db);
      await syncBoth(b, a);
      await settle([a, b]);
      expect(await b.value("SELECT name FROM item_types WHERE uuid = '$uuid'"), '服装');
      expect(await b.conflicts(), isEmpty);
    });
  });

  group('特殊处理（5.4）', () {
    test('分类删了、账单还引用它：新设备能收到完整内容', () async {
      await a.sql("INSERT INTO categories ($cols, name) VALUES ('cat', 1, 1, 1, '奶茶')");
      await addBill(a, 1, 'x');
      await a.sql('UPDATE bills SET category_id = (SELECT id FROM categories)');
      await a.sql('UPDATE categories SET deleted_at = 5');
      await pull(b, a);
      expect(await b.value('SELECT name FROM categories WHERE deleted_at IS NOT NULL'), '奶茶');
      expect(
        await b.value('SELECT c.uuid FROM bills b JOIN categories c ON c.id = b.category_id'),
        'cat',
      );
      expect(await b.value('SELECT COUNT(*) FROM p2p_deferred'), 0);
    });

    test('只有墓碑：只记版本，旧设备带着原来的内容也带不回来', () async {
      await addBill(a, 1, 'x');
      await pull(c, a); // C 有旧内容
      await a.sql("DELETE FROM bills WHERE uuid = 'x'");
      await pull(b, a);
      expect(await b.value('SELECT COUNT(*) FROM bills'), 0);
      expect(await b.value("SELECT cl FROM row_versions WHERE row_uuid = 'x'"), 1);
      await pull(b, c);
      expect(await amount(b, 'x'), isNull);
      await settle([a, b, c]);
      for (final d in [a, b, c]) {
        expect(await amount(d, 'x'), isNull);
      }
      await expectSame([a, b, c]);
    });

    test('父记录还没到：先暂存，不挡住其他数据，父记录到了自动补上', () async {
      await a.sql("INSERT INTO categories ($cols, name) VALUES ('cat', 1, 1, 1, '奶茶')");
      await addBill(a, 1, 'x');
      await a.sql("UPDATE bills SET category_id = (SELECT id FROM categories)");
      await a.sql(
        "INSERT INTO refunds (uuid, created_at, updated_at, bill_id, amount, occurred_at) "
        "VALUES ('ref', 1, 1, 1, 5, 1)",
      );
      await addBill(a, 2, 'y');
      // 分类后来又改过，序号排到了账单后面。
      await a.sql("UPDATE categories SET name = '茶'");
      final reports = await pull(b, a, limit: 4, stopAfter: 1, reconcile: false);
      expect(reports.single.deferred, 2);
      expect(await b.value('SELECT COUNT(*) FROM p2p_deferred'), 2);
      expect(await amount(b, 'y'), 100);
      expect(await amount(b, 'x'), isNull);
      await pull(b, a);
      expect(await amount(b, 'x'), 100);
      expect(await b.value('SELECT COUNT(*) FROM p2p_deferred'), 0);
      await settle([a, b]);
      await expectSame([a, b]);
    });

    test('账户、成员、周期规则没到时同样等，不会静默丢掉关联', () async {
      final data = <String, dynamic>{
        'ledger_uuid': testLedger,
        'type': 'expense',
        'amount': 1,
        'category_uuid': null,
        'account': '微信',
        'account_uuid': 'acc-missing',
        'occurred_at': '2026-12-01T00:00:00.000Z',
        'note': '',
        'merchant': '',
        'title': '',
        'member_uuid': null,
        'reimburse_status': 'none',
        'reimbursed_amount': 0,
        'reimbursed_at': null,
        'reimburse_note': '',
        'recurring_rule_uuid': null,
        'recurring_occurrence': null,
        'original_amount': 0,
        'discount_amount': 0,
      };
      final report = await a.store.apply([
        VersionedRecord(
          table: 'bills',
          uuid: 'x',
          version: RowVersion(cl: 0, hlc: formatHlc(5, 0, _replicaX), vv: const {_replicaX: 1}),
          record: recordOf('bills', 'x', data),
        ),
      ], fromDevice: 'x');
      expect(report.deferred, 1);
      expect(await a.value('SELECT COUNT(*) FROM bills'), 0);
    });

    test('两台离线各建了同一分类的预算：留编号小的，另一条删除并可找回', () async {
      await a.at(10, "INSERT INTO budgets ($cols, amount) VALUES ('budget-2', 1, 1, 1, 222)");
      await b.at(20, "INSERT INTO budgets ($cols, amount) VALUES ('budget-1', 1, 1, 1, 111)");
      await addBill(b, 21, 'x');
      final reports = await pull(a, b, reconcile: false);
      // 撞上时不让整批失败。
      expect(await amount(a, 'x'), 100);
      expect(reports.single.deferred, 1);
      await a.store.reconcileDerived();
      await pull(b, a);
      await settle([a, b, c]);
      for (final d in [a, b, c]) {
        expect(await d.rows('SELECT uuid FROM budgets WHERE deleted_at IS NULL'), [
          {'uuid': 'budget-1'},
        ]);
      }
      final conflict = (await a.conflicts()).single;
      expect(conflict.rowUuid, 'budget-2');
      expect((jsonDecode(conflict.lostJson) as Map)['data']['amount'], 222);
      await expectSame([a, b, c]);
    });

    test('对方先改走旧预算再建新的，只是到得晚：两条都留，不误删', () async {
      await a.sql("INSERT INTO categories ($cols, name) VALUES ('cat', 1, 1, 1, '奶茶')");
      final repo = BudgetRepository(a.db);
      final old = await repo.createBudget(
        ledgerId: 1,
        period: BudgetPeriod.monthly,
        amountCents: 100,
      );
      await settle([a, b]);
      await repo.updateBudget(id: old, categoryId: 1, period: BudgetPeriod.monthly, amountCents: 100);
      await repo.createBudget(ledgerId: 1, period: BudgetPeriod.monthly, amountCents: 200);
      await repo.updateBudget(id: old, categoryId: 1, period: BudgetPeriod.monthly, amountCents: 300);
      await pull(b, a, limit: 1);
      expect(await b.value('SELECT COUNT(*) FROM budgets WHERE deleted_at IS NULL'), 2);
      expect(await b.conflicts(), isEmpty);
      await settle([a, b]);
      await expectSame([a, b]);
    });

    test('两人同时「用掉一个」：库存和次数按日志重算，不报冲突', () async {
      final items = ItemRepository(a.db);
      final id = await items.createItem(
        ledgerId: 1,
        name: '纸尿裤',
        quantity: 10,
        purchasedAt: DateTime(2026, 12, 1),
      );
      await settle([a, b, c]);
      await items.addUse(itemId: id, occurredAt: DateTime(2026, 12, 2));
      await ItemRepository(b.db).addUse(itemId: 1, quantity: 2, occurredAt: DateTime(2026, 12, 2));
      await syncBoth(a, b);
      await settle([a, b, c]);
      for (final d in [a, b, c]) {
        expect(await d.rows('SELECT quantity, used_count FROM items'), [
          {'quantity': 7, 'used_count': 3},
        ]);
        expect(await d.conflicts(), isEmpty);
      }
      await expectSame([a, b, c]);
    });

    test('库存重算不盖掉别人同时改的名字；没有创建日志的物品不动', () async {
      final items = ItemRepository(a.db);
      await items.createItem(ledgerId: 1, name: '旧名', quantity: 5, purchasedAt: DateTime(2026));
      await a.sql(
        "INSERT INTO items ($cols, name, quantity, purchased_at) VALUES ('old', 1, 1, 1, '老物品', 8, 1)",
      );
      await a.sql(
        "INSERT INTO item_logs (uuid, created_at, updated_at, item_id, kind, delta_quantity, occurred_at) "
        "VALUES ('l', 1, 1, 2, 'use', -1, 1)",
      );
      await settle([a, b]);
      await b.sql("UPDATE items SET name = '新名' WHERE name = '旧名'");
      await items.addUse(itemId: 1, occurredAt: DateTime(2026));
      await syncBoth(a, b);
      await settle([a, b]);
      await expectSame([a, b]);
      expect(await a.value("SELECT quantity FROM items WHERE id = 1"), 4);
      expect(await a.value("SELECT quantity FROM items WHERE uuid = 'old'"), 8);
      final names = {(await a.value('SELECT name FROM items WHERE id = 1'))};
      final conflicts = [...await a.conflicts(), ...await b.conflicts()];
      // 改名要么生效，要么能找回。
      expect(
        names.contains('新名') ||
            conflicts.any((r) => (jsonDecode(r.lostJson) as Map)['data']['name'] == '新名'),
        isTrue,
      );
    });
  });

  test('两人互相把分类移到对方下面：各设备断开同一处，不报冲突，第三台也一致', () async {
    final a = await P2pDevice.open('a');
    final b = await P2pDevice.open('b');
    final c = await P2pDevice.open('c');
    addTearDown(a.close);
    addTearDown(b.close);
    addTearDown(c.close);
    for (final table in ['categories', 'tags']) {
      for (final u in ['x', 'y']) {
        await a.sql(
          "INSERT INTO $table (uuid, created_at, updated_at, ledger_id, name) VALUES ('$table-$u', 1, 1, 1, '$u')",
        );
      }
    }
    await syncBoth(a, b);
    for (final table in ['categories', 'tags']) {
      String move(String child, String parent) =>
          "UPDATE $table SET parent_id = (SELECT id FROM $table WHERE uuid = '$table-$parent') WHERE uuid = '$table-$child'";
      await a.at(1, move('x', 'y'));
      await b.at(2, move('y', 'x'));
    }
    await settle([a, b, c]);
    for (final d in [a, b, c]) {
      for (final table in ['categories', 'tags']) {
        expect(await d.value("SELECT parent_id FROM $table WHERE uuid = '$table-x'"), isNull);
        expect(await d.value("SELECT parent_id FROM $table WHERE uuid = '$table-y'"), isNotNull);
      }
      expect(await d.conflicts(), isEmpty);
      expect(await d.snapshot(), await a.snapshot());
    }
  });

  group('增量、游标与接力', () {
    test('分批取：每批不超过上限，断在中间从游标继续，重复收内容不变', () async {
      for (var i = 0; i < 25; i++) {
        await addBill(a, i, 'bill-$i');
      }
      final replica = await a.store.replicaId();
      await pull(b, a, limit: 10, stopAfter: 1);
      final cursor = await b.store.cursorOf('a', replicaId: replica);
      expect(cursor!.receivedSeq, greaterThan(0));
      expect(await b.value('SELECT COUNT(*) FROM bills'), lessThan(25));
      await pull(b, a, limit: 10);
      expect(await b.value('SELECT COUNT(*) FROM bills'), 25);
      // 旧的一批又到了一次。进度该不该退由会话判断（对方可能恢复了旧备份），这里照写；
      // 退了也只是多收一遍，内容不变。
      final again = await a.store.changesSince(0, upTo: 5);
      await b.store.apply(
        again.records,
        fromDevice: 'a',
        advance: PeerCursor(deviceId: 'a', replicaId: replica, receivedSeq: again.toSeq),
      );
      expect(
        (await b.store.cursorOf('a', replicaId: replica))!.receivedSeq,
        again.toSeq,
      );
      await settle([a, b]);
      await expectSame([a, b]);
    });

    test('单批控制在 1 MiB 左右', () async {
      final note = 'x' * 400000;
      for (var i = 0; i < 6; i++) {
        await a.sql(
          "INSERT INTO bills ($cols, type, amount, occurred_at, note) "
          "VALUES ('big-$i', 1, 1, 1, 'expense', 1, 1, '$note')",
        );
      }
      final batch = await a.store.changesSince(0, upTo: await a.store.currentSeq());
      expect(batch.more, isTrue);
      expect(jsonEncode([for (final r in batch.records) r.toJson()]).length, lessThan(1100000));
      final reports = await pull(b, a);
      expect(reports.length, greaterThan(2));
      expect(await b.value('SELECT COUNT(*) FROM bills'), 6);
    });

    test('A→B→C 接力，A 和 C 不同时在线也能到', () async {
      await addBill(a, 1, 'x');
      await pull(b, a);
      await pull(c, b);
      expect(await amount(c, 'x'), 100);
      expect(await c.value("SELECT device_id FROM bills WHERE uuid = 'x'"), '');
      await expectSame([a, b, c]);
    });

    test('对方换了副本编号：从头对账，不重复', () async {
      await addBill(a, 1, 'x');
      await settle([a, b]);
      final old = await a.store.replicaId();
      await a.enterP2p();
      final fresh = await a.store.replicaId();
      expect(fresh, isNot(old));
      expect(await b.store.cursorOf('a', replicaId: fresh), isNull);
      await settle([a, b]);
      expect(await b.value('SELECT COUNT(*) FROM bills'), 1);
      expect(await b.conflicts(), isEmpty);
      await expectSame([a, b]);
    });

    test('从旧备份还原后序号倒退：自动换编号，之后的修改不会漏', () async {
      await addBill(a, 1, 'x');
      final backup = await a.value('SELECT seq FROM p2p_clock') as int;
      await a.at(2, "UPDATE bills SET amount = 200 WHERE uuid = 'x'");
      await settle([a, b]);
      // 还原到改动之前。
      final replica = await a.store.replicaId();
      await a.sql('UPDATE p2p_clock SET seq = $backup');
      await a.sql(
        "UPDATE row_versions SET vv = json_object('$replica', $backup), seq = $backup "
        "WHERE row_uuid = 'x'",
      );
      await a.sql("DELETE FROM p2p_cursors");
      await pull(a, b);
      expect(await a.store.replicaId(), isNot(replica));
      await addBill(a, 3, 'y');
      await settle([a, b]);
      expect(await amount(b, 'y'), 100);
      expect(await amount(a, 'x'), 200);
      await expectSame([a, b]);
    });

    test('待同步条数：以最落后的那台为准，对方自己写的不算', () async {
      await settle([a, b]);
      await addBill(a, 1, 'x');
      expect(await a.store.pendingFor(['b']), 1);
      expect(await a.store.pendingFor([]), 0);
      await addBill(b, 2, 'y');
      await syncBoth(a, b);
      expect(await a.store.pendingFor(['b']), 0);
      expect(await b.store.pendingFor(['a']), 0);
      expect(await a.store.pendingFor(['b', 'never-seen']), greaterThan(1));
    });

    test('确认进度不会超过本机序号，也不倒退', () async {
      await addBill(a, 1, 'x');
      await a.store.saveAcked('b', replicaId: _replicaX, seq: 1 << 40);
      await a.store.saveAcked('b', replicaId: _replicaX, seq: 0);
      expect(await a.value('SELECT acked_seq FROM p2p_cursors'), await a.store.currentSeq());
      await addBill(a, 2, 'y');
      expect(await a.store.pendingFor(['b']), 1);
    });
  });

  group('时钟', () {
    test('来自未来的修改整批拒收，什么都不写', () async {
      await addBill(a, 1, 'ok');
      await a.at(60 * 24 * 3, "UPDATE bills SET amount = 2");
      final batch = await a.store.changesSince(0, upTo: 1 << 30);
      final before = await b.snapshot();
      await expectLater(
        b.store.apply(batch.records, fromDevice: 'a'),
        throwsA(isA<ClockSkewException>()),
      );
      expect(await b.snapshot(), before);
    });

    test('时钟校准后，之前带着未来时间的修改重新盖时间，能正常同步', () async {
      await a.at(60 * 24 * 365, "INSERT INTO item_types ($cols, name) VALUES ('t', 1, 1, 1, 'x')");
      await settle([a, b]);
      expect(await b.value("SELECT name FROM item_types WHERE uuid = 't'"), 'x');
      await expectSame([a, b]);
      final wall = await a.value('SELECT wall_ms FROM p2p_clock') as int;
      expect(wall - DateTime.now().millisecondsSinceEpoch, lessThan(48 * 3600 * 1000));
    });
  });

  group('对端数据不可信', () {
    VersionedRecord type({
      String table = 'item_types',
      String uuid = 't',
      String? hlc,
      int cl = 0,
      Map<String, int> vv = const {_replicaX: 1},
      Map<String, dynamic> data = const {},
      String? deletedAt,
    }) => VersionedRecord(
      table: table,
      uuid: uuid,
      version: RowVersion(cl: cl, hlc: hlc ?? formatHlc(5, 0, _replicaX), vv: vv),
      record: recordOf(table, uuid, {
        'ledger_uuid': testLedger,
        'name': 'x',
        'sort': 0,
        ...data,
      }, deletedAt: deletedAt),
    );
    const iso = '2026-12-01T00:00:00.000Z';
    Map<String, dynamic> attachment(String sha) => {
      'owner_type': 'bill',
      'owner_uuid': 'x',
      'sha256': sha,
      'width': null,
      'height': null,
      'sort_key': 1.0,
      'kind': 'bill',
    };

    final bad = <String, VersionedRecord>{
      '不认识的表': type(table: 'sync_meta'),
      '表名注入': type(table: 'bills; DROP TABLE bills'),
      '别的账本': type(data: {'ledger_uuid': 'other'}),
      '换掉账本': type(table: 'ledgers', uuid: 'other', data: {'currency': 'CNY'}),
      '删掉账本': type(
        table: 'ledgers',
        uuid: testLedger,
        cl: 1,
        deletedAt: iso,
        data: {'currency': 'CNY'},
      ),
      '类型不对': type(data: {'sort': '1'}),
      '缺字段': type(data: {'name': null}),
      '数字过大': type(data: {'sort': 1 << 60}),
      '删除状态和版本对不上': type(cl: 1),
      '时间戳格式': type(hlc: '1-1-$_replicaX'),
      '副本编号带引号': type(vv: const {'a"b': 1, _replicaX: 1}),
      '作者不在版本里': type(vv: const {'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb': 1}),
      '图片路径穿越': type(table: 'attachments', data: attachment('../../databases/x')),
      '图标路径穿越': type(
        table: 'categories',
        data: {
          'parent_uuid': null,
          'kind': 'expense',
          'icon_type': 'custom',
          'icon_ref': '../../x',
          'color_slot': 0,
          'hidden': false,
        },
      ),
      '自己是自己的上级': type(
        table: 'tags',
        data: {'parent_uuid': 't', 'emoji': '', 'color': '', 'color_slot': 0},
      ),
    };
    for (final MapEntry(:key, :value) in bad.entries) {
      test('$key：整批拒收', () async {
        final before = await a.snapshot();
        await expectLater(
          a.store.apply([type(uuid: 'good'), value], fromDevice: 'x'),
          throwsFormatException,
        );
        expect(await a.snapshot(), before);
        expect(await a.value('SELECT COUNT(*) FROM p2p_cursors'), 0);
      });
    }

    test('多余字段丢掉；进度必须属于发送方', () async {
      final report = await a.store.apply([
        type(data: {'evil': 1}),
      ], fromDevice: 'x');
      expect(report.applied, 1);
      await expectLater(
        a.store.apply(
          const [],
          fromDevice: 'x',
          advance: const PeerCursor(deviceId: 'y', replicaId: _replicaX, receivedSeq: 1),
        ),
        throwsFormatException,
      );
    });

    test('不是直连账本时拒绝写入', () async {
      await a.engine.metaSet('sync_mode', 'server');
      await expectLater(a.store.apply([type()], fromDevice: 'x'), throwsStateError);
      await a.engine.metaSet('sync_mode', 'p2p');
      await expectLater(a.engine.clearLocalBusinessData(), throwsStateError);
    });
  });

  test('事务中途失败：数据、版本、游标、暂存、冲突都不变，再收一次成功', () async {
    final dir = await Directory.systemTemp.createTemp('version_store_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/d.sqlite');
    var d = await P2pDevice.open('d', executor: NativeDatabase(file));
    await addBill(a, 1, 'x');
    await pull(d, a);
    await a.at(10, "UPDATE bills SET amount = 200 WHERE uuid = 'x'");
    await d.at(20, "UPDATE bills SET amount = 300 WHERE uuid = 'x'");
    for (var i = 0; i < 20; i++) {
      await addBill(a, 30, 'new-$i');
    }
    Future<String> state() async => jsonEncode([
      for (final t in [
        'bills',
        'row_versions',
        'p2p_clock',
        'p2p_cursors',
        'p2p_deferred',
        'conflict_history',
        'sync_meta',
      ])
        await d.rows('SELECT * FROM $t ORDER BY 1, 2'),
    ]);
    final before = await state();
    // 写到一半时让数据库报错。
    await d.sql(
      "CREATE TRIGGER boom BEFORE INSERT ON bills WHEN NEW.uuid = 'new-15' "
      "BEGIN SELECT RAISE(ABORT, 'boom'); END",
    );
    await expectLater(pull(d, a), throwsA(isA<SqliteException>()));
    expect(await state(), before);

    // 重新打开后继续。
    await d.close();
    d = P2pDevice('d', AppDatabase(NativeDatabase(file), deviceId: 'dev-d'));
    expect(await state(), before);
    await d.sql('DROP TRIGGER boom');
    await pull(d, a);
    expect(await d.value('SELECT COUNT(*) FROM bills'), 21);
    expect(await d.conflicts(), hasLength(1));
    await settle([a, d]);
    await expectSame([a, d]);
    // 本地修改照常有版本。
    final seq = await d.store.currentSeq();
    await d.sql("UPDATE bills SET amount = 1 WHERE uuid = 'x'");
    expect(await d.store.currentSeq(), seq + 1);
    await d.close();
  });

  test('进入直连的基线：软删除和墓碑都算已删除，两台各自建基线后对账不报冲突', () async {
    Future<P2pDevice> legacy(String name) async {
      final db = AppDatabase(NativeDatabase.memory(), deviceId: 'dev-$name');
      final d = P2pDevice(name, db);
      await d.sql(
        "INSERT INTO ledgers (uuid, created_at, updated_at, name) VALUES ('$testLedger', 1, 1, '家')",
      );
      for (final (uuid, deleted) in [('x', 'NULL'), ('gone', '5'), ('hard', 'NULL')]) {
        await d.sql(
          "INSERT INTO bills ($cols, rev, type, amount, occurred_at, deleted_at) "
          "VALUES ('$uuid', 1700000000, 1700000000, 1, 3, 'expense', 1, 1, $deleted)",
        );
      }
      await d.sql("DELETE FROM bills WHERE uuid = 'hard'");
      await d.enterP2p();
      return d;
    }

    final d = await legacy('d'), e = await legacy('e');
    addTearDown(d.close);
    addTearDown(e.close);
    expect(await d.rows("SELECT row_uuid, cl FROM row_versions WHERE table_name = 'bills' ORDER BY 1"), [
      {'row_uuid': 'gone', 'cl': 1},
      {'row_uuid': 'hard', 'cl': 1},
      {'row_uuid': 'x', 'cl': 0},
    ]);
    expect(
      await d.value("SELECT hlc FROM row_versions WHERE row_uuid = 'x'"),
      formatHlc(1700000000000, 3, DriftVersionStore.baselineReplica),
    );
    // 内容一样的两份，对账时一条都不用改。
    final seq = await e.store.currentSeq();
    await pull(e, d);
    expect(await e.store.currentSeq(), seq);
    await d.sql("UPDATE bills SET amount = 9 WHERE uuid = 'x'");
    await settle([d, e]);
    expect(await e.value("SELECT amount FROM bills WHERE uuid = 'x'"), 9);
    expect(await e.conflicts(), isEmpty);
    await expectSame([d, e]);
  });

  test('SyncRecord 里的 device_id 是该行自己的，不是本机的', () async {
    await a.sql(
      "INSERT INTO item_types ($cols, name, device_id) VALUES ('t', 1, 1, 1, 'x', 'origin-phone')",
    );
    await pull(b, a);
    final batch = await b.store.changesSince(0, upTo: 1 << 30);
    final SyncRecord record = batch.records.firstWhere((r) => r.uuid == 't').record!;
    expect(record.deviceId, 'origin-phone');
  });
}
