import 'dart:async';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/data/repositories/stream_utils.dart';

/// 账单查完先扣住，让写入赶在结果返回之前。
class _HoldBillRead extends QueryInterceptor {
  Completer<void>? hold;
  final reached = Completer<void>();

  @override
  Future<List<Map<String, Object?>>> runSelect(QueryExecutor executor, String statement, List<Object?> args) async {
    final rows = await super.runSelect(executor, statement, args);
    if (hold != null && !reached.isCompleted && statement.contains('FROM "bills"')) {
      reached.complete();
      await hold!.future;
    }
    return rows;
  }
}

void main() {
  late AppDatabase db;
  setUp(() => db = AppDatabase(NativeDatabase.memory()));
  tearDown(() => db.close());

  Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 40));

  test('连续写入合并读取；AI / 同步内部表不触发；最后一定是最新值', () async {
    var value = 0;
    var loads = 0;
    final got = <int>[];
    final sub = watchWithTableUpdates(db, () async {
      loads++;
      final v = value;
      await Future<void>.delayed(const Duration(milliseconds: 3));
      return v;
    }).listen(got.add);
    await settle();
    expect(got, [0]);

    for (var i = 1; i <= 50; i++) {
      value = i;
      db.markTablesUpdated([db.bills]);
      await Future<void>.delayed(Duration.zero);
    }
    await settle();
    expect(got.last, 50);
    expect(loads, lessThan(20));

    final before = loads;
    db.markTablesUpdated([db.aiActionLogs, db.syncMeta]);
    await settle();
    expect(loads, before);
    db.markTablesUpdated([db.aiActionLogs, db.bills]);
    await settle();
    expect(loads, before + 1);
    await sub.cancel();
  });

  test('读的过程中又写入了：旧结果不发，只给新的', () async {
    var value = 0;
    final gate = Completer<void>();
    final got = <int>[];
    final sub = watchWithTableUpdates(db, () async {
      final v = value;
      if (v == 0) await gate.future;
      return v;
    }).listen(got.add);
    await settle();
    value = 1;
    db.markTablesUpdated([db.bills]);
    await settle();
    gate.complete();
    await settle();
    expect(got, [1]);
    await sub.cancel();
  });

  test('一直在写也看得到数据，不会一份都不发', () async {
    var value = 0;
    final got = <int>[];
    final sub = watchWithTableUpdates(db, () async {
      final v = value;
      // 每次读的过程中都来一次写入。
      if (value < 20) {
        value++;
        db.markTablesUpdated([db.bills]);
      }
      await Future<void>.delayed(const Duration(milliseconds: 2));
      return v;
    }).listen(got.add);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(got.length, greaterThanOrEqualTo(10));
    expect(got.first, lessThanOrEqualTo(1));
    expect(got.last, 20);
    await sub.cancel();
  });

  test('存钱和库存不触发账单列表刷新，账单关联表变动仍触发', () async {
    await seedIfNeeded(db, now: DateTime(2026, 12));
    var emissions = 0;
    var next = Completer<void>();
    final sub = BillRepository(db).watchBillList(start: DateTime(2026, 12), end: DateTime(2027))
        .listen((_) {
      emissions++;
      if (!next.isCompleted) next.complete();
    });
    addTearDown(sub.cancel);
    await next.future;
    db.markTablesUpdated([db.savingsGoals, db.items]);
    await settle();
    expect(emissions, 1);
    for (final table in <TableInfo>[db.bills, db.refunds, db.tags, db.billTags, db.categories, db.members, db.accounts, db.attachments]) {
      next = Completer<void>();
      db.markTablesUpdated([table]);
      await next.future.timeout(const Duration(seconds: 2));
    }
    expect(emissions, 9);
  });

  test('账单列表读到一半记了新账：第一次收到的就含新账', () async {
    final gate = _HoldBillRead();
    final held = AppDatabase(NativeDatabase.memory().interceptWith(gate));
    addTearDown(held.close);
    await seedIfNeeded(held, now: DateTime(2026, 12, 1));
    final repo = BillRepository(held);
    final ledger = (await held.select(held.ledgers).get()).single.id;
    gate.hold = Completer<void>();
    final got = <int>[];
    final sub = repo
        .watchBillList(start: DateTime(2026, 12), end: DateTime(2027))
        .listen((rows) => got.add(rows.length));
    await gate.reached.future;
    await repo.createBill(
      ledgerId: ledger,
      type: BillType.expense,
      amountCents: 1200,
      occurredAt: DateTime(2026, 12, 18, 12),
    );
    await settle();
    gate.hold!.complete();
    await settle();
    expect(got, [1]);
    await sub.cancel();
  });

  test('暂停期间不读也不攒，恢复后只给一份最新的', () async {
    var value = 0;
    var loads = 0;
    final got = <int>[];
    final sub = watchWithTableUpdates(db, () async {
      loads++;
      return value;
    }).listen(got.add);
    await settle();
    sub.pause();
    for (var i = 1; i <= 10; i++) {
      value = i;
      db.markTablesUpdated([db.bills]);
      await Future<void>.delayed(Duration.zero);
    }
    await settle();
    expect(loads, 1);
    sub.resume();
    await settle();
    expect(got, [0, 10]);
    expect(loads, 2);

    // 没有变化时恢复不重复读。
    sub.pause();
    sub.resume();
    await settle();
    expect(loads, 2);
    await sub.cancel();
  });
}
