// 网盘备份：加密、只传一次、换一部手机凭恢复码恢复。
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:chengtuan_ledger/ai/ai_preferences.dart';
import 'package:chengtuan_ledger/data/backup/ledger_backup.dart';
import 'package:chengtuan_ledger/data/cloud_backup/backup_crypto.dart';
import 'package:chengtuan_ledger/data/cloud_backup/cloud_backup.dart';
import 'package:chengtuan_ledger/data/cloud_backup/cloud_backup_controller.dart';
import 'package:chengtuan_ledger/data/cloud_backup/webdav_client.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_storage.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/repositories/attachment_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/savings_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/sync/sync_engine.dart';
import 'package:chengtuan_ledger/sync/sync_models.dart';

import 'fake_webdav.dart';

class _Phone {
  _Phone(this.db, this.store);
  final AppDatabase db;
  final MediaStore store;

  static Future<_Phone> create(Directory tmp, String name, {bool seed = true}) async {
    final store = MediaStore(Directory(p.join(tmp.path, name)));
    await store.ensureDirectories();
    final db = AppDatabase(NativeDatabase.memory(), deviceId: name);
    addTearDown(db.close);
    if (seed) await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    return _Phone(db, store);
  }

  /// 记一笔带图的账；[keepOriginal] 为假表示原图在别的手机上，这里只有缩略图。
  Future<String> bill(String title, int cents, {bool keepOriginal = true}) async {
    final ledger = (await db.select(db.ledgers).get()).first;
    final id = await BillRepository(db).createBill(
      ledgerId: ledger.id,
      type: BillType.expense,
      amountCents: cents,
      occurredAt: DateTime(2026, 12, 18, 19, 42),
      title: title,
      account: '微信支付',
    );
    final image = Uint8List.fromList(utf8.encode('原图：$title' * 50));
    final sha = sha256.convert(image).toString();
    final orig = 'media/originals/${sha.substring(0, 2)}/$sha.png';
    final thumb = 'media/thumbs/$sha.jpg';
    if (keepOriginal) {
      await store.originalFile(orig).parent.create(recursive: true);
      await store.originalFile(orig).writeAsBytes(image);
    }
    await store.thumbFile(thumb).writeAsBytes(utf8.encode('缩略图：$title'));
    await AttachmentRepository(db).addAttachment(
      ownerType: AttachmentOwnerType.bill,
      ownerId: id,
      sha256: sha,
      originalPath: orig,
      thumbPath: thumb,
      kind: 'bill',
    );
    return sha;
  }
}

void main() {
  late Directory tmp;
  late FakeWebDav server;
  final key = BackupKey.generate(Random(7));

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('cloud_backup_');
    server = await FakeWebDav.start();
  });
  tearDown(() async {
    await server.close();
    tmp.deleteSync(recursive: true);
  });

  CloudBackup cloud([BackupKey? k]) {
    final dav = WebDavClient(baseUrl: server.url, username: 'u', password: 'p');
    addTearDown(dav.close);
    return CloudBackup(dav: dav, key: k ?? key);
  }

  test('单本信息损坏或缺失仍能选历史快照，其他账本照常显示', () async {
    for (final name in ['早餐', '晚餐']) {
      final phone = await _Phone.create(tmp, name);
      await phone.bill(name, 1200);
      await cloud().backup(db: phone.db, mediaStore: phone.store);
    }
    final info = server.files.keys.firstWhere((k) => k.endsWith('/info.ogb'));
    final healthy = (await cloud().ledgers()).singleWhere((l) => !info.contains(l.uuid));
    final bytes = server.files[info]!;
    server.files[info] = bytes.sublist(0, bytes.length ~/ 2);
    for (final missing in [false, true]) {
      if (missing) server.files.remove(info);
      final found = await cloud().ledgers();
      expect(found.singleWhere((l) => !l.infoUnavailable).uuid, healthy.uuid);
      final fallback = found.singleWhere((l) => l.infoUnavailable);
      expect(info, contains(fallback.uuid));
      final file = File(p.join(tmp.path, 'restore-$missing.zip'));
      await cloud().downloadSnapshot(fallback.uuid, (await cloud().snapshots(fallback.uuid)).first, file);
      expect(ZipDecoder().decodeBytes(file.readAsBytesSync()).findFile('backup.json'), isNotNull);
    }
  });

  test('删除存钱目标后导出只保留仍有引用的图片，共用图片只列一次', () async {
    final a = await _Phone.create(tmp, 'a');
    final db = a.db;
    final shared = await a.bill('早餐', 1200);
    final photo = (await db.select(db.attachments).getSingle());
    final goals = SavingsRepository(db);
    final goal = await goals.createGoal(
      ledgerId: (await db.select(db.ledgers).getSingle()).id, name: '旅行', targetAmountCents: 5000,
    );
    final unique = await a.store.importBytes(File('assets/demo/demo_1.png').readAsBytesSync(),
        extension: '.png', kind: 'savings');
    final repo = AttachmentRepository(db);
    await repo.addAttachments(ownerType: AttachmentOwnerType.savingsGoal, ownerId: goal, items: [
      NewAttachment(sha256: unique.sha256, originalPath: unique.originalPath, thumbPath: unique.thumbPath),
      NewAttachment(sha256: shared, originalPath: photo.originalPath, thumbPath: photo.thumbPath),
    ]);
    final service = LedgerBackupService(db: db, mediaStore: a.store);
    expect((await service.read()).images, hasLength(2));
    await goals.deleteGoal(goal);
    final zip = File(p.join(tmp.path, 'after.zip'));
    await service.exportTo(zip);
    final files = ZipDecoder().decodeBytes(zip.readAsBytesSync());
    expect(files.findFile('originals/${unique.sha256}'), isNull);
    expect(files.findFile('originals/$shared'), isNotNull);
    expect(a.store.originalFile(unique.originalPath).existsSync(), isTrue);
    await cloud().backup(db: db, mediaStore: a.store);
    expect((await cloud().ledgers()).single.images, 1);
  });

  test('上传检查点可重开，重复项不计数，中断后仅重新核对尚未保存的部分', () {
    final store = MediaStore(tmp);
    final state = CloudBackupState.load(store)..enabled = true;
    var writes = 0;
    for (var i = 0; i < 5000; i++) {
      final name = 'o$i';
      state.sizes[name] = 100 + i;
      if (state.markUploaded(name)) writes++;
      expect(state.markUploaded(name), isFalse);
    }
    final reopened = CloudBackupState.load(store);
    expect(reopened.enabled, isTrue);
    expect(reopened.uploaded.length, greaterThanOrEqualTo(5000 - 255));
    expect(reopened.sizes.keys.toSet(), reopened.uploaded);
    expect(writes, lessThan(100));
    state.save();
    expect(CloudBackupState.load(store).uploaded, state.uploaded);
  });

  test('恢复码：抄的时候带空格、横线、小写都认；抄错了解不开', () async {
    expect(key.code, hasLength(20));
    expect(key.shown.split('-'), hasLength(5));
    expect(BackupKey.parse(' ${key.shown.toLowerCase().replaceAll('-', ' ')} ')!.code, key.code);
    expect(BackupKey.parse('${key.code}A'), isNull);
    expect(BackupKey.parse(key.code.replaceRange(0, 1, '0')), isNull, reason: '没有 0 和 1');

    final sealed = await key.seal(utf8.encode('实付 19.90'), 'snapshot');
    expect(utf8.decode(sealed, allowMalformed: true), isNot(contains('19.90')));
    expect(utf8.decode(await key.open(sealed, 'snapshot')), '实付 19.90');
    final other = BackupKey.generate(Random(8));
    await expectLater(other.open(sealed, 'snapshot'), throwsA(isA<BackupCryptoException>()));
    await expectLater(key.open(sealed, 'blob'), throwsA(isA<BackupCryptoException>()), reason: '挪了位置');
    sealed[sealed.length - 20] ^= 1;
    await expectLater(key.open(sealed, 'snapshot'), throwsA(isA<BackupCryptoException>()), reason: '被改过');
    expect(key.name('o', 'abc'), isNot(contains('abc')));
    expect(key.name('o', 'abc'), key.name('o', 'abc'));
    expect(key.name('o', 'abc'), isNot(key.name('t', 'abc')));
  });

  test('旧备份：留最近 7 天每天最后一份，加每个月最后一份，别的文件不碰', () {
    final names = [
      '20261031-080000.ogb',
      '20261130-080000.ogb',
      for (var d = 1; d <= 10; d++) ...[
        '202612${'$d'.padLeft(2, '0')}-080000.ogb',
        '202612${'$d'.padLeft(2, '0')}-200000.ogb',
      ],
      '别人的文件.txt',
      '20261210-200000.ogb.part',
    ];
    final gone = CloudBackup.expired(names);
    final kept = names.where((n) => !gone.contains(n)).toList();
    expect(kept, [
      '20261031-080000.ogb',
      '20261130-080000.ogb',
      for (var d = 4; d <= 10; d++) '202612${'$d'.padLeft(2, '0')}-200000.ogb',
      '别人的文件.txt',
      '20261210-200000.ogb.part',
    ]);
  });

  test('备份后换一部手机恢复：笔数、金额、图片都对；网盘上看不到明文', () async {
    final a = await _Phone.create(tmp, 'a');
    final shas = [await a.bill('手冲咖啡', 1990), await a.bill('三明治', 1500)];
    final away = await a.bill('对方拍的', 800, keepOriginal: false);
    final progress = <CloudProgress>[];
    final state = await cloud().backup(
      db: a.db,
      mediaStore: a.store,
      onProgress: progress.add,
    );
    expect(state.lastOk, isNotNull);
    expect((state.images, state.pending, state.thumbOnly), (3, 0, 1));
    // 进度：账单数据 → 缩略图 → 原图 → 收尾，整体只增不减。
    expect(progress.map((x) => x.stage).toSet().toList(), CloudStage.values);
    expect(progress.first.fraction, isNull);
    expect(progress.where((x) => x.stage == CloudStage.thumbs).first.label('备份'), '正在备份缩略图 0 / 3');
    expect(progress.where((x) => x.stage == CloudStage.originals).last.label('备份'), '正在备份原图 3 / 3');
    final fractions = [for (final x in progress) if (x.fraction != null) x.fraction!];
    expect(fractions, orderedEquals([...fractions]..sort()));
    expect((fractions.first, fractions[3], fractions.last), (0, 0.5, 1));
    // 网盘上：名字和内容里都没有明文。
    final all = server.files.entries.map((e) => '${e.key}\n${latin1.decode(e.value)}').join('\n');
    for (final secret in ['手冲咖啡', 'backup.json', ...shas, '原图']) {
      expect(all, isNot(contains(secret)));
      expect(all, isNot(contains(latin1.decode(utf8.encode(secret)))));
    }
    expect(server.files.keys.where((k) => k.contains('/snapshots/')), hasLength(1));
    expect(server.files.keys.where((k) => k.endsWith('.part')), isEmpty);

    // 没有改动再备份一次：不多传任何东西。
    final puts = server.count('PUT', 'blobs/');
    expect(puts, 5, reason: '3 张缩略图 + 2 张原图');
    await cloud().backup(db: a.db, mediaStore: a.store);
    expect(server.count('PUT', 'blobs/'), puts, reason: '图片没有重传');
    expect(server.files.keys.where((k) => k.contains('/snapshots/')), hasLength(1));
    // 进度记录丢了（重装）：对着网盘核对，也不重传。
    CloudBackupState.fileOf(a.store).deleteSync();
    final blobPuts = server.count('PUT', 'blobs/');
    await cloud().backup(db: a.db, mediaStore: a.store, now: DateTime(2026, 12, 26));
    expect(server.count('PUT', 'blobs/'), blobPuts);

    // 另一部手机：只有网盘账号和恢复码。
    final found = await cloud(BackupKey.parse(key.shown)).ledgers();
    expect(found.single.bills, 3);
    expect(found.single.images, 3);
    final b = await _Phone.create(tmp, 'b', seed: false);
    final zip = File(p.join(tmp.path, 'snapshot.zip'));
    final names = await cloud().snapshots(found.single.uuid);
    await cloud().downloadSnapshot(found.single.uuid, names.first, zip);
    await LedgerBackupService(db: b.db, mediaStore: b.store).importFile(
      zip,
      asNew: const RestoreAsNew(ledgerUuid: 'new-ledger', name: '恢复的账本'),
    );
    final bills = await b.db.select(b.db.bills).get();
    expect(bills.map((x) => x.title), unorderedEquals(['手冲咖啡', '三明治', '对方拍的']));
    expect(bills.fold(0, (s, x) => s + x.amount), 4290);
    expect((await b.db.select(b.db.ledgers).get()).single.uuid, 'new-ledger');

    final images = await cloud().restoreImages(db: b.db, mediaStore: b.store);
    expect((images.missing, images.damaged), (1, 0));
    for (final sha in shas) {
      // 扩展名不在同步数据里，恢复出来统一是 .jpg，内容不变。
      final rel = 'media/originals/${sha.substring(0, 2)}/$sha';
      expect(
        b.store.originalFile('$rel.jpg').readAsBytesSync(),
        a.store.originalFile('$rel.png').readAsBytesSync(),
      );
    }
    expect(utf8.decode(b.store.thumbFile('media/thumbs/$away.jpg').readAsBytesSync()), '缩略图：对方拍的');
    // 再补一次：已经有的不重新下载。
    final gets = server.count('GET', 'blobs/o/');
    await cloud().restoreImages(db: b.db, mediaStore: b.store);
    expect(server.count('GET', 'blobs/o/'), gets + 1, reason: '只有缺的那张再问一次');

    // 恢复出来的账本接着备份：图片和原来共用，不重传。
    final before = server.count('PUT', 'blobs/');
    await cloud().backup(db: b.db, mediaStore: b.store);
    expect(server.count('PUT', 'blobs/'), before);
    expect((await cloud().ledgers()).map((l) => l.name), contains('恢复的账本'));
  });

  test('没连 Wi-Fi 只传账单数据，图片记着下次传；中途限速，下次接着来', () async {
    final a = await _Phone.create(tmp, 'a');
    for (var i = 0; i < 4; i++) {
      await a.bill('账单$i', 100 + i);
    }
    var state = await cloud().backup(db: a.db, mediaStore: a.store, withImages: false);
    expect((state.pending, state.lastOk != null), (4, true));
    expect(server.count('PUT', 'blobs/'), 0);
    expect(server.files.keys.where((k) => k.contains('/snapshots/')), hasLength(1));

    var seen = 0;
    server.fail = (m, path) => m == 'PUT' && path.contains('blobs/o/') && ++seen > 2 ? 503 : null;
    await expectLater(
      cloud().backup(db: a.db, mediaStore: a.store),
      throwsA(isA<WebDavException>().having((e) => e.problem, 'problem', WebDavProblem.busy)),
    );
    expect(CloudBackupState.load(a.store).lastError, contains('限速'));
    server.fail = null;
    final before = server.count('PUT', 'blobs/o/');
    state = await cloud().backup(db: a.db, mediaStore: a.store);
    expect((state.pending, state.lastError), (0, ''));
    expect(server.count('PUT', 'blobs/o/') - before, 2, reason: '传过的两张不重传');
  });

  test('共用这本账的另一部手机看得到备份情况；关掉、恢复成新账本后不再显示', () async {
    // 两部手机同步同一本账：这里用同一个库文件，各自的设备编号不同。
    final file = File(p.join(tmp.path, 'shared.sqlite'));
    AppDatabase open(String device) {
      final db = AppDatabase(NativeDatabase(file), deviceId: device);
      addTearDown(db.close);
      return db;
    }

    final storeA = MediaStore(Directory(p.join(tmp.path, 'a')));
    await storeA.ensureDirectories();
    final dbA = open('phone-a');
    await seedIfNeeded(dbA, now: DateTime(2026, 12, 1));
    final a = _Phone(dbA, storeA);
    await a.bill('早饭', 1200);
    final b = AiPreferencesRepository(open('phone-b'));
    expect(await b.otherBackups(), isEmpty);

    final at = DateTime(2026, 12, 25, 9, 30);
    await cloud().backup(db: a.db, mediaStore: a.store, now: at, who: '小明');
    expect(await AiPreferencesRepository(a.db).otherBackups(), isEmpty, reason: '自己不算「别的手机」');
    var seen = await b.otherBackups();
    expect((seen.single.label, seen.single.at, seen.single.images, seen.single.pending), (
      '小明的手机',
      at,
      1,
      0,
    ));
    expect(seen.single.stale(at.add(const Duration(days: 2))), isFalse);
    expect(seen.single.stale(at.add(const Duration(days: 4))), isTrue);

    // 备份情况不算账本内容：没有新账单，第二天不会再传一份账单数据。
    await cloud().backup(
      db: a.db,
      mediaStore: a.store,
      now: at.add(const Duration(days: 1)),
      who: '',
    );
    expect(server.files.keys.where((k) => k.contains('/snapshots/')), hasLength(1));
    seen = await b.otherBackups();
    expect((seen.single.label, seen.single.at), ('另一部手机', at.add(const Duration(days: 1))));
    // 旧版手机只认 kind = merchant 的记忆，看不到这一条。
    expect(await AiPreferencesRepository(a.db).listMemories(
      ledgerId: (await a.db.select(a.db.ledgers).get()).first.id,
      owner: AiPreferencesRepository.sharedOwner,
    ), isEmpty);

    // 恢复成一本新账本：那是另一本账了，不显示。
    await a.bill('午饭', 2500);
    await cloud().backup(db: a.db, mediaStore: a.store, now: at.add(const Duration(days: 2)), who: '小明');
    final uuid = (await cloud().ledgers()).single.uuid;
    final zip = File(p.join(tmp.path, 'snapshot.zip'));
    await cloud().downloadSnapshot(uuid, (await cloud().snapshots(uuid)).first, zip);
    final c = await _Phone.create(tmp, 'c', seed: false);
    await LedgerBackupService(db: c.db, mediaStore: c.store).importFile(
      zip,
      asNew: const RestoreAsNew(ledgerUuid: 'new-ledger', name: '恢复的账本'),
    );
    expect(await c.db.select(c.db.bills).get(), hasLength(2));
    expect(await AiPreferencesRepository(c.db).otherBackups(), isEmpty);

    // 关掉自动备份：别的手机上不再显示。
    await AiPreferencesRepository(a.db).saveBackupNote(who: '小明', on: false);
    expect(await b.otherBackups(), isEmpty);
  });

  test('账单在别的手机上删了、标签和图片还挂着：备份照样能恢复', () async {
    final a = await _Phone.create(tmp, 'a');
    await a.bill('留下的', 1200);
    await a.bill('别处删掉的', 800);
    final ledger = (await a.db.select(a.db.ledgers).get()).first;
    final tag = await a.db
        .into(a.db.tags)
        .insertReturning(
          TagsCompanion.insert(
            uuid: 'tag-1',
            createdAt: DateTime.now(),
            updatedAt: DateTime.now(),
            ledgerId: ledger.id,
            name: '出差',
          ),
        );
    final gone = (await a.db.select(a.db.bills).get()).firstWhere((x) => x.title == '别处删掉的');
    await a.db
        .into(a.db.billTags)
        .insert(
          BillTagsCompanion.insert(
            uuid: 'bill-tag-1',
            createdAt: DateTime.now(),
            updatedAt: DateTime.now(),
            billId: gone.id,
            tagId: tag.id,
          ),
        );
    // 留下的那笔用着一个分类，这个分类也在别处删掉了。
    final kept = (await a.db.select(a.db.bills).get()).firstWhere((x) => x.title == '留下的');
    final category = (await a.db.select(a.db.categories).get()).last;
    await (a.db.update(a.db.bills)..where((x) => x.id.equals(kept.id))).write(
      BillsCompanion(categoryId: Value(category.id)),
    );
    // 对方只把账单和分类的删除同步了过来。
    final engine = SyncEngine(db: a.db, mediaStore: a.store);
    final at = DateTime.now().toUtc().add(const Duration(minutes: 1)).toIso8601String();
    await engine.applyRemoteRecords([
      for (final record in await engine.exportAllRecords())
        if (record.uuid == gone.uuid || record.uuid == category.uuid)
          SyncRecord.fromJson({
            ...record.toJson(),
            'rev': record.rev + 1,
            'updated_at': at,
            'deleted_at': at,
            'device_id': 'other',
          }),
    ]);
    expect(
      (await a.db.select(a.db.bills).get()).where((x) => x.deletedAt == null).map((x) => x.title),
      ['留下的'],
    );

    await cloud().backup(db: a.db, mediaStore: a.store);
    final found = (await cloud().ledgers()).single;
    expect(found.bills, 1);
    final zip = File(p.join(tmp.path, 'snapshot.zip'));
    await cloud().downloadSnapshot(found.uuid, (await cloud().snapshots(found.uuid)).first, zip);
    final manual = File(p.join(tmp.path, 'manual.zip'));
    await LedgerBackupService(db: a.db, mediaStore: a.store).exportTo(manual);
    // 旧版 App 导出的，里面还带着这些没主的记录。
    final old = File(p.join(tmp.path, 'old.zip'));
    final writer = ZipFileEncoder()..create(old.path);
    writer.addArchiveFile(
      ArchiveFile.string(
        'backup.json',
        jsonEncode({
          'format': LedgerBackupService.format,
          'version': LedgerBackupService.version,
          'records': [for (final r in await engine.exportAllRecords()) r.toJson()],
        }),
      ),
    );
    await writer.close();
    for (final (i, file) in [zip, manual, old].indexed) {
      final b = await _Phone.create(tmp, 'b$i', seed: false);
      await LedgerBackupService(
        db: b.db,
        mediaStore: b.store,
      ).importFile(file, asNew: RestoreAsNew(ledgerUuid: 'new-$i', name: '恢复的'));
      final bill = (await b.db.select(b.db.bills).get()).single;
      expect((bill.title, bill.amount, bill.categoryId), ('留下的', 1200, null));
      expect(await b.db.select(b.db.billTags).get(), isEmpty);
      expect(await b.db.select(b.db.attachments).get(), hasLength(1));
    }
  });

  test('换了网盘、网盘被清空、图片只传了半个：都会重新传，不会空报成功', () async {
    final a = await _Phone.create(tmp, 'a');
    for (var i = 0; i < 3; i++) {
      await a.bill('账单$i', 100 + i);
    }
    int blobs(FakeWebDav s) => s.files.keys.where((k) => k.contains('/blobs/')).length;
    int snapshots(FakeWebDav s) => s.files.keys.where((k) => k.contains('/snapshots/')).length;
    await cloud().backup(db: a.db, mediaStore: a.store);
    expect((snapshots(server), blobs(server)), (1, 6));

    // 账单一点没改，换到另一个网盘、用新的恢复码。
    final other = await FakeWebDav.start();
    addTearDown(other.close);
    final dav = WebDavClient(baseUrl: other.url, username: 'u', password: 'p');
    addTearDown(dav.close);
    final moved = CloudBackup(dav: dav, key: BackupKey.generate(Random(8)));
    await moved.checkKey(); // 连接时就会先写好恢复码的核对文件
    await moved.backup(db: a.db, mediaStore: a.store);
    expect((snapshots(other), blobs(other)), (1, 6));

    // 有人在网盘上把整个文件夹删了。
    other.files.clear();
    other.dirs
      ..clear()
      ..add('');
    await moved.backup(db: a.db, mediaStore: a.store);
    expect((snapshots(other), blobs(other)), (1, 6));

    // 一张图只剩半个，进度里又没记它传完（传到一半被杀掉）。
    final broken = other.files.keys.firstWhere((k) => k.contains('/blobs/o/'));
    final whole = other.files[broken]!;
    other.files[broken] = Uint8List.sublistView(whole, 0, 40);
    CloudBackupState.fileOf(a.store).deleteSync();
    final before = other.count('PUT', '/blobs/');
    await moved.backup(db: a.db, mediaStore: a.store);
    expect(other.files[broken], hasLength(whole.length));
    expect(other.count('PUT', '/blobs/') - before, 1, reason: '只重传坏的那张');

    // 有人单独删了一张图：过一个月会重新核对，补上。
    other.files.remove(broken);
    await moved.backup(db: a.db, mediaStore: a.store, now: DateTime.now().add(const Duration(days: 2)));
    expect(other.files.containsKey(broken), isFalse);
    await moved.backup(db: a.db, mediaStore: a.store, now: DateTime.now().add(const Duration(days: 40)));
    expect(other.files.containsKey(broken), isTrue);
  });

  test('网盘不支持改名就直接传；这个位置不能写入时说清楚', () async {
    final a = await _Phone.create(tmp, 'a');
    await a.bill('早饭', 1200);
    server.fail = (m, path) => m == 'MOVE' ? 405 : null;
    final state = await cloud().backup(db: a.db, mediaStore: a.store);
    expect(state.lastError, '');
    expect(server.files.keys.where((k) => k.contains('/snapshots/')), hasLength(1));
    expect(server.files.keys.where((k) => k.endsWith('.part')), isEmpty);
    expect(await cloud().ledgers(), hasLength(1));

    // 只能看不能写（比如地址填的是 NAS 的根目录）。
    server.fail = (m, path) => m == 'PUT' || m == 'MKCOL' ? 405 : null;
    final dav = WebDavClient(baseUrl: server.url, username: 'u', password: 'p');
    addTearDown(dav.close);
    expect(await dav.list(''), isNotNull);
    await expectLater(
      dav.checkWritable(),
      throwsA(
        isA<WebDavException>()
            .having((e) => e.problem, 'problem', WebDavProblem.readOnly)
            .having((e) => e.message, 'message', allOf(contains('405'), contains('文件夹'))),
      ),
    );
    server.fail = (m, path) => m == 'DELETE' ? 500 : null;
    await dav.checkWritable();
    server.fail = (m, path) => m == 'PROPFIND' ? 500 : null;
    await expectLater(
      dav.list(''),
      throwsA(isA<WebDavException>().having((e) => e.message, 'message', '网盘出错了（看目录时，500）')),
    );
  });

  // 对着真的 WebDAV 服务跑一遍，平时不跑：
  //   CLOUD_BACKUP_DAV=http://127.0.0.1:58765/ CLOUD_BACKUP_DAV_USER=u CLOUD_BACKUP_DAV_PASSWORD=p \
  //     flutter test test/cloud_backup_test.dart
  // 会在那个位置建 orangooo-backup-test/ 并留着，自己删。
  test('真的 WebDAV 服务：备份、再备份、恢复', () async {
    final env = Platform.environment;
    final base = env['CLOUD_BACKUP_DAV']!.replaceAll(RegExp(r'/+$'), '');
    final parent = WebDavClient(
      baseUrl: base,
      username: env['CLOUD_BACKUP_DAV_USER'] ?? '',
      password: env['CLOUD_BACKUP_DAV_PASSWORD'] ?? '',
    );
    await parent.ensureDir('orangooo-backup-test');
    parent.close();
    final dav = WebDavClient(
      baseUrl: '$base/orangooo-backup-test/',
      username: env['CLOUD_BACKUP_DAV_USER'] ?? '',
      password: env['CLOUD_BACKUP_DAV_PASSWORD'] ?? '',
    );
    addTearDown(dav.close);
    final realKey = BackupKey.generate();
    final real = CloudBackup(dav: dav, key: realKey);
    final a = await _Phone.create(tmp, 'a');
    final shas = [for (var i = 0; i < 5; i++) await a.bill('账单 $i', 100 + i)];
    final watch = Stopwatch()..start();
    final today = DateTime.now().toUtc();
    var state = await real.backup(db: a.db, mediaStore: a.store, now: today.subtract(const Duration(days: 1)));
    final previous = state.lastSnapshot;
    expect((state.images, state.pending, state.thumbOnly, state.lastError), (5, 0, 0, ''));
    await a.bill('后来的', 999);
    state = await real.backup(db: a.db, mediaStore: a.store, now: today);
    expect(state.images, 6);
    final ledger = (await real.ledgers()).firstWhere((l) => l.bills == 6);
    final names = await real.snapshots(ledger.uuid);
    expect(names, [state.lastSnapshot, previous]);
    final old = await _Phone.create(tmp, 'old', seed: false);
    final oldZip = File(p.join(tmp.path, 'previous.zip'));
    await real.downloadSnapshot(ledger.uuid, previous, oldZip);
    final historical = await LedgerBackupService(db: old.db, mediaStore: old.store).importFile(
      oldZip,
      asNew: const RestoreAsNew(ledgerUuid: 'restored-previous', name: '旧版'),
    );
    expect(historical.billCount, 5);
    expect((await old.db.select(old.db.bills).get()).map((b) => b.amount), unorderedEquals([100, 101, 102, 103, 104]));

    final b = await _Phone.create(tmp, 'b', seed: false);
    final zip = File(p.join(tmp.path, 'real.zip'));
    await real.downloadSnapshot(ledger.uuid, names.first, zip);
    final latest = await LedgerBackupService(db: b.db, mediaStore: b.store).importFile(
      zip,
      asNew: const RestoreAsNew(ledgerUuid: 'real-restored', name: '恢复的'),
    );
    expect(latest.billCount, 6);
    final images = await real.restoreImages(db: b.db, mediaStore: b.store);
    expect((images.restored, images.missing, images.missingThumbs, images.damaged), (12, 0, 0, 0));
    expect((await b.db.select(b.db.bills).get()).length, 6);
    for (final sha in shas) {
      expect(b.store.originalFile('media/originals/${sha.substring(0, 2)}/$sha.jpg').existsSync(), isTrue);
    }
    // ignore: avoid_print
    print('真实服务用时 ${watch.elapsedMilliseconds} ms');
  }, skip: Platform.environment['CLOUD_BACKUP_DAV'] == null ? '没有给真实服务地址' : false);

  test('什么时候自动备份：每天一次，失败歇一小时，欠着的图片等 Wi-Fi', () {
    final now = DateTime(2026, 12, 25, 12);
    CloudBackupState s({int okHours = -1, int tryMinutes = -1, String error = '', int pending = 0}) =>
        CloudBackupState(File('${tmp.path}/x.json'))
          ..enabled = true
          ..lastOk = okHours < 0 ? null : now.subtract(Duration(hours: okHours))
          ..lastTry = tryMinutes < 0 ? null : now.subtract(Duration(minutes: tryMinutes))
          ..lastError = error
          ..pending = pending;
    bool due(CloudBackupState state, {bool wifi = true}) => cloudBackupDue(state, now, unmetered: wifi);
    expect(due(s()), isTrue, reason: '从没备份过');
    expect(due(s()..enabled = false), isFalse);
    expect(due(s(okHours: 3, tryMinutes: 180)), isFalse);
    expect(due(s(okHours: 21, tryMinutes: 21 * 60)), isTrue);
    expect(due(s(okHours: 30, tryMinutes: 10, error: '连不上')), isFalse, reason: '刚失败过');
    expect(due(s(okHours: 30, tryMinutes: 90, error: '连不上')), isTrue);
    expect(due(s(okHours: 3, tryMinutes: 180, pending: 5)), isTrue, reason: '现在有 Wi-Fi，补图片');
    expect(due(s(okHours: 3, tryMinutes: 180, pending: 5), wifi: false), isFalse);

    CloudBackupStatus status(CloudBackupState state) => CloudBackupStatus(
      config: const CloudBackupConfig(url: 'u', username: 'n', password: 'p', code: 'c'),
      state: state,
    );
    expect(status(s(okHours: 80, error: '连不上')).overdue(now), isTrue);
    expect(status(s(okHours: 80)).overdue(now), isFalse, reason: '没出错，只是没到时间或没打开');
    expect(status(s(okHours: 30, error: '连不上')).overdue(now), isFalse);
    expect(
      status(s(error: '连不上')..enabledAt = now.subtract(const Duration(days: 4))).overdue(now),
      isTrue,
      reason: '开了以后一次都没成功',
    );
    final json = const CloudBackupConfig(url: 'u', username: 'n', password: 'p', code: 'bad').toJson();
    expect(CloudBackupConfig.parse(json), isNull, reason: '恢复码读出来不对就当没设置');
    expect(CloudBackupConfig.parse(null), isNull);
  });

  List<String> snapshotFiles() =>
      server.files.keys.where((k) => k.contains('/snapshots/')).toList()..sort();

  /// 凭网盘上最新一份，恢复到一部空手机。
  Future<_Phone> restoreLatest(String name) async {
    final phone = await _Phone.create(tmp, name, seed: false);
    final uuid = (await cloud().ledgers()).single.uuid;
    final zip = File(p.join(tmp.path, '$name.zip'));
    await cloud().downloadSnapshot(uuid, (await cloud().snapshots(uuid)).first, zip);
    await LedgerBackupService(db: phone.db, mediaStore: phone.store).importFile(
      zip,
      asNew: const RestoreAsNew(ledgerUuid: 'restored', name: '恢复的'),
    );
    return phone;
  }

  test('补图复核：修复等长损坏的原图、图标和空缩略图，完好文件不重下', () async {
    final a = await _Phone.create(tmp, 'a');
    final sha = await a.bill('午饭', 1234);
    await a.bill('晚饭', 2000);
    final iconBytes = Uint8List.fromList([1, 2, 3]);
    final iconPath = await a.store.saveIconPng(iconBytes);
    final category = (await a.db.select(a.db.categories).get()).first;
    await (a.db.update(a.db.categories)..where((c) => c.id.equals(category.id))).write(
      CategoriesCompanion(iconType: const Value('custom'), iconRef: Value(iconPath)),
    );
    await cloud().backup(db: a.db, mediaStore: a.store);
    final original = a.store.originalFile('media/originals/${sha.substring(0, 2)}/$sha.png');
    final thumb = a.store.thumbFile('media/thumbs/$sha.jpg');
    final icon = a.store.iconFile(iconPath);
    final good = original.readAsBytesSync();
    original.writeAsBytesSync(Uint8List(good.length));
    thumb.writeAsBytesSync([]);
    icon.writeAsBytesSync([3, 2, 1]);

    final result = await cloud().restoreImages(db: a.db, mediaStore: a.store);
    expect((result.restored, result.damaged, result.missing), (3, 0, 0));
    expect(original.readAsBytesSync(), good);
    expect(thumb.readAsBytesSync(), utf8.encode('缩略图：午饭'));
    expect(icon.readAsBytesSync(), iconBytes);
    expect((await cloud().restoreImages(db: a.db, mediaStore: a.store)).restored, 0);
    expect(server.count('GET', '/blobs/'), 3);
  });

  test('补图复核：下载第二张原图时中断，重试仅取未完成的一张', () async {
    final a = await _Phone.create(tmp, 'a');
    await a.bill('午饭', 1234);
    await a.bill('晚饭', 2000);
    await cloud().backup(db: a.db, mediaStore: a.store);
    final b = await restoreLatest('b');
    var requests = 0;
    server.fail = (method, path) =>
        method == 'GET' && path.contains('/blobs/o/') && ++requests == 2 ? 503 : null;
    await expectLater(cloud().restoreImages(db: b.db, mediaStore: b.store), throwsA(isA<WebDavException>()));
    server.fail = null;
    final result = await cloud().restoreImages(db: b.db, mediaStore: b.store);
    expect((result.restored, result.damaged, result.missing), (1, 0, 0));
    expect(server.count('GET', '/blobs/o/'), 3);
    expect(server.count('GET', '/blobs/t/'), 2);
    expect((await b.db.select(b.db.bills).get()).map((b) => b.amount), unorderedEquals([1234, 2000]));
  });

  test('补图复核：网盘原图损坏时不覆盖本地文件，网盘修复后能继续补', () async {
    final a = await _Phone.create(tmp, 'a');
    final sha = await a.bill('午饭', 1234);
    await cloud().backup(db: a.db, mediaStore: a.store);
    final path = server.files.keys.singleWhere((p) => p.contains('/blobs/o/'));
    final saved = server.files[path]!;
    final original = a.store.originalFile('media/originals/${sha.substring(0, 2)}/$sha.png');
    final good = original.readAsBytesSync();
    original.writeAsBytesSync([9]);
    server.files[path] = saved.sublist(0, saved.length ~/ 2);
    final failed = await cloud().restoreImages(db: a.db, mediaStore: a.store);
    expect((failed.restored, failed.damaged, failed.missing), (0, 1, 0));
    expect(original.readAsBytesSync(), [9]);
    server.files[path] = saved;
    expect((await cloud().restoreImages(db: a.db, mediaStore: a.store)).restored, 1);
    expect(original.readAsBytesSync(), good);
  });

  test('旧快照进度没有大小时重传一次，网盘不报告大小仍能增量备份', () async {
    final a = await _Phone.create(tmp, 'a');
    await a.bill('午饭', 1234);
    Future<CloudBackupState> run(int day) => cloud().backup(
      db: a.db, mediaStore: a.store, now: DateTime.utc(2026, 12, day),
    );
    await run(18);
    final file = CloudBackupState.fileOf(a.store);
    final old = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>..remove('last_snapshot_bytes');
    file.writeAsStringSync(jsonEncode(old));
    server.reportSizes = false;
    final state = await run(19);
    expect(state.lastSnapshotBytes, server.files[snapshotFiles().last]!.length);
    expect((await run(20)).lastSnapshot, state.lastSnapshot);
    expect(server.count('PUT', '/snapshots/'), 2);
    expect(server.count('PUT', '/blobs/o/'), 1);
    final b = await restoreLatest('b');
    expect((await b.db.select(b.db.bills).getSingle()).amount, 1234);
  });

  test('网盘故障：快照被截断后即使账单没变也重传，下一轮不重复传', () async {
    final a = await _Phone.create(tmp, 'a');
    await a.bill('午饭', 1234);
    Future<CloudBackupState> run(int day) => cloud().backup(
      db: a.db, mediaStore: a.store, now: DateTime.utc(2026, 12, day),
    );
    await run(18);
    final path = snapshotFiles().single;
    final bytes = server.files[path]!;
    server.files[path] = bytes.sublist(0, bytes.length ~/ 2);
    final repaired = await run(19);
    expect(repaired.lastSnapshot, startsWith('20261219-'));
    expect((await run(20)).lastSnapshot, repaired.lastSnapshot);
    expect(server.count('PUT', '/snapshots/'), 2);
    final b = await restoreLatest('b');
    expect((await b.db.select(b.db.bills).getSingle()).amount, 1234);
  });

  test('网盘故障：写入返回成功但只留下半份快照时保留上一份并允许重试', () async {
    final a = await _Phone.create(tmp, 'a');
    await a.bill('午饭', 1234);
    Future<CloudBackupState> run(int hour) => cloud().backup(
      db: a.db, mediaStore: a.store, now: DateTime.utc(2026, 12, 18, hour),
    );
    final first = await run(10);
    final path = snapshotFiles().single;
    final good = server.files[path]!;
    await a.bill('晚饭', 1000);
    server.fail = (method, name) {
      if (method == 'MOVE' && name.contains('/snapshots/')) {
        final bytes = server.files[name]!;
        server.files[name] = bytes.sublist(0, bytes.length ~/ 2);
      }
      return null;
    };
    await expectLater(run(11), throwsA(isA<CloudBackupException>()));
    expect(server.files[path], good);
    final failed = CloudBackupState.load(a.store);
    expect(failed.lastOk, first.lastOk);
    expect(failed.lastError, isNotEmpty);
    expect((await cloud().ledgers()).single.bills, 1);
    server.fail = null;
    expect((await run(12)).lastError, isEmpty);
    final b = await restoreLatest('b');
    expect((await b.db.select(b.db.bills).get()).map((b) => b.amount), unorderedEquals([1234, 1000]));
  });

  test('网盘故障：图片上传期间快照消失不能报成功，重试复用已传图片', () async {
    final a = await _Phone.create(tmp, 'a');
    await a.bill('午饭', 1234);
    server.fail = (method, path) {
      if (method == 'PUT' && path.contains('/blobs/o/')) {
        server.files.remove(snapshotFiles().single);
      }
      return null;
    };
    await expectLater(cloud().backup(db: a.db, mediaStore: a.store), throwsA(isA<CloudBackupException>()));
    expect(CloudBackupState.load(a.store).lastOk, isNull);
    server.fail = null;
    expect((await cloud().backup(db: a.db, mediaStore: a.store)).lastError, isEmpty);
    expect(server.count('PUT', '/blobs/o/'), 1);
    final b = await restoreLatest('b');
    expect((await b.db.select(b.db.bills).getSingle()).amount, 1234);
  });

  test('网盘故障：同秒重试直传失败不能写坏原快照', () async {
    final a = await _Phone.create(tmp, 'a');
    final at = DateTime.utc(2026, 12, 18, 10);
    Future<CloudBackupState> run() => cloud().backup(db: a.db, mediaStore: a.store, now: at);
    await a.bill('午饭', 1234);
    await run();
    final path = snapshotFiles().single;
    final good = server.files[path]!;
    await a.bill('晚饭', 1000);
    server.fail = (method, name) {
      if (method == 'MOVE') return 405;
      if (method == 'PUT' && name.contains('/snapshots/') && name.endsWith('.ogb')) {
        server.files[name] = Uint8List(7);
        return 503;
      }
      return null;
    };
    await expectLater(run(), throwsA(isA<WebDavException>()));
    expect(server.files[path], good);
    server.fail = null;
    expect((await run()).lastSnapshot, '20261218-100002.ogb');
    final b = await restoreLatest('b');
    expect(await b.db.select(b.db.bills).get(), hasLength(2));
  });

  test('网盘故障：上传原图限速时删除取回的临时副本，重试可补传', () async {
    final a = await _Phone.create(tmp, 'a');
    await a.bill('午饭', 1234, keepOriginal: false);
    final temp = File(p.join(tmp.path, 'fetched'));
    Future<CloudBackupState> run() => cloud().backup(
      db: a.db, mediaStore: a.store,
      fetchOriginal: (_) => temp.writeAsBytes(utf8.encode('原图：午饭' * 50)),
    );
    server.fail = (method, path) => method == 'PUT' && path.contains('/blobs/o/') ? 503 : null;
    await expectLater(run(), throwsA(isA<WebDavException>().having((e) => e.problem, 'problem', WebDavProblem.busy)));
    expect(temp.existsSync(), isFalse);
    expect(CloudBackupState.load(a.store).uploaded.where((k) => k.startsWith('o')), isEmpty);
    server.fail = null;
    expect((await run()).thumbOnly, 0);
    expect(temp.existsSync(), isFalse);
    expect(server.count('PUT', '/blobs/o/'), 2);
  });

  test('最新那份账单数据在网盘上没了：旧的还在也要重传', () async {
    final a = await _Phone.create(tmp, 'a');
    await a.bill('橙子的早饭', 111);
    await cloud().backup(db: a.db, mediaStore: a.store, now: DateTime.utc(2026, 12, 19));
    await a.bill('团子的午饭', 222);
    await cloud().backup(db: a.db, mediaStore: a.store, now: DateTime.utc(2026, 12, 20));
    expect(snapshotFiles(), hasLength(2));
    server.files.remove(snapshotFiles().last);

    final state = await cloud().backup(db: a.db, mediaStore: a.store, now: DateTime.utc(2026, 12, 21));
    expect(snapshotFiles(), hasLength(2));
    expect(snapshotFiles().last, endsWith(state.lastSnapshot));
    final b = await restoreLatest('b');
    expect((await b.db.select(b.db.bills).get()).map((x) => x.amount), unorderedEquals([111, 222]));
  });

  test('别的手机时钟快，当天已有更晚的一份：自己刚传的不会被顺手清掉', () async {
    final a = await _Phone.create(tmp, 'a');
    await a.bill('橙子的早饭', 111);
    await cloud().backup(db: a.db, mediaStore: a.store, now: DateTime.utc(2026, 12, 19, 8));
    final other = snapshotFiles().single.replaceFirst('20261219-08', '20261219-23');
    server.files[other] = server.files[snapshotFiles().single]!;
    await a.bill('团子的午饭', 222);
    final state = await cloud().backup(db: a.db, mediaStore: a.store, now: DateTime.utc(2026, 12, 19, 9));
    expect(state.lastSnapshot, startsWith('20261219-09'));
    expect(snapshotFiles().map((k) => k.split('/').last), [state.lastSnapshot, other.split('/').last]);
  });

  test('旧版记下的进度没有文件名：重传一次，之后不再重传', () async {
    final a = await _Phone.create(tmp, 'a');
    await a.bill('橙子的早饭', 111);
    await cloud().backup(db: a.db, mediaStore: a.store, now: DateTime.utc(2026, 12, 19));
    final file = CloudBackupState.fileOf(a.store);
    final old = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>..remove('last_snapshot');
    file.writeAsStringSync(jsonEncode(old));

    await cloud().backup(db: a.db, mediaStore: a.store, now: DateTime.utc(2026, 12, 20));
    expect(snapshotFiles(), hasLength(2));
    await cloud().backup(db: a.db, mediaStore: a.store, now: DateTime.utc(2026, 12, 21));
    expect(snapshotFiles(), hasLength(2));
  });

  test('进度文件读不出来：要说一声；本来就没有的不算', () async {
    final a = await _Phone.create(tmp, 'a');
    expect(CloudBackupState.load(a.store).lastError, '');
    CloudBackupState.fileOf(a.store).writeAsStringSync('{"enabled":');
    final state = CloudBackupState.load(a.store);
    expect(state.enabled, isFalse);
    expect(state.lastError, CloudBackupState.unreadable);
  });

  test('进度文件没写完整：原来那份还在，自动备份不会悄悄关掉', () async {
    final a = await _Phone.create(tmp, 'a');
    CloudBackupState.load(a.store)
      ..enabled = true
      ..save();
    final file = CloudBackupState.fileOf(a.store);
    // 让临时文件写不进去，相当于写到一半停了。
    Directory('${file.path}.tmp').createSync();
    final state = CloudBackupState.load(a.store)..lastError = '连不上';
    expect(state.save, throwsA(isA<FileSystemException>()));
    expect(CloudBackupState.load(a.store).enabled, isTrue);
    expect(CloudBackupState.load(a.store).lastError, '');
  });

  test('传账单数据时删掉了附件：快照和图片清单仍对得上', () async {
    final a = await _Phone.create(tmp, 'a');
    await a.bill('橙子的早饭', 111);
    final attachment = (await a.db.select(a.db.attachments).get()).single;
    server.wait = (m, path) {
      if (m != 'PUT' || !path.contains('/snapshots/')) return null;
      server.wait = null;
      return AttachmentRepository(a.db).removeAttachment(attachment.id);
    };
    final state = await cloud().backup(db: a.db, mediaStore: a.store);
    expect(server.wait, isNull);
    expect((state.images, state.thumbOnly), (1, 0));
    final b = await restoreLatest('b');
    expect((await cloud().restoreImages(db: b.db, mediaStore: b.store)).missing, 0);
  });

  test('原图在传之前被清理掉了：算进缺原图', () async {
    final a = await _Phone.create(tmp, 'a');
    await a.bill('橙子的早饭', 111);
    final attachment = (await a.db.select(a.db.attachments).get()).single;
    server.wait = (m, path) {
      if (m != 'PUT' || !path.contains('/snapshots/')) return null;
      server.wait = null;
      return a.store.originalFile(attachment.originalPath).delete().then((_) {});
    };
    final state = await cloud().backup(db: a.db, mediaStore: a.store);
    expect((state.images, state.thumbOnly, state.pending), (1, 1, 0));
  });

  group('定期核对时认出网盘上坏掉的原图', () {
    String remoteOriginal() => server.files.keys.singleWhere((k) => k.contains('/blobs/o/'));
    final later = DateTime.now().add(const Duration(days: 40));

    Future<(_Phone, String, File)> backedUp() async {
      final a = await _Phone.create(tmp, 'a');
      final sha = await a.bill('橙子的早饭', 111);
      await cloud().backup(db: a.db, mediaStore: a.store);
      final row = (await a.db.select(a.db.attachments).get()).single;
      return (a, sha, a.store.originalFile(row.originalPath));
    }

    test('手机上没有原图：大小不对就向别处要，要不到算缺原图', () async {
      final (a, _, original) = await backedUp();
      final good = original.readAsBytesSync();
      original.deleteSync();
      final path = remoteOriginal();
      server.files[path] = server.files[path]!.sublist(0, 60);
      final missed = await cloud().backup(db: a.db, mediaStore: a.store, now: later);
      expect(missed.thumbOnly, 1);
      expect(missed.uploaded.where((n) => n.startsWith('o')), isEmpty);

      final fetched = File(p.join(tmp.path, 'fetched'));
      final fixed = await cloud().backup(
        db: a.db,
        mediaStore: a.store,
        now: later,
        fetchOriginal: (_) async => fetched..writeAsBytesSync(good),
      );
      expect(fixed.thumbOnly, 0);
      expect(server.files[path], hasLength(good.length + BackupKey.overhead));
    });

    test('旧进度文件没记大小：照常读；连加密开销都不够的才算坏', () async {
      final (a, _, original) = await backedUp();
      original.deleteSync();
      final file = CloudBackupState.fileOf(a.store);
      void forgetSizes() => file.writeAsStringSync(
        jsonEncode((jsonDecode(file.readAsStringSync()) as Map<String, dynamic>)..remove('sizes')),
      );
      forgetSizes();
      expect(CloudBackupState.load(a.store).uploaded, isNotEmpty);
      expect((await cloud().backup(db: a.db, mediaStore: a.store, now: later)).thumbOnly, 0);

      forgetSizes();
      server.files[remoteOriginal()] = Uint8List(12);
      final state = await cloud().backup(
        db: a.db,
        mediaStore: a.store,
        now: later.add(const Duration(days: 40)),
      );
      expect(state.thumbOnly, 1);
    });

    test('手机上的原图坏了：网盘上好的那份不动；网盘上也没有时不传坏的', () async {
      final (a, _, original) = await backedUp();
      original.writeAsBytesSync([1, 2, 3]);
      final path = remoteOriginal();
      final good = server.files[path]!;
      expect((await cloud().backup(db: a.db, mediaStore: a.store, now: later)).thumbOnly, 0);
      expect(server.files[path], good);

      server.files.remove(path);
      final state = await cloud().backup(
        db: a.db,
        mediaStore: a.store,
        now: later.add(const Duration(days: 40)),
      );
      expect(state.thumbOnly, 1);
      expect(server.files.keys.where((k) => k.contains('/blobs/o/')), isEmpty);
    });

    test('换了恢复码或网盘：记下的大小一起清掉', () async {
      final (a, _, _) = await backedUp();
      final state = CloudBackupState.load(a.store);
      expect(state.sizes, isNotEmpty);
      state.forgetUploaded();
      expect(state.sizes, isEmpty);
    });
  });

  test('恢复码不对、账号不对、位置上没有备份，都说得清', () async {
    final a = await _Phone.create(tmp, 'a');
    await cloud().backup(db: a.db, mediaStore: a.store);
    final other = BackupKey.generate(Random(9));
    await expectLater(cloud(other).ledgers(), throwsA(isA<BackupCryptoException>()));
    // 这个位置已经有别的恢复码的备份：不能悄悄混进去。
    await expectLater(
      cloud(other).backup(db: a.db, mediaStore: a.store),
      throwsA(isA<BackupCryptoException>()),
    );
    server.password = '改了';
    await expectLater(
      cloud().ledgers(),
      throwsA(isA<WebDavException>().having((e) => e.problem, 'problem', WebDavProblem.auth)),
    );
    server
      ..password = 'p'
      ..files.clear();
    await expectLater(cloud().ledgers(), throwsA(isA<CloudBackupException>()));
    final gone = WebDavClient(baseUrl: 'http://127.0.0.1:9/', username: 'u', password: 'p');
    addTearDown(gone.close);
    await expectLater(
      gone.list(''),
      throwsA(isA<WebDavException>().having((e) => e.problem, 'problem', WebDavProblem.network)),
    );
  });

  test('删掉第一本账的图片时，自动备份的记录一起删；删别的账本不碰它', () async {
    final support = await Directory.systemTemp.createTemp('delete_media_');
    addTearDown(() => support.delete(recursive: true));
    final first = MediaStore(support);
    CloudBackupState.load(first)
      ..enabled = true
      ..uploaded.add('oabc')
      ..save();

    await deleteMediaFiles(support, 'ledgers/${'a' * 32}');
    expect(CloudBackupState.load(first).enabled, isTrue);

    await deleteMediaFiles(support, '');
    final again = CloudBackupState.load(first);
    expect((again.enabled, again.uploaded.length, again.lastError), (false, 0, ''));
  });
}
