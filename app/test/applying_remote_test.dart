import 'dart:io';

import 'package:chengtuan_ledger/data/accounts/account_defaults.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/sync/sync_engine.dart';
import 'package:chengtuan_ledger/sync/sync_models.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:sqlite3/sqlite3.dart' as sqlite;

/// 每执行完一条语句就把数据库文件（连同回滚日志）原样拷走一份，
/// 等于「App 刚好在这一刻被杀」，再打开拷贝看留下了什么。
class _KillAfterEachStatement extends QueryInterceptor {
  _KillAfterEachStatement(this.file);
  final File file;
  bool on = false;
  int kills = 0;
  final List<String> leftovers = [];

  void _snapshot(String statement) {
    if (!on) return;
    kills++;
    final copy = '${file.path}.killed';
    file.copySync(copy);
    final journal = File('${file.path}-journal');
    if (journal.existsSync()) journal.copySync('$copy-journal');
    final db = sqlite.sqlite3.open(copy);
    try {
      final rows = db.select(
        "SELECT key FROM sync_meta WHERE key IN ('applying_remote', 'stamp_origin')",
      );
      if (rows.isNotEmpty) leftovers.add(statement);
    } finally {
      db.close();
      for (final path in [copy, '$copy-journal']) {
        if (File(path).existsSync()) File(path).deleteSync();
      }
    }
  }

  @override
  Future<void> runCustom(QueryExecutor executor, String statement, List<Object?> args) async {
    await super.runCustom(executor, statement, args);
    _snapshot(statement);
  }

  @override
  Future<void> commitTransaction(TransactionExecutor inner) async {
    await super.commitTransaction(inner);
    _snapshot('COMMIT');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late File file;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('applying_remote_');
    file = File('${dir.path}/ledger.sqlite');
  });
  tearDown(() => dir.deleteSync(recursive: true));

  const login = LoginResult(
    token: 't',
    userUuid: 'u',
    username: 'demo',
    display: 'Demo',
    memberUuid: 'member-demo',
    ledgerUuid: 'ledger-home',
    ledgerName: 'home',
  );

  test('写远端数据的任何一步被杀，applying_remote 都不会留在库里', () async {
    final killer = _KillAfterEachStatement(file);
    final db = AppDatabase(NativeDatabase(file).interceptWith(killer), deviceId: 'd');
    addTearDown(db.close);
    await seedIfNeeded(db);
    final engine = SyncEngine(db: db, mediaStore: MediaStore(dir));
    final steps = <String, Future<void> Function()>{
      'prepareLedgerForLogin': () =>
          engine.prepareLedgerForLogin(ledgerUuid: 'ledger-home', ledgerName: 'home'),
      'applyRemoteRecords': () => engine.applyRemoteRecords(const [
            SyncRecord(
              table: 'item_types',
              uuid: 'type-1',
              rev: 1,
              updatedAt: '2026-12-01T00:00:00.000Z',
              deviceId: 'other',
              data: {'ledger_uuid': 'ledger-home', 'name': '玩具', 'sort': 0},
            ),
          ]),
      'mergeLocalDataAfterFirstPull': () =>
          engine.mergeLocalDataAfterFirstPull(login: login, remoteUuids: const {}),
      'backfillAccounts': () => backfillAccounts(db),
      'clearLocalBusinessData': engine.clearLocalBusinessData,
    };
    for (final MapEntry(:key, :value) in steps.entries) {
      killer
        ..on = true
        ..kills = 0
        ..leftovers.clear();
      await value();
      killer.on = false;
      expect(killer.kills, greaterThan(0), reason: key);
      expect(killer.leftovers, isEmpty, reason: key);
    }
  });

  test('旧版本已经留下的标记，打开数据库时清掉，之后的修改照常进同步队列', () async {
    var db = AppDatabase(NativeDatabase(file), deviceId: 'd');
    await seedIfNeeded(db);
    for (final key in ['applying_remote', 'stamp_origin']) {
      await db.customStatement("INSERT INTO sync_meta (key, value) VALUES ('$key', '1')");
    }
    await db.customStatement('DELETE FROM sync_outbox');
    await db.close();

    db = AppDatabase(NativeDatabase(file), deviceId: 'd');
    addTearDown(db.close);
    await db.customStatement("UPDATE ledgers SET name = '改名'");
    expect(await db.select(db.syncMeta).get(), isEmpty);
    expect((await db.select(db.syncOutbox).get()).map((o) => o.tableKey), ['ledgers']);
  });
}
