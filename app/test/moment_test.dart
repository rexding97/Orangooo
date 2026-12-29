// 时光记录：本机增删改、经服务器在两部手机间往返、设备直连往返、整库备份。
import 'dart:io';

import 'package:chengtuan_ledger/data/backup/handoff_snapshot.dart';
import 'package:chengtuan_ledger/data/backup/ledger_backup.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart' hide RowVersion;
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/repositories/attachment_repository.dart';
import 'package:chengtuan_ledger/data/repositories/edit_conflict.dart';
import 'package:chengtuan_ledger/data/repositories/moment_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/sync/sync_models.dart';
import 'package:chengtuan_ledger/sync/sync_service.dart';
import 'package:chengtuan_ledger/sync/versions/record_schema.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'p2p_test_helpers.dart';
import 'sync_test_helpers.dart';

const _photo = NewAttachment(
  sha256: '3333333333333333333333333333333333333333333333333333333333333333',
  originalPath: 'media/originals/33/park.jpg',
  thumbPath: 'media/thumbs/park.jpg',
  kind: 'moment',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('本机', () {
    late AppDatabase db;
    late MomentRepository repo;
    late int ledgerId;

    setUp(() async {
      db = AppDatabase(NativeDatabase.memory(), deviceId: 'dev-a');
      await seedIfNeeded(db, now: DateTime(2026, 12, 1));
      repo = MomentRepository(db);
      ledgerId = (await db.select(db.ledgers).getSingle()).id;
    });
    tearDown(() => db.close());

    Future<List<MomentWithImages>> december() =>
        repo.getMoments(start: DateTime(2026, 12), end: DateTime(2027, 1));

    test('文字、心情、图片一样都没有时不能记', () async {
      await expectLater(
        repo.createMoment(ledgerId: ledgerId, occurredAt: DateTime(2026, 12, 20), body: '  '),
        throwsArgumentError,
      );
      expect(await december(), isEmpty);
      // 只有图片也可以。
      await repo.createMoment(
        ledgerId: ledgerId, occurredAt: DateTime(2026, 12, 20), images: const [_photo],
      );
      expect((await december()).single.images.single.sha256, _photo.sha256);
    });

    test('按月读取，新的在前，别的月份不混进来', () async {
      for (final (day, text) in [(5, '带团子打疫苗'), (20, '和橙子去公园'), (20, '晚上吃火锅')]) {
        await repo.createMoment(
          ledgerId: ledgerId, occurredAt: DateTime(2026, 12, day, 10), body: text,
        );
      }
      await repo.createMoment(ledgerId: ledgerId, occurredAt: DateTime(2027, 1, 1), body: '新年');
      expect([for (final m in await december()) m.moment.body], ['晚上吃火锅', '和橙子去公园', '带团子打疫苗']);
    });

    test('编辑期间别处改过就不保存，原内容不被盖掉', () async {
      final id = await repo.createMoment(
        ledgerId: ledgerId, occurredAt: DateTime(2026, 12, 20), body: '和橙子去公园',
      );
      final opened = (await repo.getMoment(id))!;
      await repo.updateMoment(
        id: id, expected: opened, occurredAt: opened.moment.occurredAt,
        title: '', body: '和橙子去公园，看到了晚霞', mood: '开心', imageCount: 0,
      );
      final saved = (await repo.getMoment(id))!.moment;
      expect((saved.body, saved.mood, saved.rev), ('和橙子去公园，看到了晚霞', '开心', opened.moment.rev + 1));
      await expectLater(
        repo.updateMoment(
          id: id, expected: opened, occurredAt: opened.moment.occurredAt,
          title: '', body: '旧表单里的字', mood: '', imageCount: 0,
        ),
        throwsA(isA<EditConflict>()),
      );
      expect((await repo.getMoment(id))!.moment.body, '和橙子去公园，看到了晚霞');
    });

    test('删除连图片一起软删除，账单图片不受影响', () async {
      final billId = (await db.into(db.bills).insert(BillsCompanion.insert(
        uuid: 'bill-1', ledgerId: ledgerId, type: BillType.expense, amount: 1800,
        occurredAt: DateTime(2026, 12, 20), createdAt: DateTime(2026, 12, 20), updatedAt: DateTime(2026, 12, 20),
      )));
      final images = AttachmentRepository(db);
      await images.addAttachments(ownerType: AttachmentOwnerType.bill, ownerId: billId, items: const [_photo]);
      final id = await repo.createMoment(
        ledgerId: ledgerId, occurredAt: DateTime(2026, 12, 20), body: '野餐', images: const [_photo],
      );
      await repo.deleteMoment(id);
      expect(await december(), isEmpty);
      expect(await images.getAttachments(AttachmentOwnerType.moment, id), isEmpty);
      expect(await images.getAttachments(AttachmentOwnerType.bill, billId), hasLength(1));
      // 行还在，带着删除时间，另一部手机才知道要删。
      final row = await db.customSelect('SELECT deleted_at FROM moments').getSingle();
      expect(row.data['deleted_at'], isNotNull);
    });
  });

  test('服务器同步：一部手机记的时光和图片，另一部登录后能看到；改和删也跟过去', () async {
    final backend = FakeSyncBackend();
    final a = await createTestDevice(backend, 'A');
    addTearDown(a.dispose);
    await a.service.login(serverUrl: 'https://ledger.test', username: 'demo', password: 'demo-pass');
    final ledger = await a.db.select(a.db.ledgers).getSingle();
    final member = (await a.db.select(a.db.members).get()).first;
    final repoA = MomentRepository(a.db);
    final id = await repoA.createMoment(
      ledgerId: ledger.id, memberId: member.id, occurredAt: DateTime(2026, 12, 20, 15),
      title: '周六植物园', body: '带团子看了大熊猫', mood: '开心', images: const [_photo],
    );
    await a.service.syncNow();
    expect(a.service.pendingCount, 0);

    final sent = backend.recordsForTable('moments').single;
    expect(sent.data, containsPair('ledger_uuid', 'ledger-home'));
    expect(sent.data, containsPair('member_uuid', member.uuid));
    expect(sent.data, containsPair('kind', 'note'));
    final image = backend.recordsForTable('attachments').single;
    expect((image.data['owner_type'], image.data['owner_uuid']), ('moment', sent.uuid));

    final b = await createTestDevice(backend, 'B');
    addTearDown(b.dispose);
    await b.service.login(serverUrl: 'https://ledger.test', username: 'xiaotuan', password: 'tt-pass');
    final repoB = MomentRepository(b.db);
    Future<List<MomentWithImages>> onB() =>
        repoB.getMoments(start: DateTime(2026, 12), end: DateTime(2027, 1));
    final got = (await onB()).single;
    expect((got.moment.uuid, got.moment.title, got.moment.body, got.moment.mood),
        (sent.uuid, '周六植物园', '带团子看了大熊猫', '开心'));
    expect(got.moment.occurredAt, DateTime(2026, 12, 20, 15));
    expect(got.images.single.sha256, _photo.sha256);
    expect(got.images.single.ownerType, AttachmentOwnerType.moment);
    final memberOnB = await (b.db.select(b.db.members)..where((m) => m.id.equals(got.moment.memberId!)))
        .getSingle();
    expect(memberOnB.uuid, member.uuid);

    // 另一部手机改了字，原来那部同步后看到新内容。
    await repoB.updateMoment(
      id: got.moment.id, expected: got, occurredAt: got.moment.occurredAt,
      title: got.moment.title, body: '带团子看了大熊猫，还喂了小鹿', mood: '开心', imageCount: 1,
    );
    await b.service.syncNow();
    await a.service.syncNow();
    expect((await repoA.getMoment(id))!.moment.body, '带团子看了大熊猫，还喂了小鹿');

    await repoA.deleteMoment(id);
    await a.service.syncNow();
    await b.service.syncNow();
    expect(await onB(), isEmpty);
    expect(await AttachmentRepository(b.db).getAttachments(AttachmentOwnerType.moment, got.moment.id), isEmpty);
    expect(b.service.state, SyncState.idle);
  });

  test('服务器还是旧版、不认识时光：账单照常同步，时光先留在本机，服务器更新后自动补传', () async {
    final backend = FakeSyncBackend()..unknownTables = {'moments'};
    final a = await createTestDevice(backend, 'A');
    addTearDown(a.dispose);
    await a.service.login(serverUrl: 'https://ledger.test', username: 'demo', password: 'demo-pass');
    final ledger = await a.db.select(a.db.ledgers).getSingle();
    await a.db.into(a.db.bills).insert(BillsCompanion.insert(
      uuid: 'bill-1', ledgerId: ledger.id, type: BillType.expense, amount: 1800,
      occurredAt: DateTime(2026, 12, 20), createdAt: DateTime(2026, 12, 20), updatedAt: DateTime(2026, 12, 20),
    ));
    await MomentRepository(a.db).createMoment(
      ledgerId: ledger.id, occurredAt: DateTime(2026, 12, 20), body: '野餐', images: const [_photo],
    );
    final before = backend.pushCalls;
    await a.service.syncNow();
    await pumpEventQueue();
    expect(a.service.state, SyncState.idle);
    expect(backend.recordsForTable('bills').map((r) => r.uuid), contains('bill-1'));
    expect(backend.recordsForTable('moments'), isEmpty);
    // 挂在时光上的图片也不能先上去，否则另一部手机会收到没有主人的图。
    expect(backend.recordsForTable('attachments'), isEmpty);
    expect(a.service.lastError, contains('时光'));
    expect(a.service.pendingCount, 2);
    // 留在队列里的时光不能让它一遍遍重试。
    expect(backend.pushCalls - before, lessThanOrEqualTo(3));

    backend.unknownTables = {};
    await a.service.syncNow();
    expect(backend.recordsForTable('moments'), hasLength(1));
    expect(backend.recordsForTable('attachments'), hasLength(1));
    expect(a.service.pendingCount, 0);
    expect(a.service.lastError, isNull);
  });

  test('设备直连：时光和图片互传后两边逐字段一致，删除也传过去', () async {
    final a = await P2pDevice.open('a', seeded: true);
    final b = await P2pDevice.open('b');
    addTearDown(a.db.close);
    addTearDown(b.db.close);
    await settle([a, b]);

    final ledger = await a.db.select(a.db.ledgers).getSingle();
    final member = (await a.db.select(a.db.members).get()).first;
    final repoA = MomentRepository(a.db);
    final id = await repoA.createMoment(
      ledgerId: ledger.id, memberId: member.id, occurredAt: DateTime(2026, 12, 20, 15),
      body: '带团子看了大熊猫', images: const [_photo],
    );
    await settle([a, b]);
    expect(await b.snapshot(), await a.snapshot());
    final onB = (await MomentRepository(b.db)
        .getMoments(start: DateTime(2026, 12), end: DateTime(2027, 1))).single;
    expect(onB.moment.body, '带团子看了大熊猫');
    expect(onB.images.single.sha256, _photo.sha256);

    await repoA.deleteMoment(id);
    await settle([a, b]);
    expect(await b.snapshot(), await a.snapshot());
    expect(await MomentRepository(b.db).getMoments(start: DateTime(2026, 12), end: DateTime(2027, 1)), isEmpty);
    expect(await b.conflicts(), isEmpty);
  });

  test('对端发来的时光记录过字段白名单：多余字段丢掉，缺字段拒收', () async {
    final a = await P2pDevice.open('a', seeded: true);
    addTearDown(a.db.close);
    final ledger = await a.db.select(a.db.ledgers).getSingle();
    await MomentRepository(a.db).createMoment(
      ledgerId: ledger.id, occurredAt: DateTime(2026, 12, 20), body: '野餐',
    );
    final uuid = (await a.db.select(a.db.moments).getSingle()).uuid;
    final record = (await a.engine.exportRows([('moments', uuid)])).values.single;
    SyncRecord withData(Map<String, dynamic> data) => SyncRecord(
      table: record.table, uuid: record.uuid, rev: record.rev, updatedAt: record.updatedAt,
      deviceId: record.deviceId, deletedAt: record.deletedAt, data: data,
    );
    final clean = RecordSchema.normalize(withData({...record.data, 'evil': 'x'}));
    expect(clean.data.keys, isNot(contains('evil')));
    expect(clean.data['kind'], 'note');
    expect(
      () => RecordSchema.normalize(withData({...record.data}..remove('occurred_at'))),
      throwsFormatException,
    );
  });

  test('整库导出带上时光记录，供备份使用', () async {
    final a = await P2pDevice.open('a', seeded: true);
    addTearDown(a.db.close);
    final ledger = await a.db.select(a.db.ledgers).getSingle();
    await MomentRepository(a.db).createMoment(
      ledgerId: ledger.id, occurredAt: DateTime(2026, 12, 20), body: '野餐', images: const [_photo],
    );
    final records = await a.engine.exportAllRecords();
    final moment = records.singleWhere((r) => r.table == 'moments');
    final image = records.singleWhere((r) => r.table == 'attachments');
    expect(image.data['owner_uuid'], moment.uuid);
    // 图片排在它挂的那条后面，恢复时才写得进去。
    expect(records.indexOf(image), greaterThan(records.indexOf(moment)));
    expect(RecordSchema.dropDangling(records), contains(image));
  });

  test('备份文件带着时光记录：在另一部手机上恢复后还在', () async {
    final backend = FakeSyncBackend();
    final a = await createTestDevice(backend, 'A');
    final b = await createTestDevice(backend, 'B');
    addTearDown(a.dispose);
    addTearDown(b.dispose);
    final ledger = await a.db.select(a.db.ledgers).getSingle();
    await MomentRepository(a.db).createMoment(
      ledgerId: ledger.id, occurredAt: DateTime(2026, 12, 20, 15), title: '周六植物园', body: '带团子看了大熊猫',
    );
    final file = File('${a.dir.path}/backup.zip');
    await LedgerBackupService(db: a.db, mediaStore: a.store).exportTo(file, includeImages: false);
    await LedgerBackupService(db: b.db, mediaStore: b.store).importFile(file);
    final restored = (await MomentRepository(b.db)
        .getMoments(start: DateTime(2026, 12), end: DateTime(2027, 1))).single.moment;
    expect((restored.title, restored.body, restored.occurredAt),
        ('周六植物园', '带团子看了大熊猫', DateTime(2026, 12, 20, 15)));
  });

  test('同机交接的快照带不走时光：账本里有时光记录时拒绝交出，不悄悄丢下', () async {
    final a = await createTestDevice(FakeSyncBackend(), 'A');
    addTearDown(a.dispose);
    // 没有时光记录时这本账本来交得出去，下面的拒绝才说明问题。
    final first = await a.dir.createTemp('handoff');
    await first.delete();
    await HandoffSnapshot.export(a.db, a.store, first);
    final ledger = await a.db.select(a.db.ledgers).getSingle();
    await MomentRepository(a.db).createMoment(
      ledgerId: ledger.id, occurredAt: DateTime(2026, 12, 20), body: '野餐',
    );
    final second = await a.dir.createTemp('handoff');
    await second.delete();
    await expectLater(
      HandoffSnapshot.export(a.db, a.store, second),
      throwsA(isA<FormatException>().having((e) => e.message, 'message', contains('带不走'))),
    );
  });
}
