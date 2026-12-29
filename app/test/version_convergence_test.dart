import 'dart:io';
import 'dart:math';

import 'package:chengtuan_ledger/data/database/app_database.dart' hide RowVersion;
import 'package:chengtuan_ledger/data/database/write_marks.dart';
import 'package:chengtuan_ledger/sync/versions/record_schema.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'p2p_test_helpers.dart';

/// 发版前加大：`CONVERGE_SEEDS=2000 flutter test test/version_convergence_test.dart`。
final int _seeds = int.parse(Platform.environment['CONVERGE_SEEDS'] ?? '80');
final int _from = int.parse(Platform.environment['CONVERGE_FROM'] ?? '0');

/// 每张表：必填列怎么填、哪些列会被随机修改、引用哪些表。
class _Table {
  const _Table({
    this.ledger = true,
    this.values = const {},
    this.edits = const {},
    this.required = const {},
    this.optional = const {},
  });
  final bool ledger;
  final Map<String, List<Object>> values;
  final Map<String, List<Object?>> edits;
  final Map<String, String> required;
  final Map<String, String> optional;
}

const _names = ['甲', '乙', '丙', "引号'", '😀'];
const _nums = <Object>[0, 1, 2, 3, 500];
const _flags = <Object>[0, 1];
const _times = <Object>[1700000000, 1700086400, 1750000000];
final _shas = <Object>['a' * 64, 'b' * 64];

final _tables = <String, _Table>{
  'members': const _Table(values: {'name': _names}, edits: {'color_slot': _nums, 'is_default': _flags}),
  'accounts': const _Table(
    values: {'name': _names},
    edits: {
      'kind': ['wechat', 'cash'],
      'initial_balance': [-500, 0, 9],
      'archived': _flags,
    },
    optional: {'member_id': 'members'},
  ),
  'categories': const _Table(
    values: {'name': _names},
    edits: {
      'kind': ['expense', 'income'],
      'hidden': _flags,
      'sort': _nums,
    },
    optional: {'parent_id': 'categories'},
  ),
  'tags': const _Table(
    values: {'name': _names},
    edits: {'emoji': _names, 'color': ['', '#ff0000']},
    optional: {'parent_id': 'tags'},
  ),
  'bills': const _Table(
    values: {
      'type': ['expense', 'income', 'transfer'],
      'amount': _nums,
      'occurred_at': _times,
    },
    edits: {
      'note': _names,
      'account': _names,
      'reimburse_status': ['none', 'pending', 'done'],
      'reimbursed_at': [null, ..._times],
      'recurring_occurrence': [null, '2026-12-01', '2027-01-01'],
    },
    optional: {
      'category_id': 'categories',
      'account_id': 'accounts',
      'member_id': 'members',
      'recurring_rule_id': 'recurring_rules',
    },
  ),
  'bill_tags': const _Table(ledger: false, required: {'bill_id': 'bills', 'tag_id': 'tags'}),
  'refunds': const _Table(
    ledger: false,
    values: {'amount': _nums, 'occurred_at': _times},
    edits: {'reason': _names},
    required: {'bill_id': 'bills'},
  ),
  'attachments': _Table(
    ledger: false,
    values: {
      'sha256': _shas,
      'original_path': const ['o'],
      'thumb_path': const ['t'],
      'sort_key': const [1.0, 2.5],
    },
    edits: const {
      'width': [null, 10],
      'kind': ['bill', 'other'],
    },
    required: const {'owner_id': 'owner'},
  ),
  'recurring_rules': const _Table(
    values: {
      'frequency': ['daily', 'monthly'],
      'start_date': _times,
      'type': ['expense'],
      'amount': _nums,
    },
    edits: {
      'enabled': _flags,
      'every_n': [1, 2],
      'tag_uuids': ['[]', '["t1","t2"]'],
    },
    optional: {'category_id': 'categories', 'account_id': 'accounts', 'member_id': 'members'},
  ),
  'budgets': const _Table(
    values: {'amount': _nums, 'period': ['monthly', 'yearly']},
    edits: {'name': _names},
    optional: {'category_id': 'categories'},
  ),
  'savings_goals': const _Table(
    values: {'name': _names, 'target_amount': _nums},
    edits: {'deadline': [null, ..._times], 'note': _names},
  ),
  'savings_entries': const _Table(
    ledger: false,
    values: {'amount': [-5, 5], 'occurred_at': _times},
    edits: {'note': _names},
    required: {'goal_id': 'savings_goals'},
  ),
  'item_types': const _Table(values: {'name': _names}, edits: {'sort': _nums}),
  'items': const _Table(
    values: {'name': _names, 'purchased_at': _times},
    edits: {
      'brand': _names,
      'total_cost': _nums,
      'expiry_at': [null, ..._times],
      'tracking_mode': ['count', 'days'],
    },
    optional: {'type_id': 'item_types'},
  ),
  'item_logs': const _Table(
    ledger: false,
    values: {
      'kind': ['create', 'buy', 'use', 'adjust'],
      'delta_quantity': [-2, -1, 1, 5],
      'occurred_at': _times,
    },
    edits: {'note': _names, 'amount': _nums},
    required: {'item_id': 'items'},
  ),
  'ai_profiles': const _Table(edits: {'custom_focus': _names, 'auto_learn': _flags}),
  'ai_rules': const _Table(values: {'rule_text': _names}, edits: {'hit_count': _nums, 'enabled': _flags}),
  'ai_memories': const _Table(
    values: {'merchant_key': _names},
    edits: {
      'confidence': [0.1, 0.5, 1.0],
      'hit_count': _nums,
      'value_json': ['{}', '{"a":1}'],
    },
  ),
  'moments': const _Table(
    values: {'occurred_at': _times},
    edits: {
      'body': _names,
      'title': _names,
      'mood': ['', '开心'],
      'kind': ['note', 'collect'],
      'extra_json': ['{}', '{"a":1}'],
    },
    optional: {'member_id': 'members'},
  ),
};

class _Fuzzer {
  _Fuzzer(int seed) : random = Random(seed);
  final Random random;
  int next = 0;
  final Map<String, int> done = {};

  T pick<T>(List<T> list) => list[random.nextInt(list.length)];

  Future<Object?> randomId(P2pDevice d, String table) => d.value(
    'SELECT id FROM $table ORDER BY (id * ${random.nextInt(9973) + 1}) % 9973 LIMIT 1',
  );

  /// 做一次随机修改；违反外键或唯一约束的操作在真实 App 里也做不成，忽略。
  Future<void> step(P2pDevice d) async {
    // 三台手机的时间快慢不一。
    if (random.nextInt(3) == 0) await d.setClock(random.nextInt(600));
    final table = random.nextInt(60) == 0 ? 'ledgers' : pick(_tables.keys.toList());
    if (table == 'ledgers') {
      await d.sql("UPDATE ledgers SET name = '家${random.nextInt(5)}'");
      done['ledgers'] = (done['ledgers'] ?? 0) + 1;
      return;
    }
    final spec = _tables[table]!;
    try {
      final id = await randomId(d, table);
      final action = random.nextInt(10);
      // App 从不修改或单独删除「创建」日志，库存就是从它开始算的。
      if (table == 'item_logs' &&
          action >= 4 &&
          await d.value('SELECT kind FROM item_logs WHERE id = $id') == 'create') {
        return;
      }
      switch (action) {
        case < 4:
          await _insert(d, table, spec);
        case < 7 when id != null:
          await _update(d, table, spec, id);
        case 7 when id != null:
          await d.sql('UPDATE $table SET deleted_at = 1760000000 WHERE id = $id');
        case 8 when id != null:
          await d.sql('UPDATE $table SET deleted_at = NULL WHERE id = $id');
        case 9 when id != null:
          // App 只在清空演示数据时彻底删除，而且总是先删掉引用它的记录。
          if (await _referenced(d, table, id)) return;
          await d.sql('DELETE FROM $table WHERE id = $id');
        default:
          return;
      }
      done[table] = (done[table] ?? 0) + 1;
    } on SqliteException {
      return;
    }
  }

  static const _ownerTypes = {
    'bills': 'bill',
    'refunds': 'refund',
    'items': 'item',
    'savings_goals': 'savingsGoal',
    'moments': 'moment',
  };

  Future<bool> _referenced(P2pDevice d, String table, Object id) async {
    for (final MapEntry(key: child, value: spec) in _tables.entries) {
      for (final MapEntry(key: column, value: target) in {
        ...spec.required,
        ...spec.optional,
      }.entries) {
        final String where;
        if (target == table) {
          where = '$column = $id';
        } else if (target == 'owner' && _ownerTypes.containsKey(table)) {
          where = "owner_type = '${_ownerTypes[table]}' AND owner_id = $id";
        } else {
          continue;
        }
        if (await d.value('SELECT 1 FROM $child WHERE $where LIMIT 1') != null) return true;
      }
    }
    return false;
  }

  Future<void> _insert(P2pDevice d, String table, _Table spec) async {
    // 有些编号是固定算出来的，几台手机会各自生成同一条。
    // 物品日志的编号总是随机的。
    final shared = table != 'item_logs' && random.nextInt(4) == 0;
    final row = <String, Object?>{
      'uuid': shared ? '$table-shared-${random.nextInt(4)}' : '$table-${d.name}-${next++}',
      'created_at': 1700000000 + random.nextInt(5),
      'updated_at': 1700000000 + random.nextInt(5),
      'device_id': 'dev-${d.name}',
      if (spec.ledger) 'ledger_id': 1,
      for (final e in spec.values.entries) e.key: pick(e.value),
    };
    for (final MapEntry(key: column, value: target) in {
      ...spec.required,
      if (random.nextBool()) ...spec.optional,
    }.entries) {
      if (target == 'owner') {
        final (type, owner) = pick(const [
          ('bill', 'bills'),
          ('refund', 'refunds'),
          ('item', 'items'),
          ('savingsGoal', 'savings_goals'),
          ('moment', 'moments'),
        ]);
        row['owner_type'] = type;
        row[column] = await randomId(d, owner);
      } else {
        row[column] = await randomId(d, target);
      }
      if (row[column] == null && spec.required.containsKey(column)) return;
    }
    if (table == 'ai_profiles') row['owner_username'] = pick(_names);
    Future<void> write() => d.sql(
      'INSERT INTO $table (${row.keys.join(', ')}) VALUES (${List.filled(row.length, '?').join(', ')})',
      row.values.toList(),
    );
    // 固定编号的多半是自动生成的。
    shared && random.nextBool() ? await d.db.stampingOrigin(write) : await write();
  }

  Future<void> _update(P2pDevice d, String table, _Table spec, Object id) async {
    if (spec.optional.isNotEmpty && random.nextInt(3) == 0) {
      final column = pick(spec.optional.keys.toList());
      final target = random.nextInt(4) == 0 ? null : await randomId(d, spec.optional[column]!);
      if (column == 'parent_id' && target == id) return;
      await d.sql('UPDATE $table SET $column = ? WHERE id = ?', [target, id]);
      return;
    }
    final all = {...spec.values, ...spec.edits};
    if (all.isEmpty) {
      await d.sql('UPDATE $table SET rev = rev + 1 WHERE id = ?', [id]);
      return;
    }
    final column = pick(all.keys.toList());
    if (table == 'item_logs' && column == 'kind') return;
    await d.sql('UPDATE $table SET $column = ?, rev = rev + 1 WHERE id = ?', [
      pick<Object?>(all[column]!),
      id,
    ]);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  test('字段白名单和同步编码逐表一致，一个字段都不少', () async {
    expect({..._tables.keys, 'ledgers'}, AppDatabase.syncTables.toSet());
    final d = await P2pDevice.open('d', seeded: true);
    addTearDown(d.close);
    final f = _Fuzzer(1);
    for (var i = 0; i < 4; i++) {
      for (final MapEntry(key: table, value: spec) in _tables.entries) {
        try {
          await f._insert(d, table, spec);
        } on SqliteException {
          continue;
        }
      }
    }
    for (final table in AppDatabase.syncTables) {
      final uuid = await d.value('SELECT uuid FROM $table LIMIT 1') as String?;
      expect(uuid, isNotNull, reason: table);
      final record = (await d.engine.exportRows([(table, uuid!)])).values.single;
      final normalized = RecordSchema.normalize(record);
      expect(normalized.data.keys.toSet(), record.data.keys.toSet(), reason: table);
      expect(normalized.toJson(), record.toJson(), reason: table);
    }
  });

  test(
    '三台设备、20 张表、随机增删改撤销和随机断线，最终逐行一致（$_seeds 组）',
    () async {
      final watch = Stopwatch()..start();
      final done = <String, int>{};
      for (var seed = _from; seed < _from + _seeds; seed++) {
        final f = _Fuzzer(seed);
        final devices = [for (final n in ['a', 'b', 'c']) await P2pDevice.open(n)];
        try {
          for (var i = 0; i < 160; i++) {
            await f.step(f.pick(devices));
            if (f.random.nextInt(12) == 0) {
              final to = f.pick(devices), from = f.pick(devices);
              if (identical(to, from)) continue;
              // 小批量，常常只收到一部分就断线。
              final cut = f.random.nextBool() ? f.random.nextInt(3) + 1 : null;
              await pull(
                to,
                from,
                limit: f.random.nextInt(12) + 1,
                stopAfter: cut,
                reconcile: cut == null,
              );
            }
          }
          await settle(devices);
          final expected = await devices.first.snapshot();
          for (final d in devices) {
            final actual = await d.snapshot();
            // 只列不同的行，几百行全打出来没法看。
            expect(
              {for (final k in {...actual.keys, ...expected.keys}) if ('${actual[k]}' != '${expected[k]}') k: (expected[k], actual[k])},
              isEmpty,
              reason: '第 $seed 组，${d.name}，暂存：${await d.rows('SELECT * FROM p2p_deferred')}',
            );
            expect(
              await d.value("SELECT COUNT(*) FROM sync_meta WHERE key <> 'sync_mode'"),
              0,
              reason: '写入标记没有残留',
            );
            expect(await d.rows('PRAGMA foreign_key_check'), isEmpty);
            for (final table in ['categories', 'tags']) {
              expect(
                await d.rows(
                  'WITH RECURSIVE up(start, at) AS ('
                  'SELECT id, parent_id FROM $table WHERE parent_id IS NOT NULL '
                  'UNION SELECT up.start, t.parent_id FROM up JOIN $table t ON t.id = up.at '
                  'WHERE t.parent_id IS NOT NULL) SELECT * FROM up WHERE start = at',
                ),
                isEmpty,
                reason: '第 $seed 组，${d.name}：$table 不能互为上级',
              );
            }
          }
          f.done.forEach((k, v) => done[k] = (done[k] ?? 0) + v);
        } catch (_) {
          // ignore: avoid_print
          print('失败的随机种子：$seed');
          rethrow;
        } finally {
          for (final d in devices) {
            await d.close();
          }
        }
      }
      if (_seeds >= 20) {
        expect(done.keys.toSet(), AppDatabase.syncTables.toSet(), reason: '20 张表都要动到');
      }
      // ignore: avoid_print
      print('$_seeds 组，${watch.elapsed.inSeconds} 秒，各表操作次数：$done');
    },
    timeout: const Timeout(Duration(minutes: 30)),
  );
}
