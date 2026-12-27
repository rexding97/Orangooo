import 'dart:io';

import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final copies in [1, 2]) {
    test('M01 模拟 v10 升级时同周期有效预算数为 $copies', () async {
      final tmp = await Directory.systemTemp.createTemp('budget_upgrade_');
      addTearDown(() => tmp.delete(recursive: true));
      final file = File('${tmp.path}/fixture.sqlite');
      AppDatabase open() =>
          AppDatabase(NativeDatabase(file), deviceId: 'upgrade');
      final old = open();
      try {
        await seedIfNeeded(old);
        // 只还原 v11 唯一约束之前的预算条件，保留其余表作为对照。
        await old.customStatement('DROP INDEX idx_budgets_unique_active');
        final ledger = (await old.select(old.ledgers).get()).single;
        for (var i = 0; i < copies; i++) {
          await old.customStatement(
            "INSERT INTO budgets(uuid,ledger_id,created_at,updated_at,amount,period) VALUES (?,?,1000,?,?, 'monthly')",
            ['budget-$i', ledger.id, 1000 + i, 10000 + i],
          );
        }
        await old.customStatement('PRAGMA user_version = 10');
      } finally {
        await old.close();
      }
      final upgraded = open();
      addTearDown(upgraded.close);
      final rows = await upgraded.select(upgraded.budgets).get();
      expect(rows.where((b) => b.deletedAt == null), hasLength(1));
      expect(
        (await upgraded.customSelect('PRAGMA user_version').getSingle())
            .data['user_version'],
        upgraded.schemaVersion,
      );
    });
  }
}
