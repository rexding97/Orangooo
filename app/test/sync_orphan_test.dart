import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/tag_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('删除账单会同时软删除账单-标签关联，避免产生孤立 bill_tags', () async {
    final db = AppDatabase(NativeDatabase.memory(), deviceId: 'orphan-test');
    addTearDown(db.close);
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    final ledger = (await db.select(db.ledgers).get()).first;
    final cat = (await db.select(db.categories).get())
        .firstWhere((c) => c.kind == CategoryKind.expense);
    final tagId = await TagRepository(db).createTag(ledgerId: ledger.id, name: '孤立测试');
    final repo = BillRepository(db);
    final billId = await repo.createBill(
      ledgerId: ledger.id,
      type: BillType.expense,
      amountCents: 1234,
      categoryId: cat.id,
      occurredAt: DateTime(2026, 12, 18, 12),
      tagIds: [tagId],
    );
    expect(await db.select(db.billTags).get(), isNotEmpty);
    await repo.softDeleteBill(billId);
    final links = await db.select(db.billTags).get();
    expect(links, isNotEmpty);
    expect(links.every((l) => l.deletedAt != null), isTrue);
    expect(await db.select(db.bills).get().then((r) => r.firstWhere((b) => b.id == billId).deletedAt), isNotNull);
  });
}
