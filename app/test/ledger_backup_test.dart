import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' hide Column, isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:chengtuan_ledger/ai/ai_preferences.dart';
import 'package:chengtuan_ledger/data/backup/ledger_backup.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/repositories/attachment_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('整库备份导出/导入：账单、图片、分类图标与 AI 规则恢复，覆盖本机数据', () async {
    final tmp = await Directory.systemTemp.createTemp('chengtuan_backup_test_');
    addTearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });
    final storeA = MediaStore(Directory(p.join(tmp.path, 'a')));
    await storeA.ensureDirectories();
    final dbA = AppDatabase(NativeDatabase.memory(), deviceId: 'backup-a');
    addTearDown(dbA.close);
    await seedIfNeeded(dbA, now: DateTime(2026, 12, 1));
    final ledgerA = (await dbA.select(dbA.ledgers).get()).first;
    final cats = await dbA.select(dbA.categories).get();
    final milkTea = cats.firstWhere((c) => c.name == '奶茶' && c.kind == CategoryKind.expense);
    final accounts = await dbA.select(dbA.accounts).get();
    final wechat = accounts.firstWhere((a) => a.name == '微信支付');
    final billId = await BillRepository(dbA).createBill(
      ledgerId: ledgerA.id,
      type: BillType.expense,
      amountCents: 2350,
      categoryId: milkTea.id,
      accountId: wechat.id,
      account: wechat.name,
      occurredAt: DateTime(2026, 12, 18, 19, 42),
      note: '多肉葡萄',
      merchant: '喜茶',
      title: '多肉葡萄',
    );
    final imgBytes = Uint8List.fromList(List<int>.generate(128, (i) => i));
    final imgSha = sha256.convert(imgBytes).toString();
    final thumbBytes = Uint8List.fromList(List<int>.generate(32, (i) => 255 - i));
    final origRel = 'media/originals/${imgSha.substring(0, 2)}/$imgSha.png';
    final thumbRel = 'media/thumbs/$imgSha.jpg';
    await storeA.originalFile(origRel).parent.create(recursive: true);
    await storeA.originalFile(origRel).writeAsBytes(imgBytes);
    await storeA.thumbFile(thumbRel).parent.create(recursive: true);
    await storeA.thumbFile(thumbRel).writeAsBytes(thumbBytes);
    await AttachmentRepository(dbA).addAttachment(
      ownerType: AttachmentOwnerType.bill,
      ownerId: billId,
      sha256: imgSha,
      originalPath: origRel,
      thumbPath: thumbRel,
      kind: 'bill',
    );
    // 自定义分类图标也一起备份。
    final iconBytes = Uint8List.fromList([137, 80, 78, 71, 1, 2, 3, 4]);
    final iconSha = sha256.convert(iconBytes).toString();
    final iconRel = 'media/icons/$iconSha.png';
    await storeA.iconFile(iconRel).parent.create(recursive: true);
    await storeA.iconFile(iconRel).writeAsBytes(iconBytes);
    await (dbA.update(dbA.categories)..where((c) => c.id.equals(milkTea.id))).write(
      CategoriesCompanion(
        iconType: const Value('custom'),
        iconRef: Value(iconRel),
      ),
    );
    // AI 规则/偏好同步数据。
    final prefsRepoA = AiPreferencesRepository(dbA);
    await prefsRepoA.saveProfile(
      ledgerId: ledgerA.id,
      owner: 'alice',
      data: const AiProfileData(level: 'detailed'),
    );
    await prefsRepoA.saveRule(
      ledgerId: ledgerA.id,
      owner: 'alice',
      data: const AiRuleData(text: '奶茶归到餐饮/奶茶', category: '餐饮/奶茶', keywords: ['奶茶']),
    );

    final serviceA = LedgerBackupService(db: dbA, mediaStore: storeA);
    final file = File(p.join(tmp.path, 'full.zip'));
    final progress = <int>[];
    final exported = await serviceA.exportTo(file, onProgress: (done, _) => progress.add(done));
    expect(exported.recordCount, greaterThan(0));
    expect(exported.imageCount, 2);
    expect(exported.missingOriginals, 0);
    expect(exported.bytes, await file.length());
    expect(progress.last, 2);

    // 目标设备：已有演示数据和一笔额外账单，导入后应完全被备份覆盖。
    final storeB = MediaStore(Directory(p.join(tmp.path, 'b')));
    await storeB.ensureDirectories();
    final dbB = AppDatabase(NativeDatabase.memory(), deviceId: 'backup-b');
    addTearDown(dbB.close);
    await seedIfNeeded(dbB, now: DateTime(2026, 12, 1));
    final ledgerB = (await dbB.select(dbB.ledgers).get()).first;
    final catsB = await dbB.select(dbB.categories).get();
    final mealB = catsB.firstWhere((c) => c.name == '正餐' && c.kind == CategoryKind.expense);
    await BillRepository(dbB).createBill(
      ledgerId: ledgerB.id,
      type: BillType.expense,
      amountCents: 999,
      categoryId: mealB.id,
      occurredAt: DateTime(2026, 12, 1),
      note: '导入前的旧账单',
    );
    final serviceB = LedgerBackupService(db: dbB, mediaStore: storeB);
    final imported = await serviceB.importFile(file);
    expect(imported.recordCount, exported.recordCount);
    expect(imported.imageCount, 2);

    final billsB = await dbB.select(dbB.bills).get();
    expect(billsB.length, 1);
    expect(billsB.single.amount, 2350);
    expect(billsB.single.note, '多肉葡萄');
    final attsB = await dbB.select(dbB.attachments).get();
    expect(attsB.length, 1);
    expect(attsB.single.sha256, imgSha);
    final restoredOriginal = storeB.originalFile('media/originals/${imgSha.substring(0, 2)}/$imgSha.jpg');
    final restoredThumb = storeB.thumbFile('media/thumbs/$imgSha.jpg');
    expect(await restoredOriginal.readAsBytes(), imgBytes);
    expect(await restoredThumb.readAsBytes(), thumbBytes);
    final restoredIcon = storeB.iconFile('media/icons/$iconSha.png');
    expect(await restoredIcon.readAsBytes(), iconBytes);
    final catsAfter = await dbB.select(dbB.categories).get();
    final restoredMilkTea = catsAfter.firstWhere((c) => c.name == '奶茶');
    expect(restoredMilkTea.iconType, 'custom');
    expect(restoredMilkTea.iconRef, 'media/icons/$iconSha.png');

    final ledgerAfter = (await dbB.select(dbB.ledgers).get()).first;
    final prefsAfter = AiPreferencesRepository(dbB);
    final profile = await prefsAfter.readProfile(ledgerId: ledgerAfter.id, owner: 'alice');
    expect(profile.level, 'detailed');
    final rules = await prefsAfter.listRules(ledgerId: ledgerAfter.id, owner: 'alice');
    expect(rules.single.text, '奶茶归到餐饮/奶茶');

    // 只导数据：没有图片文件。
    final dataOnly = File(p.join(tmp.path, 'data.zip'));
    expect((await serviceA.exportTo(dataOnly, includeImages: false)).imageCount, 0);
    expect(ZipDecoder().decodeBytes(await dataOnly.readAsBytes()).files.map((f) => f.name), ['backup.json']);

    // 手机上没有原图：从服务器临时取一份，用完删掉；取不到就只留缩略图并说明。
    await storeA.originalFile(origRel).delete();
    final fetched = File(p.join(tmp.path, 'fetched'));
    final viaServer = File(p.join(tmp.path, 'server.zip'));
    final withServer = await serviceA.exportTo(
      viaServer,
      fetchOriginal: (sha) async => sha == imgSha ? await fetched.writeAsBytes(imgBytes) : null,
    );
    expect(withServer.missingOriginals, 0);
    expect(await fetched.exists(), isFalse);
    expect(
      ZipDecoder().decodeBytes(await viaServer.readAsBytes()).findFile('originals/$imgSha')!.readBytes(),
      imgBytes,
    );
    expect((await serviceA.exportTo(File(p.join(tmp.path, 'x.zip')))).missingOriginals, 1);

    // 旧版 JSON 备份仍能恢复。
    final records = (jsonDecode(
      utf8.decode(ZipDecoder().decodeBytes(await file.readAsBytes()).findFile('backup.json')!.readBytes()!),
    ) as Map)['records'];
    final old = File(p.join(tmp.path, 'old.json'));
    await old.writeAsString(jsonEncode({
      'format': LedgerBackupService.format,
      'version': 1,
      'records': records,
      'blobs': {
        imgSha: {'original': base64Encode(imgBytes), 'thumb': base64Encode(thumbBytes)},
        iconSha: {'icon': base64Encode([1, 2, 3])},
      },
    }));
    final fromOld = await serviceB.importFile(old);
    expect(fromOld.imageCount, 1);
    expect(fromOld.damagedImages, 1, reason: '图标内容和文件名对不上，不恢复');
    expect(await restoredOriginal.readAsBytes(), imgBytes);

    // 坏文件、不是备份的文件、记录对不上的备份：都不动本机数据。
    Future<void> rejects(List<int> bytes, String why) async {
      final bad = File(p.join(tmp.path, 'bad'))..writeAsBytesSync(bytes);
      await expectLater(
        serviceB.importFile(bad),
        throwsA(isA<LedgerBackupFormatException>().having((e) => e.message, 'message', contains(why))),
      );
      expect((await dbB.select(dbB.bills).get()).single.amount, 2350);
      expect(await restoredOriginal.readAsBytes(), imgBytes);
    }

    await rejects(utf8.encode('{"format":"other"}'), '不是橙团记账');
    await rejects([0x50, 0x4b, 3, 4, 9, 9], '');
    final orphan = [
      for (final r in records as List)
        if ((r as Map)['table'] != 'ledgers') r,
    ];
    await rejects(
      utf8.encode(jsonEncode({'format': LedgerBackupService.format, 'version': 1, 'records': orphan})),
      '无法恢复',
    );
  });
  test('用不带图片的备份覆盖这本账：本机原有的图片还在', () async {
    final tmp = await Directory.systemTemp.createTemp('chengtuan_backup_keep_');
    addTearDown(() => tmp.delete(recursive: true));
    final store = MediaStore(Directory(p.join(tmp.path, 'a')));
    await store.ensureDirectories();
    final db = AppDatabase(NativeDatabase.memory(), deviceId: 'backup-keep');
    addTearDown(db.close);
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    final ledger = (await db.select(db.ledgers).get()).single;
    final billId = await BillRepository(db).createBill(
      ledgerId: ledger.id,
      type: BillType.expense,
      amountCents: 100,
      occurredAt: DateTime(2026, 12, 18),
    );
    final bytes = Uint8List.fromList(List<int>.generate(128, (i) => i));
    final sha = sha256.convert(bytes).toString();
    final original = 'media/originals/${sha.substring(0, 2)}/$sha.jpg';
    final thumb = 'media/thumbs/$sha.jpg';
    for (final file in [store.originalFile(original), store.thumbFile(thumb)]) {
      await file.parent.create(recursive: true);
      await file.writeAsBytes(bytes);
    }
    await AttachmentRepository(db).addAttachment(
      ownerType: AttachmentOwnerType.bill,
      ownerId: billId,
      sha256: sha,
      originalPath: original,
      thumbPath: thumb,
      kind: 'bill',
    );
    final service = LedgerBackupService(db: db, mediaStore: store);
    final dataOnly = File(p.join(tmp.path, 'data.zip'));
    await service.exportTo(dataOnly, includeImages: false);

    await service.importFile(dataOnly);

    expect(await store.originalFile(original).exists(), isTrue);
    expect(await store.thumbFile(thumb).exists(), isTrue);
    expect(await Directory(p.join(store.rootDir.path, 'media-restoring')).exists(), isFalse);
  });

  Future<(AppDatabase, MediaStore, int)> ledgerWithBill(
    Directory tmp,
    String name,
    int cents, {
    QueryInterceptor? hook,
  }) async {
    final store = MediaStore(Directory(p.join(tmp.path, name)));
    await store.ensureDirectories();
    QueryExecutor executor = NativeDatabase.memory();
    if (hook != null) executor = executor.interceptWith(hook);
    final db = AppDatabase(executor, deviceId: name);
    addTearDown(db.close);
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    final ledger = (await db.select(db.ledgers).get()).single;
    final billId = await BillRepository(db).createBill(
      ledgerId: ledger.id,
      type: BillType.expense,
      amountCents: cents,
      occurredAt: DateTime(2026, 12, 18),
    );
    return (db, store, billId);
  }

  Future<String> attach(AppDatabase db, MediaStore store, int billId) async {
    final bytes = Uint8List.fromList(List<int>.generate(128, (i) => i));
    final sha = sha256.convert(bytes).toString();
    final original = 'media/originals/${sha.substring(0, 2)}/$sha.jpg';
    await store.originalFile(original).parent.create(recursive: true);
    await store.originalFile(original).writeAsBytes(bytes);
    await AttachmentRepository(db).addAttachment(
      ownerType: AttachmentOwnerType.bill,
      ownerId: billId,
      sha256: sha,
      originalPath: original,
      thumbPath: 'media/thumbs/$sha.jpg',
      kind: 'bill',
    );
    return sha;
  }

  test('导出临时原图：通过校验后打包失败，删除临时原图和半成品，再次导出成功', () async {
    final tmp = await Directory.systemTemp.createTemp('backup_fetch_');
    addTearDown(() => tmp.delete(recursive: true));
    final (db, store, billId) = await ledgerWithBill(tmp, 'a', 100);
    final sha = await attach(db, store, billId);
    final original = store.originalFile((await db.select(db.attachments).getSingle()).originalPath);
    final bytes = await original.readAsBytes();
    await original.delete();
    final service = LedgerBackupService(db: db, mediaStore: store);
    final zip = File(p.join(tmp.path, 'out.zip'));
    final fetched = File(p.join(tmp.path, 'copy'));
    await expectLater(
      service.exportTo(zip, fetchOriginal: (_) async => _FailZipRead(await fetched.writeAsBytes(bytes))),
      throwsA(isA<FileSystemException>().having((e) => e.message, 'message', '模拟打包失败')),
    );
    expect(zip.existsSync(), isFalse);
    expect(fetched.existsSync(), isFalse);
    final result = await service.exportTo(zip, fetchOriginal: (_) => fetched.writeAsBytes(bytes));
    expect(result.missingOriginals, 0);
    expect(ZipDecoder().decodeBytes(zip.readAsBytesSync()).findFile('originals/$sha')!.readBytes(), bytes);
    expect(fetched.existsSync(), isFalse);
  });

  test('导出临时原图：副本被提前清理时保留账单备份并报告缺图', () async {
    final tmp = await Directory.systemTemp.createTemp('backup_missing_');
    addTearDown(() => tmp.delete(recursive: true));
    final (db, store, billId) = await ledgerWithBill(tmp, 'a', 100);
    final sha = await attach(db, store, billId);
    final original = store.originalFile((await db.select(db.attachments).getSingle()).originalPath);
    final fetched = await original.rename(p.join(tmp.path, 'copy'));
    await fetched.delete();
    final zip = File(p.join(tmp.path, 'out.zip'));
    final result = await LedgerBackupService(db: db, mediaStore: store).exportTo(zip, fetchOriginal: (_) async => fetched);
    expect(result.missingOriginals, 1);
    final archive = ZipDecoder().decodeBytes(zip.readAsBytesSync());
    expect(archive.findFile('backup.json'), isNotNull);
    expect(archive.findFile('originals/$sha'), isNull);
  });

  test('导出遇到损坏的原图和图标：能要到好的就装好的，要不到就如实计数', () async {
    final tmp = await Directory.systemTemp.createTemp('chengtuan_backup_damaged_');
    addTearDown(() => tmp.delete(recursive: true));
    final store = MediaStore(Directory(p.join(tmp.path, 'a')));
    final db = AppDatabase(NativeDatabase.memory(), deviceId: 'damaged');
    addTearDown(db.close);
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    final ledger = (await db.select(db.ledgers).get()).first;
    final bill = await BillRepository(db).createBill(
      ledgerId: ledger.id,
      type: BillType.expense,
      amountCents: 900,
      occurredAt: DateTime(2026, 12, 18),
      title: '团子的午饭',
      account: '微信支付',
    );
    final good = File('assets/demo/demo_1.png').readAsBytesSync();
    final image = await store.importBytes(good, extension: '.png');
    await AttachmentRepository(db).addAttachment(
      ownerType: AttachmentOwnerType.bill,
      ownerId: bill,
      sha256: image.sha256,
      originalPath: image.originalPath,
      thumbPath: image.thumbPath,
      kind: 'bill',
    );
    final icon = await store.saveIconPng(Uint8List.fromList([137, 80, 78, 71, 1, 2, 3, 4]));
    await (db.update(db.categories)..where((c) => c.name.equals('奶茶')))
        .write(CategoriesCompanion(iconType: const Value('custom'), iconRef: Value(icon)));
    store.originalFile(image.originalPath).writeAsBytesSync([...good]..[20] ^= 1);
    store.iconFile(icon).writeAsBytesSync([1]);

    final service = LedgerBackupService(db: db, mediaStore: store);
    final zip = File(p.join(tmp.path, 'out.zip'));
    final fetched = File(p.join(tmp.path, 'fetched'));
    final repaired = await service.exportTo(
      zip,
      fetchOriginal: (_) async => fetched..writeAsBytesSync(good),
    );
    expect((repaired.imageCount, repaired.missingOriginals), (2, 1), reason: '图标没有别处可要');
    final entry = ZipDecoder().decodeBytes(zip.readAsBytesSync()).findFile('originals/${image.sha256}')!;
    expect(sha256.convert(entry.readBytes()!).toString(), image.sha256);
    expect(fetched.existsSync(), isFalse);

    // 要来的也是坏的，一样算缺。
    final missed = await service.exportTo(
      zip,
      fetchOriginal: (_) async => fetched..writeAsBytesSync(good.sublist(1)),
    );
    expect(missed.missingOriginals, 2);
    final names = [for (final f in ZipDecoder().decodeBytes(zip.readAsBytesSync()).files) f.name];
    expect(names.where((n) => n.startsWith('originals/') || n.startsWith('icons/')), isEmpty);
    expect(fetched.existsSync(), isFalse);
  });

  test('导出读记录的同时附件被删：备份里的记录和图片对得上', () async {
    final tmp = await Directory.systemTemp.createTemp('chengtuan_backup_read_');
    addTearDown(() => tmp.delete(recursive: true));
    final hook = _AfterAttachmentsRead();
    final (db, store, billId) = await ledgerWithBill(tmp, 'a', 100, hook: hook);
    final sha = await attach(db, store, billId);
    final outside = Zone.current;
    Future<void>? removed;
    // 附件记录刚读出来就删：从事务外面发起，和界面上点删除一样。
    hook.action = () => outside.run(() {
      removed = db.customStatement('UPDATE attachments SET deleted_at = 1');
    });

    final zip = File(p.join(tmp.path, 'a.zip'));
    final exported = await LedgerBackupService(db: db, mediaStore: store).exportTo(zip);
    await removed;
    expect(exported.imageCount, 1);
    expect(
      ZipDecoder().decodeBytes(await zip.readAsBytes()).files.map((f) => f.name),
      contains('originals/$sha'),
    );
  });

  test('覆盖恢复：换账本之前出错，旧账不动，报的是原来的错；换完以后清理出错仍算成功', () async {
    final tmp = await Directory.systemTemp.createTemp('chengtuan_restore_fail_');
    final locked = <String>[];
    addTearDown(() async {
      for (final dir in locked) {
        await Process.run('chmod', ['700', dir]);
      }
      await tmp.delete(recursive: true);
    });
    final (source, sourceStore, _) = await ledgerWithBill(tmp, 'source', 222);
    final zip = File(p.join(tmp.path, 'backup.zip'));
    await LedgerBackupService(db: source, mediaStore: sourceStore).exportTo(zip);
    final (db, store, _) = await ledgerWithBill(tmp, 'target', 111);
    final service = LedgerBackupService(db: db, mediaStore: store);
    Future<int> amount() async => (await db.select(db.bills).get()).single.amount;

    // 图片目录建不出来。
    await store.iconsDir.delete();
    File(store.iconsDir.path).createSync();
    await expectLater(service.importFile(zip), throwsA(isA<FileSystemException>()));
    expect(await amount(), 111);
    File(store.iconsDir.path).deleteSync();

    // 让临时目录删不掉。
    void lockStaging(int done, int total) {
      final dir = p.join(store.rootDir.path, 'media-restoring', 'locked');
      Directory(p.join(dir, 'child')).createSync(recursive: true);
      Process.runSync('chmod', ['500', dir]);
      locked.add(dir);
    }

    void unlock() {
      for (final dir in locked) {
        Process.runSync('chmod', ['700', dir]);
      }
      locked.clear();
    }

    await db.customStatement(
      """CREATE TRIGGER fail_bill BEFORE INSERT ON bills BEGIN SELECT RAISE(ABORT,'写不进去'); END""",
    );
    await expectLater(
      service.importFile(zip, onProgress: lockStaging),
      throwsA(predicate((e) => '$e'.contains('写不进去'))),
    );
    expect(await amount(), 111);
    unlock();

    await db.customStatement('DROP TRIGGER fail_bill');
    await service.importFile(zip, onProgress: lockStaging);
    expect(await amount(), 222);
    expect(locked, isNotEmpty);
  }, skip: Platform.isWindows ? '靠 chmod 让目录删不掉' : false);
}

/// 流式校验正常，ZIP 编码器再次打开文件时失败。
class _FailZipRead extends Fake implements File {
  _FailZipRead(this.file);
  final File file;

  @override
  Future<bool> exists() => file.exists();
  @override
  Stream<List<int>> openRead([int? start, int? end]) => file.openRead(start, end);
  @override
  RandomAccessFile openSync({FileMode mode = FileMode.read}) => throw const FileSystemException('模拟打包失败');
  @override
  Future<FileSystemEntity> delete({bool recursive = false}) => file.delete(recursive: recursive);
}

/// 读完附件记录后插一脚。
class _AfterAttachmentsRead extends QueryInterceptor {
  void Function()? action;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final rows = await super.runSelect(executor, statement, args);
    if (statement.contains('FROM attachments')) {
      final run = action;
      action = null;
      run?.call();
    }
    return rows;
  }
}
