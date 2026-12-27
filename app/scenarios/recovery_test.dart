import 'dart:io';

import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';

import '../test/sync_test_helpers.dart';
import 'fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('recovery');
    addTearDown(() => tmp.delete(recursive: true));
  });
  test('S07 三端离线新增，推送中断后乱序重连', () async {
    final backend = FakeSyncBackend();
    final devices = <TestDevice>[];
    for (final name in ['alpha', 'beta', 'gamma']) {
      final d = await createTestDevice(backend, name);
      addTearDown(d.dispose);
      devices.add(d);
      await d.service.login(
        serverUrl: 'https://ledger.test',
        username: 'demo',
        password: 'demo-pass',
      );
      await syncUntilIdle(d);
    }
    backend.online = false;
    final expected = <String, int>{};
    for (final (i, d) in devices.indexed) {
      await addTestBill(
        d,
        merchant: 'store-$i',
        amountCents: 100 + i,
        attachmentCount: 0,
      );
      expected[(await activeBills(d)).single.uuid] = 100 + i;
    }
    backend.online = true;
    backend.duringPush = () async {
      backend.online = false;
    };
    await syncUntilIdle(devices.first);
    expect(devices.first.service.lastError, isNotNull);
    backend.online = true;
    for (final n in [2, 0, 1, 1, 0, 2]) {
      await syncUntilIdle(devices[n]);
      expect(devices[n].service.lastError, isNull);
    }
    for (final d in devices) {
      final rows = await activeBills(d);
      expect(rows, hasLength(3));
      expect({for (final row in rows) row.uuid: row.amount}, expected);
    }
  });
  test('D02 SQLite 写满时账单与出队记录一起回滚，解除限制后可再写', () async {
    final db = (await ScenarioPhone.create(tmp, 'disk')).db;
    Future<int> count(String table) async =>
        (await db.customSelect('SELECT count(*) AS n FROM $table').getSingle())
            .read<int>('n');
    final before = await count('sync_outbox');
    final pages = (await db.customSelect('PRAGMA page_count').getSingle())
        .read<int>('page_count');
    await db.customStatement('PRAGMA max_page_count=$pages');
    Future<void> write(int size) => db.transaction(() async {
      await db.customStatement("""INSERT INTO bills(uuid,ledger_id,type,amount,occurred_at,created_at,updated_at,device_id)
 VALUES ('disk',1,'expense',100,1700000000,1700000000,1700000000,'test')""");
      await db.customStatement(
        "UPDATE bills SET note=zeroblob($size) WHERE uuid='disk'",
      );
    });
    await expectLater(
      write(4194304),
      throwsA(predicate((e) => e.toString().contains('full'))),
    );
    expect(await count('bills'), 0);
    expect(await count('sync_outbox'), before);
    await db.customStatement('PRAGMA max_page_count=100000');
    await write(5);
    expect(await count('bills'), 1);
    expect(await count('sync_outbox'), greaterThan(before));
  });
  test('P04 月账单加载与无关存钱表通知', () async {
    final db = (await ScenarioPhone.create(tmp, 'list')).db;
    final repo = BillRepository(db);
    final start = DateTime(2023, 11), end = DateTime(2023, 12);
    int prev = 0;
    for (final n in [1000, 10000, 20000]) {
      await db.customStatement(
        """WITH RECURSIVE nums(i) AS (SELECT ${prev + 1} UNION ALL SELECT i+1 FROM nums WHERE i<$n)
 INSERT INTO bills(uuid,ledger_id,type,amount,occurred_at,created_at,updated_at,device_id)
 SELECT 'list-'||i,1,'expense',100,1700000000,1700000000,1700000000,'test' FROM nums""",
      );
      prev = n;
      final samples = <int>[];
      for (int i = 0; i < 6; i++) {
        final sw = Stopwatch()..start();
        final rows = await repo.getBillList(start: start, end: end);
        if (i > 0) samples.add(sw.elapsedMicroseconds);
        expect(rows, hasLength(n));
      }
      samples.sort();
      debugPrint('P04 n=$n median_ms=${samples[2] / 1000}');
    }
    var emissions = 0;
    final stream = repo.watchBillList(start: start, end: end);
    await for (final rows in stream.timeout(
      const Duration(seconds: 5),
      onTimeout: (sink) => sink.close(),
    )) {
      expect(rows, hasLength(20000));
      if (++emissions == 1) {
        db.markTablesUpdated([db.savingsGoals]);
      } else {
        break;
      }
    }
    expect(emissions, greaterThanOrEqualTo(1));
    debugPrint('P04 extra_emissions=${emissions - 1}');
  });
}
