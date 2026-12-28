import 'dart:io';

import 'package:chengtuan_ledger/data/backup/ledger_migration.dart';
import 'package:chengtuan_ledger/data/backup/legacy_import.dart';
import 'package:chengtuan_ledger/data/backup/ledger_backup.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_manager.dart';
import 'package:chengtuan_ledger/data/repositories/attachment_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/refund_repository.dart';
import 'package:chengtuan_ledger/sync/sync_backend.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'ledger_test_storage.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late TestStorage storage;
  late SharedPreferences prefs;
  late DriftLedgerManager target;
  late File file;
  late LedgerMigrationService exporter;

  Future<DriftLedgerManager> boot(TestStorage store) => bootstrapLedgers(
    prefs: prefs, storage: store, backendFactory: (_, _) => LocalBackend(),
  );

  setUp(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    dir = await Directory.systemTemp.createTemp('legacy_import_');
    SharedPreferences.setMockInitialValues({'device.id': 'new-device', 'appearance.followSystem': true});
    prefs = await SharedPreferences.getInstance();
    storage = TestStorage(Directory('${dir.path}/new'));
    target = await boot(storage);
    final old = await boot(TestStorage(Directory('${dir.path}/old')));
    addTearDown(() async {
      await target.close();
      await old.close();
      await dir.delete(recursive: true);
    });
    await old.rename(old.current.localId, '橙子家');
    final second = await old.create(name: '旅行', mode: LedgerMode.local);
    for (final (i, id) in [old.current.localId, second.localId].indexed) {
      final db = (await old.open(id)).db;
      await db.customStatement(
        'INSERT INTO bills (ledger_id, uuid, created_at, updated_at, type, amount, occurred_at, merchant) '
        "VALUES (1, ?, 1000, 1000, 'expense', ?, 1000, '点心')",
        ['bill-$i', 1234 + i],
      );
    }
    await old.setState(second.localId, LedgerState.archived);
    exporter = LedgerMigrationService(manager: old, prefs: prefs, sourcePackage: 'cn.rexding.tuantuan');
    file = File('${dir.path}/export.zip');
    await exporter.exportTo(file);
  });

  test('迁移部分退款的账单后核对净额、原图摘要和关联', () async {
    final source = exporter.manager.current;
    final db = source.db;
    final bill = await db.select(db.bills).getSingle();
    await RefundRepository(db).addRefund(
      billId: bill.id, amountCents: 234, occurredAt: DateTime(2026, 12, 25),
    );
    final bytes = List<int>.generate(256, (i) => i);
    final sha = sha256.convert(bytes).toString();
    final path = 'media/originals/${sha.substring(0, 2)}/$sha.jpg';
    final image = source.mediaStore.originalFile(path);
    await image.parent.create(recursive: true);
    await image.writeAsBytes(bytes);
    await AttachmentRepository(db).addAttachment(
      ownerType: AttachmentOwnerType.bill, ownerId: bill.id,
      sha256: sha, originalPath: path, thumbPath: 'media/thumbs/$sha.jpg',
    );
    await exporter.exportTo(file);
    final preview = await LegacyImport.preview(file);
    expect(preview.entries.first.images, 1);
    expect(preview.entries.first.missing, 0);
    final result = await preview.restore(target);
    final restored = await target.open(result.imported.first.localId);
    final item = (await BillRepository(restored.db).getAllItems()).single;
    expect(item.netAmountCents, 1000);
    final attachment = item.attachments.single;
    expect(attachment.sha256, sha);
    expect(await restored.mediaStore.originalFile(attachment.originalPath).readAsBytes(), bytes);
  });

  test('导入两本账保留金额与归档状态，重启后同一份文件不会重复入账', () async {
    final preview = await LegacyImport.preview(file);
    expect(preview.followSystem, true);
    expect(preview.entries.map((e) => e.name), ['橙子家', '旅行']);
    final original = target.current.localId;
    expect((await preview.restore(target)).bills, 2);
    await target.close();
    target = await boot(storage);
    expect(target.current.localId, original);
    expect(target.ledgers.length, 3);
    for (final (index, name) in ['橙子家', '旅行'].indexed) {
      final ledger = target.ledgers.singleWhere((e) => e.name == name);
      expect(ledger.state, index == 0 ? LedgerState.ready : LedgerState.archived);
      expect(ledger.mode, LedgerMode.local);
      final db = (await target.open(ledger.localId)).db;
      final row = await db.select(db.bills).getSingle();
      expect(row.amount, 1234 + index);
      expect(row.uuid, 'bill-$index');
    }
    await expectLater(preview.restore(target), throwsStateError);
    expect(target.ledgers.length, 3);
  });

  test('同名账本在确认前区分，返回的编号可直接切换到新导入的账本', () async {
    final preview = await LegacyImport.preview(file, existingNames: ['橙子家', '橙子家（旧版）']);
    expect(preview.entries.first.name, '橙子家（旧版 2）');
    final result = await preview.restore(target);
    final added = result.imported.first;
    await target.activate(added.localId);
    expect(added.name, preview.entries.first.name);
    expect(target.current.localId, added.localId);
  });

  test('第二本打开失败后不登记第一本，重启后可重试', () async {
    final preview = await LegacyImport.preview(file);
    var n = 0;
    storage.beforeMedia = (_) async {
      if (++n == 2) throw const FileSystemException('模拟空间不足');
    };
    await expectLater(preview.restore(target), throwsA(isA<FileSystemException>()));
    expect(target.ledgers.length, 1);
    storage.beforeMedia = null;
    await target.close();
    target = await boot(storage);
    expect(target.ledgers.length, 1);
    expect((await preview.restore(target)).bills, 2);
  });

  test('预览后文件被换掉、普通备份或错误来源都拒绝', () async {
    final preview = await LegacyImport.preview(file);
    await file.writeAsString('incomplete');
    await expectLater(preview.restore(target), throwsA(isA<LedgerBackupFormatException>()));
    await expectLater(LegacyImport.preview(file), throwsA(isA<LedgerBackupFormatException>()));
    await LedgerMigrationService(manager: exporter.manager, prefs: prefs, sourcePackage: 'other').exportTo(file);
    await expectLater(LegacyImport.preview(file), throwsA(isA<LedgerBackupFormatException>()));
    expect(target.ledgers.length, 1);
  });
}
