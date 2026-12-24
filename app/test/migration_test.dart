import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/repositories/category_repository.dart';

void main() {
  test('v1 → v2 迁移：categories 增加 kind，工资/理财/退款归为收入分类', () async {
    final dir = await Directory.systemTemp.createTemp('chengtuan_migration_');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    final file = File('${dir.path}/v1.sqlite');
    final raw = sqlite.sqlite3.open(file.path);

    raw.execute('''
      CREATE TABLE ledgers (
        id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT,
        uuid TEXT NOT NULL UNIQUE,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL,
        device_id TEXT NOT NULL DEFAULT '',
        rev INTEGER NOT NULL DEFAULT 1,
        deleted_at INTEGER NULL,
        name TEXT NOT NULL,
        currency TEXT NOT NULL DEFAULT 'CNY'
      )
    ''');
    raw.execute(
      "INSERT INTO ledgers (id, uuid, created_at, updated_at, device_id, rev, name, currency) "
      "VALUES (1, 'ledger-1', 1000, 1000, 'd', 1, '我们的账本', 'CNY')",
    );
    raw.execute('''
      CREATE TABLE categories (
        id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT,
        uuid TEXT NOT NULL UNIQUE,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL,
        device_id TEXT NOT NULL DEFAULT '',
        rev INTEGER NOT NULL DEFAULT 1,
        deleted_at INTEGER NULL,
        ledger_id INTEGER NOT NULL,
        parent_id INTEGER NULL,
        name TEXT NOT NULL,
        icon_type TEXT NOT NULL DEFAULT 'builtin',
        icon_ref TEXT NOT NULL DEFAULT 'other',
        color_slot INTEGER NOT NULL DEFAULT 0,
        sort INTEGER NOT NULL DEFAULT 0,
        hidden INTEGER NOT NULL DEFAULT 0
      )
    ''');
    const rows = [
      (1, 'c1', '餐饮', 'meal', null, 0),
      (2, 'c2', '咖啡', 'coffee', 1, 1),
      (3, 'c3', '工资', 'salary', null, 3),
      (4, 'c4', '理财', 'finance', null, 4),
      (5, 'c5', '退款', 'refund', null, 5),
    ];
    for (final r in rows) {
      raw.execute(
        'INSERT INTO categories (id, uuid, created_at, updated_at, device_id, rev, '
        'ledger_id, parent_id, name, icon_type, icon_ref, color_slot, sort, hidden) '
        'VALUES (?, ?, 1000, 1000, \'d\', 1, 1, ?, ?, \'builtin\', ?, 0, ?, 0)',
        [r.$1, r.$2, r.$5, r.$3, r.$4, r.$6],
      );
    }
    raw.execute('PRAGMA user_version = 1');
    raw.close();

    final appDb = AppDatabase(NativeDatabase(file), deviceId: 'test-device');
    addTearDown(appDb.close);
    final repo = CategoryRepository(appDb);

    final all = await repo.getCategories(includeHidden: true);
    expect(all.length, 5);
    Category byName(String name) => all.firstWhere((c) => c.name == name);
    expect(byName('餐饮').kind, CategoryKind.expense);
    expect(byName('咖啡').kind, CategoryKind.expense);
    expect(byName('工资').kind, CategoryKind.income);
    expect(byName('理财').kind, CategoryKind.income);
    expect(byName('退款').kind, CategoryKind.income);
    expect(
      all.where((c) => c.kind == CategoryKind.income).map((c) => c.name),
      containsAll(['工资', '理财', '退款']),
    );

    // 迁移后仍可以在收入分类下继续建二级分类，且自动继承收入类型。
    final salary = byName('工资');
    final id = await repo.createCategory(
      ledgerId: 1,
      name: '奖金',
      parentId: salary.id,
    );
    final children = await repo.getChildCategories(salary.id);
    expect(children.single.id, id);
    expect(children.single.kind, CategoryKind.income);
  });
}
