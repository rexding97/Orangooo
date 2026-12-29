// 时光记录：本机增删改、经服务器在两部手机间往返、设备直连往返、整库备份。
import 'dart:io';

import 'package:chengtuan_ledger/data/backup/handoff_snapshot.dart';
import 'package:chengtuan_ledger/data/backup/ledger_backup.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart' hide RowVersion;
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/repositories/attachment_repository.dart';
import 'package:chengtuan_ledger/data/repositories/edit_conflict.dart';
import 'package:chengtuan_ledger/data/repositories/event_repository.dart';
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

  group('收藏、往年今日和一件事', () {
    late AppDatabase db;
    late MomentRepository repo;
    late EventRepository events;
    late int ledgerId;

    setUp(() async {
      db = AppDatabase(NativeDatabase.memory(), deviceId: 'dev-a');
      await seedIfNeeded(db, now: DateTime(2026, 12, 1));
      repo = MomentRepository(db);
      events = EventRepository(db);
      ledgerId = (await db.select(db.ledgers).getSingle()).id;
    });
    tearDown(() => db.close());

    Future<String> bill(String uuid, int cents, DateTime at) async {
      await db.into(db.bills).insert(BillsCompanion.insert(
        uuid: uuid, ledgerId: ledgerId, type: BillType.expense, amount: cents,
        occurredAt: at, createdAt: at, updatedAt: at,
      ));
      return uuid;
    }

    Future<String> moment(String body, DateTime at, {String kind = MomentRepository.note}) async {
      final id = await repo.createMoment(ledgerId: ledgerId, occurredAt: at, body: body, kind: kind);
      return (await repo.getMoment(id))!.moment.uuid;
    }

    test('收藏和时光分开放：时间线里没有收藏，收藏里没有时光，搜索两边都找', () async {
      await moment('带团子去公园', DateTime(2026, 12, 20));
      await moment('成都三日攻略', DateTime(2026, 12, 21), kind: MomentRepository.collect);
      expect([for (final m in await repo.getMoments()) m.moment.body], ['带团子去公园']);
      expect([for (final m in await repo.getMoments(kind: MomentRepository.collect)) m.moment.body], ['成都三日攻略']);
      expect(await repo.findMoments('成都'), hasLength(1));
      expect(await repo.findMoments('团子'), hasLength(1));
    });

    test('往年今日：只找往年同月同日写过的，今年的和别的日子不算', () async {
      await moment('去年的今天', DateTime(2025, 12, 30, 9));
      await moment('前年的今天', DateTime(2024, 12, 30, 21));
      await moment('去年的昨天', DateTime(2025, 12, 29, 23));
      await moment('今年的今天', DateTime(2026, 12, 30, 8));
      final found = await repo.getOnThisDay(DateTime(2026, 12, 30, 15));
      expect([for (final m in found) m.moment.body], ['去年的今天', '前年的今天']);
      // 平年没有 2 月 29 日，不拿 3 月 1 日充数。
      await moment('闰日', DateTime(2024, 2, 29));
      await moment('三月一日', DateTime(2025, 3, 1));
      expect([for (final m in await repo.getOnThisDay(DateTime(2028, 2, 29))) m.moment.body], ['闰日']);
    });

    test('把账单和时光圈成一件事：明细各自保留，合计只算圈进来的支出', () async {
      final taxi = await bill('taxi', 3200, DateTime(2026, 12, 19, 9));
      final lunch = await bill('lunch', 16800, DateTime(2026, 12, 19, 12));
      await bill('other', 9900, DateTime(2026, 12, 19, 20));
      final note = await moment('带团子看了大熊猫', DateTime(2026, 12, 19, 15));
      final id = await events.createEvent(ledgerId: ledgerId, name: '周六动物园');
      await events.attach(id, billUuids: [taxi, lunch], momentUuids: [note]);
      // 再圈一次同样的，不会多出一份。
      await events.attach(id, billUuids: [taxi]);

      final detail = (await events.getEvent(id))!;
      expect(detail.event.title, '周六动物园');
      expect([for (final b in detail.bills) b.bill.uuid], ['lunch', 'taxi']);
      expect(detail.moments.single.moment.body, '带团子看了大熊猫');
      expect(detail.spentCents, 20000);
      expect(detail.range, (DateTime(2026, 12, 19, 9), DateTime(2026, 12, 19, 15)));
      // 这件事和它的关联不出现在时间线里，原账单一笔没少。
      expect([for (final m in await repo.getMoments()) m.moment.body], ['带团子看了大熊猫']);
      expect(await db.select(db.bills).get(), hasLength(3));

      await events.detach(id, billUuid: lunch);
      expect((await events.getEvent(id))!.spentCents, 3200);
      // 移出去又圈回来，还是原来那条关联，不留下两条。
      await events.attach(id, billUuids: [lunch]);
      expect((await events.getEvent(id))!.spentCents, 20000);
      final links = await db.customSelect("SELECT COUNT(*) AS c FROM moments WHERE kind = 'link'").getSingle();
      expect(links.data['c'], 3);
    });

    test('圈进来的账单后来删了就不再算；拆掉这件事，账单和时光都还在', () async {
      final taxi = await bill('taxi', 3200, DateTime(2026, 12, 19, 9));
      final note = await moment('带团子看了大熊猫', DateTime(2026, 12, 19, 15));
      final id = await events.createEvent(ledgerId: ledgerId, name: '周六动物园');
      await events.attach(id, billUuids: [taxi], momentUuids: [note]);
      await db.customStatement("UPDATE bills SET deleted_at = 1 WHERE uuid = 'taxi'");
      expect((await events.getEvent(id))!.bills, isEmpty);
      await db.customStatement("UPDATE bills SET deleted_at = NULL WHERE uuid = 'taxi'");

      await events.deleteEvent(id);
      expect(await events.getEvents(), isEmpty);
      expect(await events.getEvent(id), isNull);
      expect([for (final m in await repo.getMoments()) m.moment.body], ['带团子看了大熊猫']);
      expect((await db.customSelect('SELECT deleted_at FROM bills').getSingle()).data['deleted_at'], isNull);
      await expectLater(events.createEvent(ledgerId: ledgerId, name: '  '), throwsArgumentError);
    });

    test('两部手机各自把同一笔账单圈进同一件事，算出来的是同一条关联', () {
      expect(EventRepository.linkUuid('e1', 'bill', 'b1'), EventRepository.linkUuid('e1', 'bill', 'b1'));
      expect(EventRepository.linkUuid('e1', 'bill', 'b1'), isNot(EventRepository.linkUuid('e1', 'moment', 'b1')));
      expect(EventRepository.linkUuid('e1', 'bill', 'b1'), isNot(EventRepository.linkUuid('e2', 'bill', 'b1')));
    });
  });

  test('服务器同步：一件事和圈进去的账单、时光，另一部手机登录后是同一件事', () async {
    final backend = FakeSyncBackend();
    final a = await createTestDevice(backend, 'A');
    addTearDown(a.dispose);
    await a.service.login(serverUrl: 'https://ledger.test', username: 'demo', password: 'demo-pass');
    final ledger = await a.db.select(a.db.ledgers).getSingle();
    await a.db.into(a.db.bills).insert(BillsCompanion.insert(
      uuid: 'taxi', ledgerId: ledger.id, type: BillType.expense, amount: 3200,
      occurredAt: DateTime(2026, 12, 19, 9), createdAt: DateTime(2026, 12, 19), updatedAt: DateTime(2026, 12, 19),
    ));
    final noteId = await MomentRepository(a.db).createMoment(
      ledgerId: ledger.id, occurredAt: DateTime(2026, 12, 19, 15), body: '带团子看了大熊猫',
    );
    final note = (await MomentRepository(a.db).getMoment(noteId))!.moment.uuid;
    final eventsA = EventRepository(a.db);
    final id = await eventsA.createEvent(ledgerId: ledger.id, name: '周六动物园');
    await eventsA.attach(id, billUuids: ['taxi'], momentUuids: [note]);
    await a.service.syncNow();
    expect(a.service.pendingCount, 0);

    final b = await createTestDevice(backend, 'B');
    addTearDown(b.dispose);
    await b.service.login(serverUrl: 'https://ledger.test', username: 'xiaotuan', password: 'tt-pass');
    final onB = (await EventRepository(b.db).getEvents()).single;
    expect((onB.event.title, onB.spentCents), ('周六动物园', 3200));
    expect(onB.moments.single.moment.body, '带团子看了大熊猫');
    // 时间线上仍然只有那一条时光，事和关联不混进去。
    expect(await MomentRepository(b.db).getMoments(), hasLength(1));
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
