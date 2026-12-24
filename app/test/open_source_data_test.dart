import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('schema v11：常用查询索引与活跃预算唯一索引已建立', () async {
    final db = AppDatabase(NativeDatabase.memory(), deviceId: 'v11-test');
    addTearDown(db.close);
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    final rows = await db.customSelect(
      "SELECT name FROM sqlite_master WHERE type = 'index' AND name LIKE 'idx_%'",
    ).get();
    final names = rows.map((r) => r.read<String>('name')).toSet();
    expect(
      names,
      containsAll([
        'idx_bills_ledger_occurred',
        'idx_bills_ledger_type_occurred',
        'idx_bill_tags_bill_active',
        'idx_bill_tags_tag_active',
        'idx_refunds_bill_active',
        'idx_attachments_owner_active',
        'idx_budgets_unique_active',
        'idx_savings_entries_goal_occurred',
      ]),
    );
  });
}
