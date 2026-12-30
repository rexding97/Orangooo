import 'dart:io';

import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/event_repository.dart';
import 'package:chengtuan_ledger/data/repositories/moment_repository.dart';
import 'package:chengtuan_ledger/sync/convert/auto_backup.dart';
import 'package:chengtuan_ledger/sync/convert/convert_contracts.dart';
import 'package:chengtuan_ledger/sync/convert/ledger_importer.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';

import 'convert_test_helpers.dart';

const _url = 'http://127.0.0.1:1';

void main() {
  late ConvertServer server;
  late Phone phone;
  late String sourceId;

  /// 来源是第一本账；目标另建一本，方式由 [mode] 定。
  Future<LedgerRuntime> prepare(LedgerMode mode) async {
    server = ConvertServer()..account('demo');
    phone = await Phone.boot(server);
    await fillLedger(phone);
    sourceId = phone.manager.active.localId;
    final db = phone.db;
    final cat = (await db.select(db.categories).get()).first;
    final now = DateTime(2026, 12, 1);
    await db.into(db.categories).insert(
      CategoriesCompanion.insert(
        uuid: 'cat-own',
        ledgerId: 1,
        kind: Value(cat.kind),
        name: '只有来源有',
        parentId: Value(cat.id),
        createdAt: now,
        updatedAt: now,
      ),
    );
    await db.customStatement(
      "UPDATE bills SET category_id = (SELECT id FROM categories WHERE uuid = 'cat-own') WHERE merchant = '店0'",
    );
    await db.into(db.tags).insert(
      TagsCompanion.insert(uuid: 'tag-own', ledgerId: 1, name: '出差', createdAt: now, updatedAt: now),
    );
    await db.customStatement(
      "INSERT INTO bill_tags (uuid, created_at, updated_at, bill_id, tag_id) SELECT 'bt-1', 1, 1, b.id, t.id "
      "FROM bills b, tags t WHERE b.merchant = '店0' AND t.uuid = 'tag-own'",
    );
    // 一件事的关联把对方的编号写在内容里，并入时不会被逐字段改写，要靠账单和时光的编号不变才对得上。
    final note = await MomentRepository(db).createMoment(
      ledgerId: 1, occurredAt: DateTime(2026, 12, 2, 15), body: '带团子看了大熊猫',
    );
    final zoo = await EventRepository(db).createEvent(ledgerId: 1, name: '周六动物园');
    await EventRepository(db).attach(
      zoo,
      billUuids: [(await (db.select(db.bills)..where((b) => b.merchant.equals('店0'))).getSingle()).uuid],
      momentUuids: [(await MomentRepository(db).getMoment(note))!.moment.uuid],
    );
    final created = await phone.manager.create(
      name: '家',
      mode: mode == LedgerMode.p2p ? mode : LedgerMode.local,
    );
    await phone.manager.activate(created.localId);
    await phone.ready();
    if (mode == LedgerMode.server) {
      await phone.service.login(serverUrl: _url, username: 'demo', password: 'pass');
    }
    return phone.manager.active;
  }

  tearDown(() => phone.dispose());

  DriftLedgerImporter importer() => DriftLedgerImporter(manager: phone.manager);

  Future<Map<String, String?>> pick(ImportPlan plan) async {
    final names = plan.sourceMembers.keys.toList();
    return {names.first: plan.targetMembers.keys.first, for (final n in names.skip(1)) n: null};
  }

  Future<List<Object?>> query(AppDatabase db, String sql) async => [
    for (final r in await db.customSelect(sql).get()) r.data.values.join('|'),
  ];

  for (final mode in LedgerMode.values) {
    test('并入${mode.name}账本：内容、图片、关系都在，来源不动，重复并入不增加', () async {
      final target = await prepare(mode);
      final source = await phone.manager.open(sourceId);
      final untouched = await dumpLedger(source.db);
      final catsBefore = (await query(target.db, 'SELECT uuid FROM categories WHERE deleted_at IS NULL')).length;
      await target.db.customStatement('DELETE FROM sync_outbox');

      final plan = await importer().plan(sourceId: sourceId, targetId: target.localId);
      expect((plan.newBills, plan.duplicateBills, plan.newCategories, plan.newTags), (3, 0, 1, 1));
      expect(plan.matchedCategories, greaterThan(5));
      expect(await query(target.db, 'SELECT uuid FROM bills'), isEmpty);

      final members = await pick(plan);
      await importer().run(sourceId: sourceId, targetId: target.localId, members: members);
      expect(await dumpLedger(source.db), untouched);
      const shape =
          'SELECT b.uuid, b.amount, b.merchant, c.name, (SELECT COUNT(*) FROM attachments a '
          "WHERE a.owner_id = b.id AND a.owner_type = 'bill' AND a.deleted_at IS NULL), "
          '(SELECT COUNT(*) FROM bill_tags t WHERE t.bill_id = b.id) '
          'FROM bills b JOIN categories c ON c.id = b.category_id WHERE b.deleted_at IS NULL ORDER BY b.uuid';
      expect(await query(target.db, shape), await query(source.db, shape));
      expect(
        (await query(target.db, 'SELECT uuid FROM categories WHERE deleted_at IS NULL')).length,
        catsBefore + 1,
      );
      expect(
        await query(target.db, 'SELECT DISTINCT m.uuid FROM bills b JOIN members m ON m.id = b.member_id'),
        containsAll([plan.targetMembers.keys.first, members.keys.last]),
      );
      expect(await query(target.db, 'SELECT uuid FROM recurring_rules'), ['rule-1']);
      // 时光和一件事一起过来，这件事里圈着的还是那笔账单和那条时光。
      final zoo = (await EventRepository(target.db).getEvents()).single;
      expect(zoo.event.title, '周六动物园');
      expect([for (final b in zoo.bills) b.bill.merchant], ['店0']);
      expect([for (final m in zoo.moments) m.moment.body], ['带团子看了大熊猫']);
      expect([for (final m in await MomentRepository(target.db).getMoments()) m.moment.body], ['带团子看了大熊猫']);
      expect(await query(target.db, 'SELECT uuid FROM ai_rules'), isEmpty);
      for (final a in await target.db.select(target.db.attachments).get()) {
        expect(target.mediaStore.originalFile(a.originalPath).existsSync(), isTrue);
        expect(target.mediaStore.thumbFile(a.thumbPath).existsSync(), isTrue);
      }
      expect(AutoBackup.directory(target).listSync(), hasLength(1));

      // 要能传给其他设备。
      if (mode == LedgerMode.p2p) {
        expect(await query(target.db, "SELECT COUNT(*) FROM row_versions WHERE table_name = 'bills'"), ['3']);
      } else {
        expect(await query(target.db, "SELECT COUNT(*) FROM sync_outbox WHERE table_name = 'bills'"), ['3']);
      }
      if (mode == LedgerMode.server) {
        await phone.service.syncNow();
        expect(phone.service.lastError, isNull);
        expect(server.books.values.single.recordsForTable('bills'), hasLength(3));
        expect(server.books.values.single.blobs, hasLength(4));
      }

      // 改名、删除之后再并一次，什么都不多。
      final gone = (await query(target.db, "SELECT id FROM bills WHERE merchant = '店1'")).single;
      await BillRepository(target.db).softDeleteBill(int.parse('$gone'));
      await target.db.customStatement("UPDATE categories SET name = '改了名' WHERE uuid = 'cat-own'");
      final before = await dumpLedger(target.db);
      final again = await importer().plan(sourceId: sourceId, targetId: target.localId);
      expect((again.newBills, again.duplicateBills, again.newCategories), (0, 3, 0));
      await importer().run(sourceId: sourceId, targetId: target.localId, members: members);
      expect(await dumpLedger(target.db), before);
    });
  }

  test('写到一半失败：目标一行不多，新拷的图片也删掉', () async {
    final target = await prepare(LedgerMode.local);
    await target.db.customStatement(
      "CREATE TRIGGER boom BEFORE INSERT ON attachments BEGIN SELECT RAISE(ABORT, 'boom'); END",
    );
    final before = await dumpLedger(target.db);
    List<String> pictures() => [
      for (final f in Directory('${target.mediaStore.rootDir.path}/media').listSync(recursive: true))
        if (f is File) f.path,
    ];
    final files = pictures();
    final plan = await importer().plan(sourceId: sourceId, targetId: target.localId);
    await expectLater(
      importer().run(sourceId: sourceId, targetId: target.localId, members: await pick(plan)),
      throwsA(isA<ConvertException>()),
    );
    expect(await dumpLedger(target.db), before);
    expect(pictures(), files);
  });

  test('不能并入：同一本、只读的目标、成员没选全', () async {
    final target = await prepare(LedgerMode.local);
    Future<void> refused(Future<Object?> f, String text) =>
        expectLater(f, throwsA(isA<ConvertException>().having((e) => e.message, 'm', contains(text))));
    await refused(importer().plan(sourceId: sourceId, targetId: sourceId), '自己');
    await refused(importer().run(sourceId: sourceId, targetId: target.localId, members: {}), '每位成员');
    await phone.manager.setState(sourceId, LedgerState.archived);
    await importer().plan(sourceId: sourceId, targetId: target.localId);
    await refused(importer().plan(sourceId: target.localId, targetId: sourceId), '不能修改');
  });
}
