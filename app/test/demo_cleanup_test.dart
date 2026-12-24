import 'dart:io';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/demo_cleanup.dart';
import 'package:chengtuan_ledger/data/demo_seed.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/repositories/attachment_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/ledger_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';

Future<Uint8List> _assetBytes(String asset) async {
  final data = await rootBundle.load(asset);
  return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late MediaStore store;
  late Directory tmpDir;
  late SharedPreferences prefs;
  late int ledgerId;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    tmpDir = await Directory.systemTemp.createTemp('chengtuan_demo_cleanup_');
    store = MediaStore(Directory(p.join(tmpDir.path, 'support')));
    await store.ensureDirectories();
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'test-device');
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    ledgerId = (await LedgerRepository(db).getDefaultLedger()).id;
  });

  tearDown(() async {
    await db.close();
    if (tmpDir.existsSync()) {
      try {
        tmpDir.deleteSync(recursive: true);
      } catch (_) {}
    }
  });

  Future<StoredMedia> addUserBillWithOwnImage({
    required String note,
    required int amountCents,
    StoredMedia? sharedImage,
  }) async {
    final billId = await BillRepository(db).createBill(
      ledgerId: ledgerId,
      type: BillType.expense,
      amountCents: amountCents,
      occurredAt: DateTime(2026, 12, 18, 19, 30),
      note: note,
      merchant: '用户自己记的商户',
    );
    final own = await store.importBytes(
      Uint8List.fromList(List<int>.generate(96, (i) => (i * 13 + 7) % 256)),
      extension: '.png',
      kind: 'bill',
    );
    final items = <NewAttachment>[
      if (sharedImage != null)
        NewAttachment(
          sha256: sharedImage.sha256,
          originalPath: sharedImage.originalPath,
          thumbPath: sharedImage.thumbPath,
          width: sharedImage.width,
          height: sharedImage.height,
          kind: 'bill',
        ),
      NewAttachment(
        sha256: own.sha256,
        originalPath: own.originalPath,
        thumbPath: own.thumbPath,
        width: own.width,
        height: own.height,
        kind: 'bill',
      ),
    ];
    await AttachmentRepository(db).addAttachments(
      ownerType: AttachmentOwnerType.bill,
      ownerId: billId,
      items: items,
    );
    return own;
  }

  test('清空演示数据：删演示账单/退款/附件与独占图片，保留用户账单与共用图片', () async {
    final seed = await seedDemoData(db, mediaStore: store);
    expect(seed.billCount, 6);

    // 新写入的演示账单 uuid 会被登记（无需改表结构）。
    expect(DemoDataRegistry.readBillUuids(prefs).length, 6);

    // 混入一条用户自己的账单，并故意共用演示图 demo_1，另加一张自己的图。
    final demo1 = await store.importBytes(
      await _assetBytes('assets/demo/demo_1.png'),
      extension: '.png',
    );
    final own = await addUserBillWithOwnImage(
      note: '我自己记的账',
      amountCents: 5200,
      sharedImage: demo1,
    );

    // 一张只在演示账单里出现的图片（demo_8）。
    final demo8 = await store.importBytes(
      await _assetBytes('assets/demo/demo_8.png'),
      extension: '.png',
    );
    expect(store.originalFile(demo1.originalPath).existsSync(), isTrue);
    expect(store.thumbFile(demo1.thumbPath).existsSync(), isTrue);
    expect(store.originalFile(demo8.originalPath).existsSync(), isTrue);
    expect(store.thumbFile(demo8.thumbPath).existsSync(), isTrue);

    final cleanup = DemoDataCleanup(db: db, mediaStore: store, prefs: prefs);
    final stats = await cleanup.inspect();
    expect(stats.billCount, 6);
    expect(stats.refundCount, 2);
    expect(stats.attachmentCount, 18);
    expect(stats.uniqueImageCount, 8);
    expect(stats.isEmpty, isFalse);

    final result = await cleanup.clear();
    expect(result.deletedBillCount, 6);
    expect(result.deletedRefundCount, 2);
    expect(result.deletedAttachmentCount, 18);
    // 8 张演示图里 demo_1 仍被用户账单引用，只删掉其余 7 张（每张原图+缩略图）。
    expect(result.deletedImageCount, 7);
    expect(result.keptSharedImageCount, 1);
    expect(result.deletedFileCount, 14);

    // 用户自己的账单、退款、附件记录还在。
    final bills = await db.select(db.bills).get();
    expect(bills.map((b) => b.note), ['我自己记的账']);
    expect(await db.select(db.refunds).get(), isEmpty);
    final attachments = await db.select(db.attachments).get();
    expect(attachments.length, 2);
    expect(
      attachments.every(
        (a) =>
            a.ownerType == AttachmentOwnerType.bill &&
            a.ownerId == bills.single.id,
      ),
      isTrue,
    );

    // 共用图片与用户自己的图片文件保留；演示独占图片的文件被删。
    expect(store.originalFile(demo1.originalPath).existsSync(), isTrue);
    expect(store.thumbFile(demo1.thumbPath).existsSync(), isTrue);
    expect(store.originalFile(own.originalPath).existsSync(), isTrue);
    expect(store.thumbFile(own.thumbPath).existsSync(), isTrue);
    expect(store.originalFile(demo8.originalPath).existsSync(), isFalse);
    expect(store.thumbFile(demo8.thumbPath).existsSync(), isFalse);

    // 登记表被清空，并留下“不再自动导入”的标记；重启时 seedIfNeeded 不会灌回演示数据。
    expect(DemoDataRegistry.readBillUuids(prefs), isEmpty);
    expect(DemoDataRegistry.isAutoSeedDisabled(prefs), isTrue);
    await seedIfNeeded(db);
    expect((await db.select(db.bills).get()).length, 1);
  });

  test('旧版未登记 uuid 的演示账单按特征识别，也能清空且不误删用户账单', () async {
    await seedDemoData(db, mediaStore: store);
    expect(DemoDataRegistry.readBillUuids(prefs).length, 6);
    // 模拟升级前的旧演示数据：没有任何 uuid 登记。
    await prefs.remove(DemoDataRegistry.billUuidsKey);
    expect(DemoDataRegistry.readBillUuids(prefs), isEmpty);

    final own = await addUserBillWithOwnImage(
      note: '我自己的早餐',
      amountCents: 1500,
    );

    final cleanup = DemoDataCleanup(db: db, mediaStore: store, prefs: prefs);
    final stats = await cleanup.inspect();
    expect(stats.billCount, 6);
    expect(stats.refundCount, 2);
    expect(stats.attachmentCount, 18);

    final result = await cleanup.clear();
    expect(result.deletedBillCount, 6);
    expect(result.deletedAttachmentCount, 18);
    expect(result.deletedImageCount, 8);

    final bills = await db.select(db.bills).get();
    expect(bills.map((b) => b.note), ['我自己的早餐']);
    expect(store.originalFile(own.originalPath).existsSync(), isTrue);
    expect(store.thumbFile(own.thumbPath).existsSync(), isTrue);
    expect(await db.select(db.refunds).get(), isEmpty);
    expect((await db.select(db.attachments).get()).length, 1);
  });

  test('没有演示数据时是空操作：不删除用户账单和图片', () async {
    final own = await addUserBillWithOwnImage(
      note: '我自己的晚餐',
      amountCents: 3800,
    );

    final cleanup = DemoDataCleanup(db: db, mediaStore: store, prefs: prefs);
    final stats = await cleanup.inspect();
    expect(stats.isEmpty, isTrue);
    expect(stats.billCount, 0);

    final result = await cleanup.clear();
    expect(result.isEmpty, isTrue);
    expect(result.deletedFileCount, 0);

    expect((await db.select(db.bills).get()).map((b) => b.note), ['我自己的晚餐']);
    expect((await db.select(db.attachments).get()).length, 1);
    expect(store.originalFile(own.originalPath).existsSync(), isTrue);
    expect(store.thumbFile(own.thumbPath).existsSync(), isTrue);
    expect(DemoDataRegistry.isAutoSeedDisabled(prefs), isTrue);
  });
}
