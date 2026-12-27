import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:chengtuan_ledger/data/backup/backup_time.dart';
import 'package:chengtuan_ledger/data/backup/ledger_backup.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_providers.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/features/settings/backup_settings_page.dart';
import 'package:chengtuan_ledger/sync/convert/auto_backup.dart';
import 'package:chengtuan_ledger/sync/sync_backend.dart';
import 'package:chengtuan_ledger/sync/sync_engine.dart';
import 'package:material_ui/material_ui.dart';

import 'convert_test_helpers.dart';
import 'ledger_ui_fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late AppDatabase source;
  late MediaStore sourceStore;
  late File backup;
  late String sourceUuid;
  late AppDatabase target;
  late MediaStore targetStore;

  Future<void> prepare() async {
    tmp = await Directory.systemTemp.createTemp('chengtuan_restore_new_');
    sourceStore = MediaStore(Directory(p.join(tmp.path, 'a')));
    await sourceStore.ensureDirectories();
    source = AppDatabase(NativeDatabase.memory(), deviceId: 'a');
    await seedIfNeeded(source, now: DateTime(2026, 12, 1));
    final ledger = (await source.select(source.ledgers).get()).single;
    sourceUuid = ledger.uuid;
    await BillRepository(source).createBill(
      ledgerId: ledger.id,
      type: BillType.expense,
      amountCents: 2350,
      occurredAt: DateTime(2026, 12, 18),
      note: '多肉葡萄',
    );
    backup = File(p.join(tmp.path, 'b.zip'));
    await LedgerBackupService(db: source, mediaStore: sourceStore).exportTo(backup);
    // 新账本建好时是空的，图片目录也是自己的。
    targetStore = MediaStore(Directory(p.join(tmp.path, 'ledgers', 'new')));
    await targetStore.ensureDirectories();
    target = AppDatabase(NativeDatabase.memory(), deviceId: 'a');
  }

  Future<void> cleanUp() async {
    await source.close();
    await target.close();
    if (tmp.existsSync()) await tmp.delete(recursive: true);
  }

  test('恢复为新账本：换编号和名称，记录都在；原账本不变；旧版备份也行', () async {
    await prepare();
    addTearDown(cleanUp);
    expect(await LedgerBackupService.readLedgerName(backup), '我们的账本');
    final service = LedgerBackupService(db: target, mediaStore: targetStore);
    Future<void> check(File file) async {
      await service.importFile(file, asNew: const RestoreAsNew(ledgerUuid: 'new-uuid', name: '恢复的'));
      final ledger = (await target.select(target.ledgers).get()).single;
      expect((ledger.uuid, ledger.name), ('new-uuid', '恢复的'));
      final bill = (await target.select(target.bills).get()).single;
      expect((bill.amount, bill.ledgerId), (2350, ledger.id));
      expect(bill.uuid, (await source.select(source.bills).get()).single.uuid);
      expect(
        (await target.select(target.members).get()).map((m) => m.ledgerId).toSet(),
        {ledger.id},
      );
    }

    await check(backup);
    final records = [
      for (final r in await SyncEngine(db: source, mediaStore: sourceStore).exportAllRecords()) r.toJson(),
    ];
    final old = File(p.join(tmp.path, 'old.json'));
    await old.writeAsString(
      jsonEncode({'format': LedgerBackupService.format, 'version': 1, 'records': records}),
    );
    await check(old);
    final original = (await source.select(source.ledgers).get()).single;
    expect((original.uuid, original.name), (sourceUuid, '我们的账本'));

    final bad = File(p.join(tmp.path, 'bad'))..writeAsStringSync('x');
    expect(await LedgerBackupService.readLedgerName(bad), '');
  });

  test('设备直连的账本不能被覆盖恢复，数据不动', () async {
    await prepare();
    addTearDown(cleanUp);
    await source.customStatement(
      'INSERT OR REPLACE INTO sync_meta (key, value) VALUES (?, ?)',
      [syncModeMetaKey, 'p2p'],
    );
    await BillRepository(source).createBill(
      ledgerId: (await source.select(source.ledgers).get()).single.id,
      type: BillType.expense,
      amountCents: 1,
      occurredAt: DateTime(2026, 12, 19),
    );
    await expectLater(
      LedgerBackupService(db: source, mediaStore: sourceStore).importFile(backup),
      throwsA(isA<LedgerBackupFormatException>()),
    );
    expect((await source.select(source.bills).get()).length, 2);
  });

  test('真的账本管理：自动备份只列已完成的，能恢复进「正在加入」的新账本', () async {
    final phone = await Phone.boot(ConvertServer());
    addTearDown(phone.dispose);
    await fillLedger(phone);
    expect(await AutoBackup.list(phone.manager.active), isEmpty);
    final file = await AutoBackup.create(phone.manager.active);
    final listed = (await AutoBackup.list(phone.manager.active)).single;
    expect((listed.file.path, listed.bytes), (file.path, file.lengthSync()));
    final created = await phone.manager.create(
      name: '恢复的',
      mode: LedgerMode.local,
      ledgerUuid: 'restored',
      state: LedgerState.joining,
      seed: false,
    );
    final runtime = await phone.manager.open(created.localId);
    await LedgerBackupService(db: runtime.db, mediaStore: runtime.mediaStore)
        .importFile(listed.file, asNew: const RestoreAsNew(ledgerUuid: 'restored', name: '恢复的'));
    await phone.manager.setState(created.localId, LedgerState.ready);
    final bills = (await runtime.db.select(runtime.db.bills).get()).map((b) => b.uuid).toSet();
    expect(bills, isNotEmpty);
    expect(bills, containsAll([
      for (final b in await phone.db.select(phone.db.bills).get()) if (b.deletedAt == null) b.uuid,
    ]));
  });

  test('完整备份时间记在各自的账本里', () async {
    await prepare();
    addTearDown(cleanUp);
    expect(await readLastFullBackup(source), isNull);
    await saveLastFullBackup(source, DateTime(2026, 12, 23, 9));
    expect(await readLastFullBackup(source), DateTime(2026, 12, 23, 9));
    expect(await readLastFullBackup(target), isNull);
  });

  group('备份页', () {
    late FakeLedgerManager manager;

    Future<void> open(WidgetTester tester, {File? pick, bool p2p = false}) async {
      await tester.runAsync(prepare);
      addTearDown(() => tester.runAsync(cleanUp));
      manager = FakeLedgerManager([testLedger('a', '日常')])
        ..runtimes['new'] = LedgerRuntime(
          localId: 'new',
          db: target,
          mediaStore: targetStore,
          backendFactory: (_) => LocalBackend(),
        );
      final file = pick ?? backup;
      await pumpLedgerPage(
        tester,
        const BackupSettingsPage(),
        overrides: [
          ledgerManagerProvider.overrideWithValue(manager),
          backupFilePickerProvider.overrideWithValue(() async => (name: 'b.zip', path: file.path)),
          if (p2p) p2pLedgerServiceProvider.overrideWithValue(FakeP2pLedger()),
        ],
      );
    }

    Future<void> until(WidgetTester tester, Finder finder) async {
      for (var i = 0; i < 100 && finder.evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(finder, findsWidgets);
      await settle(tester);
    }

    testWidgets('选文件 → 起名 → 恢复到新账本 → 打开；当前账本没动过', (tester) async {
      await open(tester);
      await tapKey(tester, 'backup-restore-new');
      await until(tester, key('name-field'));
      expect(find.text('我们的账本（恢复）'), findsOneWidget);
      expect(find.textContaining('现有账本都不受影响'), findsOneWidget);
      await tapKey(tester, 'name-ok');
      await until(tester, key('confirm-ok'));
      expect(manager.calls, ['create 我们的账本（恢复） local joining seed=false', 'state new ready']);
      final uuid = manager.ledgers.last.ledgerUuid;
      expect(uuid, isNot(sourceUuid));
      await tester.runAsync(() async {
        expect((await target.select(target.ledgers).get()).single.uuid, uuid);
        expect((await target.select(target.bills).get()).single.amount, 2350);
      });
      await tapKey(tester, 'confirm-ok');
      expect(manager.calls.last, 'activate new');
      await until(tester, find.text('→ /'));
    });

    testWidgets('恢复好了但打不开：账本留着，不说恢复失败', (tester) async {
      await open(tester);
      await tapKey(tester, 'backup-restore-new');
      await until(tester, key('name-field'));
      await tapKey(tester, 'name-ok');
      await until(tester, key('confirm-ok'));
      manager.error = StateError('打不开');
      await tapKey(tester, 'confirm-ok');
      await until(tester, find.textContaining('没能打开'));
      expect(find.textContaining('已恢复为新账本'), findsOneWidget);
      expect(find.textContaining('恢复失败'), findsNothing);
      expect(manager.calls.last, 'activate new');
      expect(manager.ledgers.map((l) => l.localId), ['a', 'new']);
    });

    testWidgets('备份是坏的：删掉没建完的新账本，说明现有账本没变', (tester) async {
      final bad = File('${Directory.systemTemp.path}/chengtuan-bad-backup')..writeAsStringSync('{}');
      await open(tester, pick: bad);
      await tapKey(tester, 'backup-restore-new');
      await until(tester, key('name-field'));
      await tapKey(tester, 'name-ok');
      await until(tester, find.textContaining('现有账本没有变化'));
      expect(find.textContaining('不是橙团记账的备份文件'), findsWidgets);
      expect(manager.calls.last, 'delete new');
      expect(manager.ledgers.map((l) => l.localId), ['a']);
      await until(tester, find.text('恢复为一本新账本'));
      expect(bad.existsSync(), isFalse, reason: '选出来的临时文件要清掉');
    });

    testWidgets('自动备份：列出时间和大小；保存和恢复都不动原件；深色大字小屏不溢出', (tester) async {
      await tester.runAsync(prepare);
      addTearDown(() => tester.runAsync(cleanUp));
      final runtime = LedgerRuntime(localId: 'a', db: source, mediaStore: sourceStore, backendFactory: (_) => LocalBackend());
      late List<AutoBackupFile> made;
      await tester.runAsync(() async {
        final dir = AutoBackup.directory(runtime)..createSync(recursive: true);
        for (final at in [DateTime(2026, 12, 20, 9, 5), DateTime(2026, 12, 22, 18, 30)]) {
          await backup.copy(p.join(dir.path, 'auto-${at.millisecondsSinceEpoch}.zip'));
        }
        File(p.join(dir.path, 'auto-1766000000000.zip.part')).writeAsStringSync('x');
        File(p.join(dir.path, '别的.zip')).writeAsStringSync('x');
        made = await AutoBackup.list(runtime);
      });
      expect([for (final b in made) b.createdAt.day], [22, 20], reason: '新的在前，没做完的和别的文件不算');
      manager = FakeLedgerManager([testLedger('a', '日常')])
        ..runtimes['a'] = runtime
        ..runtimes['new'] = LedgerRuntime(
          localId: 'new',
          db: target,
          mediaStore: targetStore,
          backendFactory: (_) => LocalBackend(),
        );
      final saved = <(String, String)>[];
      Future<void> show({bool tough = false}) => pumpLedgerPage(
        tester,
        const BackupSettingsPage(),
        themeId: tough ? 'starlight-cocoa' : 'cream-strawberry',
        textScale: tough ? 2 : 1,
        size: tough ? const Size(320, 568) : const Size(390, 1600),
        overrides: [
          ledgerManagerProvider.overrideWithValue(manager),
          autoBackupsProvider.overrideWith((ref) async => made),
          backupFileSaverProvider.overrideWithValue(({required name, required sourcePath, mimeType = ''}) async {
            saved.add((name, sourcePath));
            return true;
          }),
        ],
      );
      await show(tough: true);
      await settle(tester);
      await expectScrollsClean(tester);
      await tester.pumpWidget(const SizedBox());

      await show();
      await settle(tester);
      expect(find.textContaining('2026年12月22日 周二 18:30 · '), findsOneWidget);
      await tapKey(tester, 'auto-save-0');
      expect(saved, [('橙团记账-自动备份-20261222-1830.zip', made.first.file.path)]);
      expect(find.text('自动备份已保存。'), findsOneWidget);
      await tapKey(tester, 'auto-restore-1');
      await until(tester, key('name-field'));
      await tapKey(tester, 'name-ok');
      await until(tester, key('confirm-ok'));
      await tapKey(tester, 'confirm-cancel');
      expect(manager.ledgers.last.state, LedgerState.ready);
      expect(made.every((b) => b.file.existsSync()), isTrue);
    });

    testWidgets('没有自动备份就不显示', (tester) async {
      await open(tester);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await settle(tester);
      expect(key('auto-backups'), findsNothing);
    });

    testWidgets('直连账本不给覆盖恢复，指到新账本那条路', (tester) async {
      await open(tester, p2p: true);
      await tapKey(tester, 'backup-import');
      expect(find.textContaining('设备直连的账本不能被覆盖'), findsOneWidget);
      expect(find.byType(AlertDialog), findsNothing);
    });
  });
}
