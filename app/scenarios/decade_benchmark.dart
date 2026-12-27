import 'dart:io';

import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('V28 十年流水按月查询并重开磁盘库', () async {
    final tmp = await Directory.systemTemp.createTemp('decade');
    addTearDown(() => tmp.delete(recursive: true));
    final file = File('${tmp.path}/bench.db');
    AppDatabase open() => AppDatabase(NativeDatabase(file), deviceId: 'bench');
    var db = open();
    addTearDown(() => db.close());
    await seedIfNeeded(db, now: DateTime(2026));
    final ledger = (await db.select(db.ledgers).getSingle()).id;
    final stamps = [
      for (var i = 0; i < 120; i++)
        DateTime(2017, i + 1, 15).millisecondsSinceEpoch ~/ 1000,
    ];
    await db.customStatement(
      'CREATE TABLE bench_month(m INTEGER PRIMARY KEY,t INTEGER)',
    );
    await db.customStatement(
      'INSERT INTO bench_month VALUES ${[for (var i = 0; i < 120; i++) "($i,${stamps[i]})"].join(",")}',
    );
    var prev = 0;
    for (final n in [1000, 10000, 100000, 500000, 1000000]) {
      for (var lo = prev; lo < n; lo += 10000) {
        final hi = (lo + 10000).clamp(0, n);
        await db.customStatement(
          """WITH RECURSIVE nums(i) AS (SELECT $lo UNION ALL SELECT i+1 FROM nums WHERE i+1<$hi)
INSERT INTO bills(uuid,ledger_id,type,amount,occurred_at,created_at,updated_at,device_id)
SELECT 'long-'||i,$ledger,'expense',101,t,t,t,'test' FROM nums JOIN bench_month ON m=i%120""",
        );
      }
      prev = n;
      await db.close();
      db = open();
      final repo = BillRepository(db);
      final samples = <int>[];
      for (var k = 0; k < 6; k++) {
        final timer = Stopwatch()..start();
        final month = await repo.getMonthSummary(
          start: DateTime(2026, 12),
          end: DateTime(2027),
        );
        samples.add(timer.elapsedMicroseconds);
        expect(month.expenseNetCents, (n ~/ 120) * 101);
      }
      final warm = samples.skip(1).toList()..sort();
      debugPrint(
        'V28 n=$n first_us=${samples.first} median_us=${warm[2]} bytes=${file.lengthSync()} rss=${ProcessInfo.currentRss}',
      );
    }
  }, timeout: const Timeout(Duration(minutes: 8)));
}
