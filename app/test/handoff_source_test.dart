import 'dart:io';

import 'package:chengtuan_ledger/data/backup/handoff.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_manager.dart';
import 'package:chengtuan_ledger/data/repositories/attachment_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/sync/sync_backend.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'ledger_test_storage.dart';

/// 旧版打包整批账本。一本账的正常状态或可重建的文件不能挡住其他账本。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late TestStorage storage;
  late SharedPreferences prefs;
  late DriftLedgerManager manager;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('handoff_source_');
    addTearDown(() => root.delete(recursive: true));
    storage = TestStorage(Directory('${root.path}/src'));
    SharedPreferences.setMockInitialValues({'device.id': 'source'});
    prefs = await SharedPreferences.getInstance();
    manager = await bootstrapLedgers(storage: storage, prefs: prefs, backendFactory: (_, _) => LocalBackend());
  });

  Future<JsonObject> pack() async {
    await manager.close();
    return HandoffSource(storage, prefs).writeArchive(File('${root.path}/out.zip'), 'session');
  }

  Future<(LocalLedger, AppDatabase)> book(String name) async {
    final row = await manager.create(name: name, mode: LedgerMode.local);
    return (row, (await manager.open(row.localId)).db);
  }

  Future<void> markMoved(AppDatabase db) =>
      db.customStatement("INSERT OR REPLACE INTO sync_meta VALUES ('p2p_moved','{}')");

  test('家人搬走后归档的旧直连账本不挡住其他账本', () async {
    final (row, db) = await book('旧直连');
    await markMoved(db);
    await manager.setState(row.localId, LedgerState.archived);
    expect((await pack())['books'], hasLength(2));
  });

  test('还没处理完的搬走通知要先在旧版处理', () async {
    final (_, db) = await book('旧直连');
    await markMoved(db);
    await expectLater(pack(), throwsA(isA<HandoffError>()));
  });

  test('空缩略图可以重建，不挡住交接', () async {
    final thumb = File('${storage.support.path}/media/thumbs/${'b' * 64}.jpg');
    await thumb.parent.create(recursive: true);
    await thumb.writeAsBytes([]);
    final books = (await pack())['books'] as List;
    expect(books, hasLength(1));
  });

  test('缺少原图时说明是哪一本账', () async {
    final (_, db) = await book('旅行');
    final ledger = await db.select(db.ledgers).getSingle();
    final bill = await BillRepository(db).createBill(
        ledgerId: ledger.id, type: BillType.expense, amountCents: 1, occurredAt: DateTime(2026, 12));
    final sha = 'a' * 64;
    await AttachmentRepository(db).addAttachment(ownerType: AttachmentOwnerType.bill, ownerId: bill, sha256: sha,
        originalPath: 'media/originals/aa/$sha.png', thumbPath: 'media/thumbs/$sha.jpg', kind: 'bill');
    await expectLater(pack(), throwsA(isA<HandoffError>().having(
        (e) => e.message, 'message', allOf(contains('「旅行」'), contains('原图缺失'), contains('旧版数据没有改动')))));
  });
}
