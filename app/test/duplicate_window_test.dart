import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:chengtuan_ledger/ai/ai_duplicate_checker.dart';
import 'package:chengtuan_ledger/ai/ai_import_job.dart';
import 'package:chengtuan_ledger/ai/import/import_file.dart';
import 'package:chengtuan_ledger/ai/import/import_workspace.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';

void main() {
  late AppDatabase db;
  late int ledger;
  setUp(() async {
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'duplicate');
    addTearDown(db.close);
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    ledger = (await db.select(db.ledgers).get()).single.id;
  });

  Future<void> bill(DateTime at) => BillRepository(db).createBill(
    ledgerId: ledger,
    type: BillType.expense,
    amountCents: 1200,
    occurredAt: at,
  );

  Future<List<AiDuplicateMatch>> find(DateTime at) =>
      findDuplicateBills(db, type: BillType.expense, amountCents: 1200, occurredAt: at);

  Future<ImportWorkspace> import(List<String> times) async {
    final w = ImportWorkspace(
      id: 'sample',
      db: db,
      file: ImportFile(
        name: '橙子.csv',
        tables: [
          ImportTable('样例', [
            ['日期', '金额'],
            for (final t in times) [t, '12'],
          ]),
        ],
      ),
    );
    await w.open();
    await w.run(
      'draft = objects(tables[0], 0).map((o) => ({ row: o._row, time: o["日期"], type: "expense", amount: Number(o["金额"]), category: "餐饮/正餐" }));',
    );
    return w;
  }

  // 已有账单的时间、要比对的时间、是否强重复。
  final midnight = DateTime(2026, 12, 19);
  final cases = <(String, DateTime, DateTime, bool)>[
    ('跨午夜 119 秒，新账在后', DateTime(2026, 12, 18, 23, 59), DateTime(2026, 12, 19, 0, 0, 59), true),
    ('跨午夜 120 秒，新账在后', DateTime(2026, 12, 18, 23, 59), DateTime(2026, 12, 19, 0, 1), false),
    ('跨午夜 119 秒，新账在前', DateTime(2026, 12, 19, 0, 1), DateTime(2026, 12, 18, 23, 59, 1), true),
    ('跨午夜 120 秒，新账在前', DateTime(2026, 12, 19, 0, 1), DateTime(2026, 12, 18, 23, 59), false),
    ('同一天 119 秒', DateTime(2026, 12, 18, 12), DateTime(2026, 12, 18, 12, 1, 59), true),
    ('同一天 120 秒', DateTime(2026, 12, 18, 12), DateTime(2026, 12, 18, 12, 2), false),
    ('新账只有日期，不和前一天比时间', DateTime(2026, 12, 18, 23, 59), midnight, false),
    ('旧账只有日期，不和前一天比时间', midnight, DateTime(2026, 12, 18, 23, 59), false),
  ];
  for (final (name, old, at, strong) in cases) {
    test('记账查重和表格导入一致：$name', () async {
      await bill(old);
      expect((await find(at)).any((m) => m.strong), strong);
      final w = await import([at.toString().substring(0, 19)]);
      expect(w.chosen, hasLength(strong ? 0 : 1));
    });
  }

  test('隔了午夜又超过两分钟的，连弱提醒也没有；当天的照旧提醒', () async {
    await bill(DateTime(2026, 12, 18, 23));
    expect(await find(DateTime(2026, 12, 19, 0, 1)), isEmpty);
    expect((await find(DateTime(2026, 12, 18, 8))).single.strong, isFalse);
  });

  test('跨午夜时账本里的一笔也只抵一次', () async {
    await bill(DateTime(2026, 12, 18, 23, 59, 30));
    final w = await import(['2026-12-19 00:00:10', '2026-12-19 00:00:30']);
    expect(w.chosen, hasLength(1));
  });
}
