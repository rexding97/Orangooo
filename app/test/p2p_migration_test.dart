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

  /// 造一个 v13 的库：内容齐全，去掉 v14 才有的表和触发器。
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
    expect(full.where((s) => s.startsWith('trigger trg_p2p_')), hasLength(19 * 3));
    expect((await q(db, 'PRAGMA user_version')).single['user_version'], 14);
    // 没转成设备直连之前，照旧记账不产生版本。
    await db.customStatement("UPDATE bills SET merchant = '改了' WHERE uuid = 'b1'");
    expect(await q(db, 'SELECT 1 FROM row_versions'), isEmpty);
  }

  test('v13 升级到 v14：原有各表逐行不变，新表和触发器与全新安装一致', () async {
    final (before, full) = await makeV13();
    expect((before['bills'] as List), hasLength(1));
    await check(before, full);
  });

  test('升级到一半留下几张新表，再次打开能接着升完', () async {
    final (before, full) = await makeV13(keep: {'row_versions', 'p2p_clock'});
    await check(before, full);
  });

  test('真实的 v2 老库一路升到 v14，账单、退款、图片记录都在', () async {
    File('test/fixtures/ledger_v2.sqlite').copySync(file.path);
    final db = open();
    addTearDown(db.close);
    expect(await q(db, 'SELECT 1 FROM bills'), hasLength(2));
    expect(await q(db, 'SELECT 1 FROM refunds'), hasLength(1));
    expect(await q(db, 'SELECT 1 FROM attachments'), hasLength(1));
    expect((await schema(db)).where((s) => s.startsWith('trigger trg_p2p_')), hasLength(19 * 3));
  });
}
