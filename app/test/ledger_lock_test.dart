import 'dart:io';

import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/ledger_lock.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/database/write_marks.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_manager.dart';
import 'package:chengtuan_ledger/data/recurring/recurring_generator.dart';
import 'package:chengtuan_ledger/data/repositories/attachment_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/category_repository.dart';
import 'package:chengtuan_ledger/sync/sync_backend.dart';
import 'package:chengtuan_ledger/sync/sync_engine.dart';
import 'package:chengtuan_ledger/sync/sync_models.dart';
import 'package:drift/drift.dart' hide isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'ledger_test_storage.dart';

void main() {
  late Directory tmp;
  late SharedPreferences prefs;
  DriftLedgerManager? manager;

  Future<DriftLedgerManager> boot({bool background = false}) async => manager = await bootstrapLedgers(
    prefs: prefs,
    storage: background ? _BackgroundStorage(tmp) : TestStorage(tmp),
    backendFactory: (_, _) => LocalBackend(),
  );

  Future<void> shut() async {
    await manager?.close();
    manager = null;
  }

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('ledger_lock_');
    SharedPreferences.setMockInitialValues({'device.id': 'dev-1'});
    prefs = await SharedPreferences.getInstance();
  });
  tearDown(() async {
    await shut();
    await tmp.delete(recursive: true);
  });

  Future<int> bill(AppDatabase db, {String merchant = '早餐'}) => BillRepository(db).createBill(
    ledgerId: 1,
    type: BillType.expense,
    amountCents: 1200,
    occurredAt: DateTime(2026, 12, 1),
    merchant: merchant,
  );

  Future<int> count(AppDatabase db, String table) async =>
      (await db.customSelect('SELECT COUNT(*) AS c FROM $table').getSingle()).read<int>('c');

  Future<List<int>> counts(AppDatabase db) async => [
    for (final t in AppDatabase.syncTables) await count(db, t),
  ];

  for (final (state, text) in [
    (LedgerState.converting, '转化还没完成'),
    (LedgerState.joining, '还没传完'),
    (LedgerState.archived, '只能查看'),
  ]) {
    test('${state.name}：账单、分类、附件、周期账单都写不进，重启后仍然如此，恢复后可写', () async {
      final m = await boot();
      var db = m.active.db;
      final billId = await bill(db);
      final category = (await CategoryRepository(db).getCategories()).first;
      await db.into(db.recurringRules).insert(
        RecurringRulesCompanion.insert(
          uuid: 'rule-1',
          ledgerId: 1,
          frequency: RecurringFrequency.daily,
          startDate: DateTime.now().subtract(const Duration(days: 3)),
          type: BillType.expense,
          amount: 100,
          createdAt: DateTime(2026, 12, 1),
          updatedAt: DateTime(2026, 12, 1),
        ),
      );
      await m.setState('main', state);
      final before = await counts(db);

      Future<void> check(AppDatabase db) async {
        final denied = throwsA(
          isA<LedgerReadOnlyException>().having((e) => '$e', 'message', contains(text)),
        );
        await expectLater(bill(db), denied);
        await expectLater(BillRepository(db).softDeleteBill(billId), denied);
        await expectLater(
          (db.update(db.categories)..where((c) => c.id.equals(category.id))).write(
            const CategoriesCompanion(name: Value('改名')),
          ),
          denied,
        );
        await expectLater((db.delete(db.categories)).go(), denied);
        await expectLater(
          AttachmentRepository(db).addAttachments(
            ownerType: AttachmentOwnerType.bill,
            ownerId: billId,
            items: [const NewAttachment(sha256: 'a', originalPath: 'o', thumbPath: 't')],
          ),
          denied,
        );
        await expectLater(
          db.batch((b) => b.deleteWhere(db.bills, (t) => const Constant(true))),
          denied,
        );
        await expectLater(
          db.customStatement(
            "INSERT OR IGNORE INTO tags (uuid, created_at, updated_at, ledger_id, name) VALUES ('t', 1, 1, 1, 'x')",
          ),
          denied,
        );
        await expectLater(RecurringGenerator(db).generateDue(), denied);
        expect(await counts(db), before);
      }

      await check(db);
      await shut();
      final again = await boot();
      db = again.active.db;
      expect(again.ledgers.single.state, state);
      await check(db);

      await again.setState('main', LedgerState.ready);
      await bill(db, merchant: '恢复');
      expect(await RecurringGenerator(db).generateDue(), isNotNull);
      expect(await count(db, 'bills'), greaterThan(before[AppDatabase.syncTables.indexOf('bills')] + 1));
    });
  }

  test('19 张表的增、改、删都拦住；没锁过的账本里没有任何触发器', () async {
    final m = await boot();
    final db = m.active.db;
    Future<int> locks() async => (await db
        .customSelect("SELECT COUNT(*) AS c FROM sqlite_temp_master WHERE type = 'trigger'")
        .getSingle()).read<int>('c');
    expect(await locks(), 0);
    await m.setState('main', LedgerState.converting);
    expect(await locks(), 19 * 3);
    await m.setState('main', LedgerState.ready);
    expect(await locks(), 0);
    expect(
      await db
          .customSelect("SELECT 1 FROM sqlite_master WHERE name LIKE 'lock_%'")
          .get(),
      isEmpty,
      reason: '不写进数据库文件',
    );
  });

  test('只读时照样能收远端数据；归档的账本能改名并进同步队列', () async {
    final m = await boot();
    final db = m.active.db;
    await m.setState('main', LedgerState.converting);
    final engine = SyncEngine(db: db, mediaStore: m.active.mediaStore);
    final left = await engine.applyRemoteRecords([
      const SyncRecord(
        table: 'bills',
        uuid: 'remote-1',
        rev: 1,
        updatedAt: '2026-12-01T00:00:00.000Z',
        deviceId: 'other',
        data: {'type': 'expense', 'amount': 5, 'occurred_at': '2026-12-01T00:00:00.000Z'},
      ),
    ]);
    expect(left, isEmpty);
    expect(await count(db, 'bills'), 1);
    await expectLater(m.rename('main', '新名字'), throwsA(isA<LedgerReadOnlyException>()));

    await m.setState('main', LedgerState.archived);
    await db.customStatement('DELETE FROM sync_outbox');
    await m.rename('main', '旧账本');
    expect(m.ledgers.single.name, '旧账本');
    expect(await count(db, 'sync_outbox'), 1);
    await expectLater(bill(db), throwsA(isA<LedgerReadOnlyException>()), reason: '改完名仍是只读');
    await db.applyingRemote(() async {});
  });

  test('数据库在后台 isolate 时，报错同样看得懂', () async {
    final m = await boot(background: true);
    await m.setState('main', LedgerState.archived);
    await expectLater(
      bill(m.active.db),
      throwsA(isA<LedgerReadOnlyException>().having((e) => '$e', 'message', '这本账只能查看，不能修改。')),
    );
  });
}

/// 和正式运行一样把数据库放在后台 isolate。
class _BackgroundStorage extends TestStorage {
  _BackgroundStorage(super.root);

  @override
  QueryExecutor openDatabase(String name) {
    docs.createSync(recursive: true);
    return NativeDatabase.createInBackground(File(p.join(docs.path, '$name.sqlite')));
  }
}
