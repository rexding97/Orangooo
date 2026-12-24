import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/repositories/attachment_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/sync/sync_service.dart';
import 'package:chengtuan_ledger/sync/thumbnail_upgrader.dart';

import 'sync_test_helpers.dart';

const _red = ui.Color(0xFFFF0000);
const _blue = ui.Color(0xFF0000FF);

/// 生成一张上半（[splitRow] 行）红色、其余蓝色的测试图。
Future<Uint8List> makeTestPng(
  int width,
  int height, {
  ui.Color top = _red,
  ui.Color bottom = _blue,
  int? splitRow,
}) async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  final split = (splitRow ?? height ~/ 2).clamp(0, height);
  canvas.drawRect(
    ui.Rect.fromLTWH(0, 0, width.toDouble(), split.toDouble()),
    ui.Paint()..color = top,
  );
  canvas.drawRect(
    ui.Rect.fromLTWH(0, split.toDouble(), width.toDouble(), (height - split).toDouble()),
    ui.Paint()..color = bottom,
  );
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  picture.dispose();
  return data!.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
}

Future<({int width, int height, Uint8List rgba})> decodeImage(Uint8List bytes) async {
  final codec = await ui.instantiateImageCodec(bytes);
  final frame = await codec.getNextFrame();
  final image = frame.image;
  final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  final width = image.width;
  final height = image.height;
  image.dispose();
  codec.dispose();
  return (width: width, height: height, rgba: data!.buffer.asUint8List());
}

({int r, int g, int b, int a}) pixelAt(Uint8List rgba, int width, int x, int y) {
  final i = (y * width + x) * 4;
  return (r: rgba[i], g: rgba[i + 1], b: rgba[i + 2], a: rgba[i + 3]);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('缩略图：720px 宽，长图从顶部只保留 1.25 高宽比，普通比例不裁剪', () async {
    final tmp = await Directory.systemTemp.createTemp('chengtuan_thumb_');
    addTearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });
    final store = MediaStore(tmp);
    await store.ensureDirectories();

    // 1080×2400 长图：顶部 0..600 行红，其余蓝。
    // 裁到 1080×1350（顶部开始）再缩成 720×900：上面 400 行红、下面 500 行蓝。
    final tall = await makeTestPng(1080, 2400, splitRow: 600);
    final stored = await store.importBytes(tall, extension: '.png');
    final thumbFile = store.thumbFile(stored.thumbPath);
    expect(thumbFile.existsSync(), isTrue);
    final thumb = await decodeImage(await thumbFile.readAsBytes());
    expect(thumb.width, 720);
    expect(thumb.height, 900);
    expect(pixelAt(thumb.rgba, 720, 10, 10).r, greaterThan(200));
    // y=200 仍应是红色：说明是从顶部裁，而不是居中裁掉顶部。
    expect(pixelAt(thumb.rgba, 720, 10, 200).r, greaterThan(200));
    expect(pixelAt(thumb.rgba, 720, 10, 600).b, greaterThan(200));
    expect(MediaStore.parseImageSize(await thumbFile.readAsBytes()), (720, 900));

    // 1080×1000 不超过 1.25 倍，不裁剪，只缩放：720×667。
    final wide = await makeTestPng(1080, 1000);
    final stored2 = await store.importBytes(wide, extension: '.png');
    final thumb2 = await decodeImage(await store.thumbFile(stored2.thumbPath).readAsBytes());
    expect(thumb2.width, 720);
    expect(thumb2.height, 667);
  });

  test('图片尺寸解析：JPEG 文件头', () {
    final jpegHeader = Uint8List.fromList([
      0xFF, 0xD8, // SOI
      0xFF, 0xE0, 0x00, 0x10, // APP0，长度 16
      0x4A, 0x46, 0x49, 0x46, 0x00, 0x01, 0x01, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00,
      0xFF, 0xC0, 0x00, 0x11, 0x08, 0x03, 0x84, 0x05, 0x00, 0x03, 0x01, 0x22, 0x00, 0x02, 0x11, 0x01, 0x03, 0x11, 0x01,
    ]);
    expect(MediaStore.parseImageSize(jpegHeader), (1280, 900));
  });

  test('缩略图升级：旧 256px 缩略图重建为 720px，只升级一次并登记待上传', () async {
    final tmp = await Directory.systemTemp.createTemp('chengtuan_upgrader_');
    addTearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });
    final store = MediaStore(Directory('${tmp.path}/support'));
    await store.ensureDirectories();
    final db = AppDatabase(NativeDatabase.memory(), deviceId: 'device-up');
    addTearDown(db.close);
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    final ledger = (await db.select(db.ledgers).get()).first;
    final cats = await db.select(db.categories).get();
    final cat = cats.firstWhere((c) => c.name == '奶茶' && c.kind == CategoryKind.expense);
    final billId = await BillRepository(db).createBill(
      ledgerId: ledger.id,
      type: BillType.expense,
      amountCents: 1200,
      categoryId: cat.id,
      occurredAt: DateTime(2026, 12, 18, 12),
      merchant: '旧图账单',
    );

    // 本机有原图 + 旧 256px 缩略图。
    final originalBytes = await makeTestPng(1080, 2000, splitRow: 600);
    final digest = sha256.convert(originalBytes).toString();
    final origRel = 'media/originals/${digest.substring(0, 2)}/$digest.png';
    final thumbRel = 'media/thumbs/$digest.jpg';
    final origFile = store.originalFile(origRel);
    await origFile.parent.create(recursive: true);
    await origFile.writeAsBytes(originalBytes);
    final oldThumb = await makeTestPng(256, 256);
    final thumbFile = store.thumbFile(thumbRel);
    await thumbFile.parent.create(recursive: true);
    await thumbFile.writeAsBytes(oldThumb);

    // 另一张是对方手机传来的：只有旧缩略图，没有原图。
    final peerSha = 'b' * 64;
    final peerThumbRel = 'media/thumbs/$peerSha.jpg';
    final peerThumb = store.thumbFile(peerThumbRel);
    await peerThumb.parent.create(recursive: true);
    await peerThumb.writeAsBytes(oldThumb);

    await AttachmentRepository(db).addAttachments(
      ownerType: AttachmentOwnerType.bill,
      ownerId: billId,
      items: [
        NewAttachment(
          sha256: digest,
          originalPath: origRel,
          thumbPath: thumbRel,
        ),
        NewAttachment(
          sha256: peerSha,
          originalPath: 'media/originals/bb/$peerSha.png',
          thumbPath: peerThumbRel,
        ),
      ],
    );

    final upgrader = ThumbnailUpgrader(db: db, mediaStore: store);
    final r1 = await upgrader.run();
    expect(r1.regenerated, 1);
    expect(r1.pendingUpload, 1);
    // 1080×2000 → 顶部裁到 1350 → 720×900。
    expect(await store.readImageSize(thumbFile), (720, 900));
    // 本机没有原图的那张保持原样（等对方上传后同步刷新）。
    expect(await store.readImageSize(peerThumb), (256, 256));

    final meta = {for (final row in await db.select(db.syncMeta).get()) row.key: row.value};
    expect(meta[ThumbnailUpgrader.versionKey], '${MediaStore.thumbVersion}');
    expect(jsonDecode(meta[ThumbnailUpgrader.pendingUploadKey]!), [digest]);

    // 第二次运行：版本已到，不再重建缩略图。
    final sentinel = await makeTestPng(1, 1, top: _red, bottom: _red);
    await thumbFile.writeAsBytes(sentinel);
    final r2 = await upgrader.run();
    expect(r2.regenerated, 0);
    expect(await store.readImageSize(thumbFile), (1, 1));
  });

  test('缩略图升级同步：强制覆盖服务端旧缩略图，对方手机下次同步会重下高清版', () async {
    final backend = FakeSyncBackend();
    TestDevice? cleanupA;
    TestDevice? cleanupB;
    try {
      final a = await createTestDevice(backend, 'A');
      cleanupA = a;
      await a.service.login(
        serverUrl: 'https://ledger.test',
        username: 'demo',
        password: 'demo-pass',
      );
      await addTestBill(
        a,
        merchant: '高清图账单',
        amountCents: 1800,
        attachmentCount: 1,
        memberId: await myMemberId(a),
      );
      final att = (await a.db.select(a.db.attachments).get()).single;
      final oldPng = await makeTestPng(256, 256);
      await a.store.thumbFile(att.thumbPath).writeAsBytes(oldPng);
      await a.service.syncNow();
      final oldServerThumb = backend.blobs['${att.sha256}#thumb'];
      expect(oldServerThumb, isNotNull);
      expect(MediaStore.parseImageSize(Uint8List.fromList(oldServerThumb!)), (256, 256));

      // 本地升级缩略图 → 下次同步强制覆盖服务端旧缩略图。
      final result = await ThumbnailUpgrader(db: a.db, mediaStore: a.store).run();
      expect(result.regenerated, 1);
      expect((await a.store.readImageSize(a.store.thumbFile(att.thumbPath)))!.$1, 720);
      await a.service.syncNow();
      expect(a.service.state, SyncState.idle);
      final newServerThumb = backend.blobs['${att.sha256}#thumb']!;
      expect(MediaStore.parseImageSize(Uint8List.fromList(newServerThumb))?.$1, 720);
      expect(await a.service.syncEngine.metaGet(ThumbnailUpgrader.pendingUploadKey), isNull);

      // 对方手机首次登录拿到高清缩略图。
      final b = await createTestDevice(backend, 'B');
      cleanupB = b;
      await b.service.login(
        serverUrl: 'https://ledger.test',
        username: 'xiaotuan',
        password: 'tt-pass',
      );
      final bBill = (await activeBills(b)).firstWhere((x) => x.merchant == '高清图账单');
      final bAtt = (await AttachmentRepository(b.db)
              .getAttachments(AttachmentOwnerType.bill, bBill.id))
          .single;
      expect((await b.store.readImageSize(b.store.thumbFile(bAtt.thumbPath)))!.$1, 720);
      expect(b.store.originalFile(bAtt.originalPath).existsSync(), isFalse);

      // 模拟对方手机还留着旧 256px 缩略图：下次同步自动重下高清版（仍不下载原图）。
      await b.store.thumbFile(bAtt.thumbPath).writeAsBytes(oldPng);
      expect((await b.store.readImageSize(b.store.thumbFile(bAtt.thumbPath)))!.$1, 256);
      await b.service.syncNow();
      expect(b.service.state, SyncState.idle);
      expect((await b.store.readImageSize(b.store.thumbFile(bAtt.thumbPath)))!.$1, 720);
      expect(b.store.originalFile(bAtt.originalPath).existsSync(), isFalse);
    } finally {
      await cleanupA?.dispose();
      await cleanupB?.dispose();
    }
  });
}
