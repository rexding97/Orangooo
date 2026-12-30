import 'dart:io';

import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const newTables = [
  'row_versions',
  'p2p_clock',
  'p2p_devices',
  'p2p_membership_log',
  'p2p_cursors',
  'p2p_deferred',
  'conflict_history',
  // v15 才有。
  'moments',
];

void main() {
  late Directory tmp;
  late File file;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('p2p_migration_');
    file = File(p.join(tmp.path, 'ledger.sqlite'));
  });
  tearDown(() => tmp.delete(recursive: true));

  AppDatabase open() => AppDatabase(NativeDatabase(file), deviceId: 'dev-1');

  Future<List<Map<String, dynamic>>> q(AppDatabase db, String sql) async => [
    for (final r in await db.customSelect(sql).get()) r.data,
  ];

  /// 老版本就有的表的全部内容。
  Future<Map<String, Object?>> content(AppDatabase db) async => {
    for (final t in await q(
      db,
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'",
    ))
      if (!newTables.contains(t['name']))
        t['name'] as String: await q(db, 'SELECT rowid AS _rowid, * FROM "${t['name']}"'),
  };

  Future<Set<String>> schema(AppDatabase db) async => {
    for (final r in await q(
      db,
      "SELECT type, name FROM sqlite_master WHERE name NOT LIKE 'sqlite_%'",
    ))
      '${r['type']} ${r['name']}',
  };

  /// 造一个 v13 的库：内容齐全，去掉之后才有的表和触发器。
  Future<(Map<String, Object?>, Set<String>)> makeV13({Set<String> keep = const {}}) async {
    final db = open();
    await seedIfNeeded(db);
    await db.customStatement(
      'INSERT INTO bills (ledger_id, uuid, created_at, updated_at, type, amount, occurred_at, merchant) '
      "VALUES (1, 'b1', 1000, 1000, 'expense', 1234, 1000, '老账单')",
    );
    await db.customStatement("INSERT INTO sync_meta (key, value) VALUES ('token', 'x')");
    final full = await schema(db);
    for (final s in full.where((s) => s.startsWith('trigger trg_p2p_'))) {
      await db.customStatement('DROP TRIGGER "${s.split(' ').last}"');
    }
    for (final t in newTables.where((t) => !keep.contains(t))) {
      await db.customStatement('DROP TABLE $t');
    }
    await db.customStatement('PRAGMA user_version = 13');
    final before = await content(db);
    await db.close();
    return (before, full);
  }

  Future<void> check(Map<String, Object?> before, Set<String> full) async {
    final db = open();
    addTearDown(db.close);
    expect(await content(db), before);
    expect(await schema(db), full);
    expect(full.where((s) => s.startsWith('trigger trg_p2p_')), hasLength(20 * 3));
    expect((await q(db, 'PRAGMA user_version')).single['user_version'], 16);
    // 没转成设备直连之前，照旧记账不产生版本。
    await db.customStatement("UPDATE bills SET merchant = '改了' WHERE uuid = 'b1'");
    expect(await q(db, 'SELECT 1 FROM row_versions'), isEmpty);
  }

  test('v13 升级到最新：原有各表逐行不变，新表和触发器与全新安装一致', () async {
    final (before, full) = await makeV13();
    expect((before['bills'] as List), hasLength(1));
    await check(before, full);
  });

  test('升级到一半留下几张新表，再次打开能接着升完', () async {
    final (before, full) = await makeV13(keep: {'row_versions', 'p2p_clock'});
    await check(before, full);
  });

  test('真实的 v2 老库一路升到最新，账单、退款、图片记录都在', () async {
    File('test/fixtures/ledger_v2.sqlite').copySync(file.path);
    final db = open();
    addTearDown(db.close);
    expect(await q(db, 'SELECT 1 FROM bills'), hasLength(2));
    expect(await q(db, 'SELECT 1 FROM refunds'), hasLength(1));
    expect(await q(db, 'SELECT 1 FROM attachments'), hasLength(1));
    expect((await schema(db)).where((s) => s.startsWith('trigger trg_p2p_')), hasLength(20 * 3));
  });

  test('v15 升级到 v16：账单多出「不计入收支」和「主账单」两列，原来的账单按没标、没关联，服务器进度退回起点重新拉', () async {
    var db = open();
    await seedIfNeeded(db);
    await db.customStatement(
      'INSERT INTO bills (ledger_id, uuid, created_at, updated_at, type, amount, occurred_at, merchant) '
      "VALUES (1, 'b1', 1000, 1000, 'expense', 1234, 1000, '老账单')",
    );
    final full = await schema(db);
    final bills = await q(db, 'SELECT uuid, amount, merchant FROM bills ORDER BY id');
    expect(bills, isNotEmpty);
    await db.customStatement('DROP INDEX idx_bills_main_uuid');
    await db.customStatement('ALTER TABLE bills DROP COLUMN excluded');
    await db.customStatement('ALTER TABLE bills DROP COLUMN main_uuid');
    for (final (key, value) in [('since_seq', '120'), ('token', 'x'), ('ledger_uuid', 'book')]) {
      await db.customStatement('INSERT INTO sync_meta (key, value) VALUES (?, ?)', [key, value]);
    }
    await db.customStatement('PRAGMA user_version = 15');
    await db.close();

    db = open();
    addTearDown(db.close);
    expect(await schema(db), full);
    expect((await q(db, 'PRAGMA user_version')).single['user_version'], 16);
    expect(await q(db, 'SELECT uuid, amount, merchant FROM bills ORDER BY id'), bills);
    expect(await q(db, 'SELECT 1 FROM bills WHERE excluded <> 0 OR main_uuid IS NOT NULL'), isEmpty);
    // 别的手机先升级、已经标过的账单，旧版收下时把这两项丢了，进度不退回去就补不上。
    expect({for (final r in await q(db, 'SELECT key, value FROM sync_meta')) r['key']: r['value']},
        {'token': 'x', 'ledger_uuid': 'book'});
    // 改这两项和改别的一样，会进待推送队列。
    final uuid = bills.first['uuid'];
    await db.customStatement('DELETE FROM sync_outbox');
    await db.customStatement('UPDATE bills SET excluded = 1 WHERE uuid = ?', [uuid]);
    expect(await q(db, "SELECT row_uuid FROM sync_outbox WHERE table_name = 'bills'"), [
      {'row_uuid': uuid},
    ]);
  });

  test('v14 升级到 v15：多出时光表，写一条会进待推送队列，服务器进度退回起点重新拉', () async {
    var db = open();
    await seedIfNeeded(db);
    final full = await schema(db);
    await db.customStatement('DROP TABLE moments');
    for (final (key, value) in [('since_seq', '120'), ('token', 'x'), ('ledger_uuid', 'book')]) {
      await db.customStatement('INSERT INTO sync_meta (key, value) VALUES (?, ?)', [key, value]);
    }
    await db.customStatement('PRAGMA user_version = 14');
    await db.close();

    db = open();
    addTearDown(db.close);
    expect(await schema(db), full);
    expect((await q(db, 'PRAGMA user_version')).single['user_version'], 16);
    // 旧版把别人记的时光当成不认识的表跳过了，进度不退回去就再也拿不到。
    expect({for (final r in await q(db, 'SELECT key, value FROM sync_meta')) r['key']: r['value']},
        {'token': 'x', 'ledger_uuid': 'book'});
    await db.customStatement(
      'INSERT INTO moments (ledger_id, uuid, created_at, updated_at, occurred_at, body) '
      "VALUES (1, 'm1', 1000, 1000, 1000, '带团子去公园')",
    );
    expect(await q(db, "SELECT table_name, row_uuid FROM sync_outbox WHERE table_name = 'moments'"), [
      {'table_name': 'moments', 'row_uuid': 'm1'},
    ]);
  });
}
