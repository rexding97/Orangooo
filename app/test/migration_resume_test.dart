// 升级、建库中途失败或被杀后还能重来；老代码留下的半升级库也能救回来。
import 'dart:io';

import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
// ignore: depend_on_referenced_packages
import 'package:sqlite3/sqlite3.dart' as sqlite;

class _Fault implements Exception {}

/// 在建库、升级的某一条语句上抛错。迁移里的写语句都经过 customStatement。
class _FaultyDb extends AppDatabase {
  _FaultyDb(File file, {this.failAt, this.failOn, this.legacy = false})
    // 关掉落盘同步只为跑得快，事务回滚不受影响。
    : super(
        NativeDatabase(file, setup: (s) => s.execute('PRAGMA synchronous = OFF')),
        deviceId: 'dev-1',
      );

  final int? failAt;
  final String? failOn;

  /// 模拟旧代码：外层没有事务，做过的语句都留下。
  bool legacy;
  int statements = 0;
  final log = <String>[];

  @override
  Future<T> transaction<T>(Future<T> Function() action, {bool requireNew = false}) {
    if (!legacy) return super.transaction(action, requireNew: requireNew);
    legacy = false;
    return action();
  }

  @override
  Future<void> customStatement(String statement, [List<dynamic>? args]) {
    statements++;
    log.add(statement);
    if (statements == failAt || (failOn != null && statement.contains(failOn!))) throw _Fault();
    return super.customStatement(statement, args);
  }
}

Future<void> _open(AppDatabase db) async {
  try {
    await db.customSelect('SELECT 1').get();
  } finally {
    await db.close();
  }
}

/// 要注入故障的语句序号（从 1 起）。触发器有上百条且彼此同类，每 [_triggerStride] 条抽一条，
/// 其余语句逐条；改成 1 就是全部注入（约两分半）。最后两条是 beforeOpen 里的，那时已经提交。
const _triggerStride = 8;

List<int> _faultPoints(List<String> log) {
  var triggers = 0;
  return [
    for (var i = 0; i < log.length - 2; i++)
      if (!log[i].contains('CREATE TRIGGER') || triggers++ % _triggerStride == 0) i + 1,
  ];
}

T _raw<T>(File file, T Function(sqlite.Database db) body) {
  final db = sqlite.sqlite3.open(file.path);
  try {
    return body(db);
  } finally {
    db.close();
  }
}

int _version(File file) => _raw(file, (db) => db.userVersion);

List<String> _schema(File file) => _raw(
  file,
  (db) => [
    for (final r in db.select('SELECT type, name, sql FROM sqlite_master ORDER BY type, name'))
      '${r['type']} ${r['name']} ${'${r['sql']}'.replaceAll(RegExp(r'\s+'), ' ')}',
  ],
);

/// 全部表的内容。[stable] 时去掉升级那一刻写的时间，只留“删没删”。
Map<String, List<String>> _data(File file, {bool stable = false}) => _raw(file, (db) {
  final result = <String, List<String>>{};
  for (final t in db.select("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name")) {
    final name = t['name'] as String;
    result[name] = [
      for (final row in db.select('SELECT * FROM "$name"'))
        '${{
          for (final e in row.entries)
            if (!stable || !const {'created_at', 'updated_at'}.contains(e.key)) e.key: stable && e.key == 'deleted_at' ? e.value != null : e.value,
        }}',
    ]..sort();
  }
  return result;
});

/// 第 k+1 步的第一条语句：停在它前面，就是一个 v[k] 的库。
const _firstStatementAfter = {
  2: '"sync_outbox"',
  3: 'ADD COLUMN "parent_id"',
  4: 'CREATE TABLE IF NOT EXISTS "accounts"',
  5: 'ADD COLUMN "title"',
  6: 'ADD COLUMN "original_amount"',
  7: 'ADD COLUMN "emoji"',
  8: 'ADD COLUMN "color"',
  9: '"ai_profiles"',
  10: 'idx_bills_ledger_occurred',
  11: '"ai_bill_drafts"',
  12: '"assistant_messages"',
  13: '"row_versions"',
  14: '"moments"',
  15: 'ADD COLUMN "excluded"',
};

void main() {
  late Directory tmp;
  setUp(() async => tmp = await Directory.systemTemp.createTemp('migration_resume_'));
  tearDown(() => tmp.delete(recursive: true));

  File at(String name) => File(p.join(tmp.path, name));

  void insertBudget(File file, String uuid, {int? category, String period = 'monthly'}) => _raw(
    file,
    (db) => db.execute(
      'INSERT INTO budgets (uuid, ledger_id, category_id, period, amount, created_at, updated_at) '
      'VALUES (?, 1, ?, ?, 10000, 1000, 1000)',
      [uuid, category, period],
    ),
  );

  Future<File> oldLedger(int version) async {
    final file = at('v$version.sqlite');
    File('test/fixtures/ledger_v2.sqlite').copySync(file.path);
    if (version == 1) {
      _raw(file, (db) {
        db.execute('DROP INDEX IF EXISTS idx_categories_kind_parent');
        db.execute('ALTER TABLE categories DROP COLUMN kind');
        db.userVersion = 1;
      });
    }
    if (version > 2) {
      await expectLater(
        _open(_FaultyDb(file, failOn: _firstStatementAfter[version], legacy: true)),
        throwsA(isA<_Fault>()),
      );
      _raw(file, (db) => db.userVersion = version);
    }
    // 唯一约束之前可能已经有重复预算。
    if (version >= 7 && version <= 10) {
      insertBudget(file, 'budget-orange');
      insertBudget(file, 'budget-tangyuan');
    }
    return file;
  }

  for (var version = 1; version <= 15; version++) {
    test('v$version 升级在语句上中断，都能原样退回再升完', () async {
      final base = await oldLedger(version);
      final before = _data(base);
      final schemaBefore = _schema(base);
      final reference = base.copySync(at('reference.sqlite').path);
      final full = _FaultyDb(reference);
      await _open(full);
      final schema = _schema(reference);
      final data = _data(reference, stable: true);
      expect(_version(reference), 16);
      for (final table in ['bills', 'refunds', 'attachments']) {
        expect(data[table], hasLength(before[table]!.length));
      }

      for (final n in _faultPoints(full.log)) {
        final file = base.copySync(at('fault.sqlite').path);
        await expectLater(_open(_FaultyDb(file, failAt: n)), throwsA(isA<_Fault>()));
        expect(_version(file), version, reason: '第 $n 条');
        expect(_data(file), before, reason: '第 $n 条');
        expect(_schema(file), schemaBefore, reason: '第 $n 条');
        await _open(_FaultyDb(file));
        expect(_version(file), 16, reason: '第 $n 条');
        expect(_schema(file), schema, reason: '第 $n 条');
        expect(_data(file, stable: true), data, reason: '第 $n 条');

        // 旧代码停在同一处：版本号没变，做过的都留着。
        final half = base.copySync(at('half.sqlite').path);
        await expectLater(
          _open(_FaultyDb(half, failAt: n, legacy: true)),
          throwsA(isA<_Fault>()),
        );
        expect(_version(half), version);
        await _open(_FaultyDb(half));
        expect(_version(half), 16, reason: '半升级 第 $n 条');
        expect(_schema(half), schema, reason: '半升级 第 $n 条');
        final rescued = _data(half, stable: true);
        // 重跑 v2 的分类回填时触发器可能已经在了，会多排几条内容没变的分类。
        final outbox = rescued.remove('sync_outbox');
        expect(outbox ?? const [], containsAll(data['sync_outbox'] ?? const []));
        expect(rescued, {...data}..remove('sync_outbox'), reason: '半升级 第 $n 条');
      }
    }, timeout: const Timeout(Duration(minutes: 3)));
  }

  test('建库在语句上中断，重开后和一次建成的一样', () async {
    final reference = at('new.sqlite');
    final full = _FaultyDb(reference);
    await _open(full);
    final schema = _schema(reference);
    for (final n in _faultPoints(full.log)) {
      final file = at('create_$n.sqlite');
      await expectLater(_open(_FaultyDb(file, failAt: n)), throwsA(isA<_Fault>()));
      expect(_version(file), 0);
      expect(_schema(file), isEmpty);
      await _open(_FaultyDb(file));
      expect(_version(file), 16);
      expect(_schema(file), schema);
    }
  });

  for (final uuids in [
    ['budget-a', 'budget-b'],
    ['budget-a', 'budget-b', 'budget-c'],
  ]) {
    test('同周期 ${uuids.length} 条有效预算：录入顺序相反的两台设备留下同一条，删掉的进同步队列', () async {
      final base = await oldLedger(10);
      _raw(base, (db) => db.execute('DELETE FROM budgets; DELETE FROM sync_outbox'));
      for (final (device, order) in [('a', uuids), ('b', uuids.reversed.toList())]) {
        final file = base.copySync(at('device_$device.sqlite').path);
        for (final uuid in order) {
          insertBudget(file, uuid);
        }
        // 周期或分类不同的不算重复。
        insertBudget(file, 'year-z', period: 'yearly');
        insertBudget(file, 'category-z', category: 1);
        // 旧版本被杀时留下的标记会让触发器失灵，删掉的仍要进队列。
        _raw(file, (db) {
          db.execute('DELETE FROM sync_outbox');
          db.execute("INSERT OR REPLACE INTO sync_meta (key, value) VALUES ('applying_remote', '1')");
        });
        await _open(_FaultyDb(file));
        _raw(file, (db) {
          final rows = db.select('SELECT * FROM budgets ORDER BY uuid');
          expect(rows, hasLength(uuids.length + 2));
          expect(
            [for (final r in rows) if (r['deleted_at'] == null) r['uuid']],
            [uuids.first, 'category-z', 'year-z'],
          );
          for (final r in rows.where((r) => r['deleted_at'] != null)) {
            expect(r['rev'], 2);
            expect(r['device_id'], 'dev-1');
            expect(r['updated_at'], r['deleted_at']);
            expect(r['updated_at'] as int, greaterThan(1000));
          }
          expect(
            db.select("SELECT row_uuid FROM sync_outbox WHERE table_name = 'budgets' ORDER BY row_uuid")
                .map((r) => r['row_uuid']),
            uuids.skip(1),
          );
        });
      }
    });
  }
}
