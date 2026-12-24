import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/repositories/stream_utils.dart';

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
