import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:chengtuan_ledger/data/backup/ledger_backup.dart';
import 'package:chengtuan_ledger/features/period/period_store.dart';
import 'package:chengtuan_ledger/data/backup/ledger_migration.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/sync/sync_backend.dart';
import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'ledger_ui_fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('迁移包：一个文件装下所有账本的完整备份和部分设置', () async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    final tmp = await Directory.systemTemp.createTemp(
      'chengtuan_migration_test_',
    );
    addTearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });
    final manager = FakeLedgerManager([
      testLedger('a', '家庭账'),
      testLedger('b', '旅行账', state: LedgerState.archived),
    ]);
    Future<LedgerRuntime> add(String id, String name, int amount) async {
      final db = AppDatabase(
        NativeDatabase.memory(),
        deviceId: 'device-$id',
        localId: id,
      );
      addTearDown(db.close);
      await seedIfNeeded(db, now: DateTime(2026, 12, 1));
      final ledger = (await db.select(db.ledgers).get()).first;
      await (db.update(db.ledgers)..where((l) => l.id.equals(ledger.id))).write(
        LedgersCompanion(name: Value(name)),
      );
      final categories = await db.select(db.categories).get();
      final category = categories.firstWhere(
        (c) => c.kind == CategoryKind.expense,
      );
      final accounts = await db.select(db.accounts).get();
      final account = accounts.first;
      await BillRepository(db).createBill(
        ledgerId: ledger.id,
        type: BillType.expense,
        amountCents: amount,
        categoryId: category.id,
        accountId: account.id,
        account: account.name,
        occurredAt: DateTime(2026, 12, 18),
        note: '$name 的账单',
      );
      final store = MediaStore(Directory(p.join(tmp.path, 'media-$id')));
      await store.ensureDirectories();
      return manager.runtimes[id] = LedgerRuntime(
        localId: id,
        db: db,
        mediaStore: store,
        backendFactory: (_) => LocalBackend(),
      );
    }

    await add('a', '家庭账', 2350);
    await add('b', '旅行账', 8800);
    // 打包会用到账本库名，登记表里的名字还没刷新也不影响。
    expect(manager.ledgers.length, 2);

    SharedPreferences.setMockInitialValues({
      'appearance.themeId': 'mint',
      'ai_channel_v1': '{"model":"x"}',
      'device.id': 'keep-private',
      PeriodStore.prefsKey: '{"periods":[["2026-12-01","2026-12-05"]]}',
      'server_account_token': 'secret-token',
      'app_news_checked_at_v1': 123,
    });
    final prefs = await SharedPreferences.getInstance();
    final target = File(p.join(tmp.path, 'migration.zip'));
    final progress = <String>[];
    final exported =
        await LedgerMigrationService(
          manager: manager,
          prefs: prefs,
          sourcePackage: 'cn.rexding.tuantuan',
          sourceVersion: '0.6.4',
        ).exportTo(
          target,
          onProgress: (ledgerDone, ledgerTotal, name, imageDone, imageTotal) {
            if (progress.isEmpty || progress.last != name) progress.add(name);
          },
        );
    expect(exported.ledgerCount, 2);
    expect(exported.recordCount, greaterThan(0));
    expect(exported.imageCount, 0);
    expect(progress, ['家庭账', '旅行账']);
    expect(exported.bytes, await target.length());

    final archive = ZipDecoder().decodeBytes(await target.readAsBytes());
    expect(archive.files.map((f) => f.name).toSet(), {
      'manifest.json',
      'prefs.json',
      'ledgers/0.zip',
      'ledgers/1.zip',
    });
    final manifest = jsonDecode(
      utf8.decode(archive.findFile('manifest.json')!.readBytes()!),
    ) as Map<String, dynamic>;
    expect(manifest['format'], LedgerMigrationService.format);
    expect(manifest['version'], 1);
    expect(manifest['source_package'], 'cn.rexding.tuantuan');
    expect((manifest['ledgers'] as List).map((e) => (e as Map)['name']), [
      '家庭账',
      '旅行账',
    ]);
    final prefsOut = jsonDecode(
      utf8.decode(archive.findFile('prefs.json')!.readBytes()!),
    ) as Map;
    expect(prefsOut['appearance.themeId'], 'mint');
    expect(prefsOut['ai_channel_v1'], '{"model":"x"}');
    expect(prefsOut.containsKey('device.id'), isFalse);
    // 生理期记录只留在这部手机上，迁移文件能存出去带走，不能带上它。
    expect(PeriodStore.prefsKey, 'period_log_v1');
    expect(prefsOut.containsKey(PeriodStore.prefsKey), isFalse);
    expect(prefsOut.containsKey('server_account_token'), isFalse);
    expect(prefsOut.keys.where((k) => '$k'.startsWith('app_news_')), isEmpty);

    // 每本账的内层备份就是现有的完整备份格式，可以各自恢复成新账本。
    for (var i = 0; i < 2; i++) {
      final inner = File(p.join(tmp.path, 'inner-$i.zip'));
      await inner.writeAsBytes(
        archive.findFile('ledgers/$i.zip')!.readBytes()!,
      );
      final targetDb = AppDatabase(NativeDatabase.memory(), deviceId: 'new');
      addTearDown(targetDb.close);
      await seedIfNeeded(targetDb, now: DateTime(2026, 12, 1));
      final targetStore = MediaStore(Directory(p.join(tmp.path, 'new-$i')));
      await targetStore.ensureDirectories();
      final result =
          await LedgerBackupService(
            db: targetDb,
            mediaStore: targetStore,
          ).importFile(
            inner,
            asNew: RestoreAsNew(ledgerUuid: 'restored-$i', name: '恢复的账本'),
          );
      expect(result.recordCount, greaterThan(0));
      final bills = await targetDb.select(targetDb.bills).get();
      expect(bills.single.amount, i == 0 ? 2350 : 8800);
    }
  });
}
