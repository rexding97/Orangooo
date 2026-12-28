import 'dart:convert';
import 'dart:io';

import 'package:chengtuan_ledger/data/backup/handoff_snapshot.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/repositories/attachment_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:uuid/uuid.dart';

void main() {
  late AppDatabase db, target;
  late MediaStore source, dest;
  late Directory temp, snapshot;
  late int bill, ledger;
  final now = DateTime(2026, 12, 27);

  Future<int> create() => BillRepository(db).createBill(
    ledgerId: ledger,
    type: BillType.expense,
    amountCents: 1250,
    occurredAt: now,
  );

  setUp(() async {
    final previous = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    addTearDown(
      () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = previous,
    );
    temp = await Directory.systemTemp.createTemp('snapshot_test_');
    addTearDown(() => temp.delete(recursive: true));
    snapshot = Directory('${temp.path}/snapshot');
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'old-device');
    target = AppDatabase(
      NativeDatabase.memory(),
      deviceId: 'new-device',
      localId: 'new-book',
    );
    addTearDown(db.close);
    addTearDown(target.close);
    source = MediaStore(Directory('${temp.path}/source'));
    dest = MediaStore(Directory('${temp.path}/dest'));
    await source.ensureDirectories();
    await seedIfNeeded(db, now: now);
    ledger = (await db.select(db.ledgers).getSingle()).id;
    bill = await create();
  });

  Future<Map<String, dynamic>> export() =>
      HandoffSnapshot.export(db, source, snapshot);
  Future<Map<String, dynamic>> restore() =>
      HandoffSnapshot.restore(target, dest, snapshot);

  Future<File> linkImage() async {
    final sha = sha256.convert([1, 2, 3]).toString();
    final path = 'media/originals/${sha.substring(0, 2)}/$sha.png';
    await AttachmentRepository(db).addAttachment(
      ownerType: AttachmentOwnerType.bill,
      ownerId: bill,
      sha256: sha,
      originalPath: path,
      thumbPath: 'media/thumbs/$sha.jpg',
      kind: 'bill',
    );
    final file = source.originalFile(path);
    await file.parent.create(recursive: true);
    return file;
  }

  test('多页数据保留删除记录、主键高水位、直连版本和队列，不携带登录信息', () async {
    await db.transaction(() async {
      for (var i = 0; i < 130; i++) {
        await create();
      }
    });
    await db.customStatement('UPDATE bills SET deleted_at=10 WHERE id=2');
    await db.customStatement('DELETE FROM bills WHERE id=131');
    await db.customStatement(
      "DELETE FROM sync_outbox WHERE table_name='bills' AND row_uuid=(SELECT uuid FROM bills WHERE id=1)",
    );
    await db.customStatement(
      "INSERT INTO sync_meta(key,value) VALUES ('token','discard-this'),('sync_mode','p2p'),('p2p_member_uuid','member'),('p2p_root_device','other')",
    );
    await db.customStatement(
      "INSERT INTO row_versions SELECT 'bills',uuid,0,'clock','{}',42 FROM bills WHERE id=1",
    );
    await db.customStatement(
      "INSERT INTO p2p_clock VALUES (1,'replica',12,1,42)",
    );
    final before = await export();
    expect(before['bills'], 129);
    expect(before['netCents'], -129 * 1250);
    expect(
      await File('${snapshot.path}/rows.jsonl').readAsString(),
      isNot(contains('discard-this')),
    );
    expect(await restore(), before);
    expect(
      await target.select(target.syncMeta).get(),
      unorderedEquals(
        (await db.select(db.syncMeta).get()).where((m) => m.key != 'token'),
      ),
    );
    expect(
      await target.select(target.syncOutbox).get(),
      unorderedEquals(await db.select(db.syncOutbox).get()),
    );
    expect(await target.select(target.syncTombstones).get(), isNotEmpty);
    expect((await target.select(target.rowVersions).getSingle()).seq, 42);
    expect(
      (await target.select(target.p2pClock).getSingle()).replicaId,
      'replica',
    );
    expect(
      (await target
              .customSelect(
                "SELECT seq FROM sqlite_sequence WHERE name='bills'",
              )
              .getSingle())
          .read<int>('seq'),
      131,
    );
    await expectLater(restore(), throwsStateError);
  });

  test('旧草稿使用原设备编号，改写路径，历史卡片不能再执行或撤销', () async {
    final dir = await Directory('${source.rootDir.path}/ai_drafts/100')
        .create(recursive: true);
    final image = await File('${dir.path}/0.png').writeAsBytes([4, 5]);
    final draft = await File('${dir.path}/draft.json').writeAsString(
      jsonEncode({
        'localId': 'main',
        'images': [image.path],
        'drafts': [
          {'amount': 30},
          {'id': 'existing', 'refund_of': 0},
        ],
      }),
    );
    await db.customStatement('INSERT INTO assistant_messages VALUES (1,?)', [
      jsonEncode({
        'actions': [
          {
            'status': 'pending',
            'preview': {'can_undo': true},
          },
        ],
      }),
    ]);
    expect((await export())['drafts'], 1);
    await restore();
    expect(await draft.readAsString(), contains(image.path));
    final saved = jsonDecode(
      await File('${dest.rootDir.path}/ai_drafts/100/draft.json')
          .readAsString(),
    );
    expect(saved['images'], ['0.png']);
    expect(saved['localId'], 'new-book');
    expect(
      saved['drafts'][0]['id'],
      const Uuid().v5(
        'b3f0c9a4-5d1e-4c7b-9a62-8e4f1d2c7a90',
        'old-device|100|0',
      ),
    );
    expect(saved['drafts'][1], {'id': 'existing', 'refund_of': 0});
    final card = jsonDecode(
      (await target.select(target.assistantMessages).getSingle()).bodyJson,
    )['actions'][0];
    expect(card['status'], 'cancelled');
    expect(card['preview']['can_undo'], false);
    await target.customStatement(
      "INSERT INTO sync_meta VALUES ('handoff_pending','server'),('handoff_device_id','old-device')",
    );
    await HandoffSnapshot.verifyRestored(target, dest, snapshot);
    await File('${dest.rootDir.path}/ai_drafts/100/draft.json')
        .writeAsString('{}');
    await expectLater(
      HandoffSnapshot.verifyRestored(target, dest, snapshot),
      throwsFormatException,
    );
  });

  test('源图完好，传输后文件损坏，回滚数据及已落盘文件，修复后可重试', () async {
    final file = await linkImage();
    await file.writeAsBytes([1, 2, 3]);
    expect((await export())['originals'], 1);
    final blob =
        await Directory('${snapshot.path}/files').list().single as File;
    await blob.writeAsBytes([0]);
    await expectLater(restore(), throwsFormatException);
    expect(await target.select(target.ledgers).get(), isEmpty);
    expect(
      await dest.rootDir.list(recursive: true).where((e) => e is File).toList(),
      isEmpty,
    );
    await blob.writeAsBytes([1, 2, 3]);
    expect((await restore())['originals'], 1);
  });

  test('待上传原图不能缺失，已同步的远端引用标记为待核对', () async {
    await db.customStatement(
      "INSERT INTO sync_meta VALUES ('sync_mode','server')",
    );
    await linkImage();
    await expectLater(export(), throwsFormatException);
    await db.customStatement(
      "DELETE FROM sync_outbox WHERE table_name='attachments'",
    );
    snapshot = Directory('${temp.path}/retry');
    expect((await export())['missing'], 1);
    expect((await restore())['missing'], 1);
  });

  test('截断的账本拒绝写入', () async {
    await export();
    await File('${snapshot.path}/rows.jsonl').writeAsString('[');
    await expectLater(restore(), throwsFormatException);
    expect(await target.select(target.ledgers).get(), isEmpty);
  });

  test('缺少草稿截图时保留源文件，拒绝交接', () async {
    final dir = await Directory('${source.rootDir.path}/ai_drafts/200')
        .create(recursive: true);
    final draft = await File('${dir.path}/draft.json')
        .writeAsString('{"pending":true,"images":["0.png"]}');
    await expectLater(export(), throwsFormatException);
    expect(await draft.exists(), isTrue);
  });

  test('暂存数据库关闭重开后检查内容，即使总额不变也能发现异常', () async {
    await export();
    final path = File('${temp.path}/staging.sqlite');
    final first = AppDatabase(NativeDatabase(path));
    try {
      await HandoffSnapshot.restore(first, dest, snapshot);
    } finally {
      await first.close();
    }
    final reopened = AppDatabase(NativeDatabase(path));
    addTearDown(reopened.close);
    await HandoffSnapshot.verifyRestored(reopened, dest, snapshot);
    await reopened.customStatement("UPDATE bills SET title='changed'");
    await expectLater(
      HandoffSnapshot.verifyRestored(reopened, dest, snapshot),
      throwsFormatException,
    );
  });

  test('已软删除图片可缺原图，仍保留历史行', () async {
    await linkImage();
    await db.customStatement("UPDATE attachments SET deleted_at=42");
    expect((await export())['missing'], 0);
    await restore();
    expect(
      (await target.select(target.attachments).getSingle()).deletedAt,
      isNotNull,
    );
  });

  test('归档的旧直连账本保留搬走标记', () async {
    await db.customStatement("INSERT INTO sync_meta VALUES ('p2p_moved','{}')");
    await export();
    await restore();
    final moved = await (target.select(
      target.syncMeta,
    )..where((m) => m.key.equals('p2p_moved'))).getSingle();
    expect(moved.value, '{}');
  });

  test('孤立的待发队列项阻止交接，检查不会删除源记录', () async {
    await db.customStatement(
      "INSERT INTO sync_outbox VALUES ('bills','orphan')",
    );
    await expectLater(export(), throwsFormatException);
    expect(
      await db
          .customSelect("SELECT 1 FROM sync_outbox WHERE row_uuid='orphan'")
          .get(),
      hasLength(1),
    );
  });

  test('同名目标文件已存在时回滚数据库，保留原文件', () async {
    final image = await linkImage();
    await image.writeAsBytes([1, 2, 3]);
    await export();
    final row = await db.select(db.attachments).getSingle();
    final existing = dest.originalFile(row.originalPath);
    await existing.parent.create(recursive: true);
    await existing.writeAsBytes([9]);
    await expectLater(restore(), throwsA(isA<FileSystemException>()));
    expect(await existing.readAsBytes(), [9]);
    expect(await target.select(target.ledgers).get(), isEmpty);
  });
}
