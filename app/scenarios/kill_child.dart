// 第十轮的子进程：打开磁盘账本，执行一个写操作，在指定的 SQL 上杀掉自己。
//
// 文件名不带 _test，`flutter test scenarios` 不会把它当场景跑；只由
// kill_test.dart 通过环境变量 [jobEnv] 指定任务后启动。
import 'dart:convert';
import 'dart:io';

import 'package:chengtuan_ledger/ai/assistant_controller.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_providers.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const jobEnv = 'LEDGER_KILL_JOB';

/// 打开磁盘账本。连接参数和 App 一样走默认值；[setup] 只用来注册注入函数。
AppDatabase openDisk(String path, {DatabaseSetup? setup}) => AppDatabase(
  NativeDatabase(File(path), setup: setup),
  deviceId: 'kill-test',
);

/// 重建控制器，相当于重开 App 后进入助手页面。
Future<ProviderContainer> bootAssistant(AppDatabase db) async {
  // ignore: invalid_use_of_visible_for_testing_member
  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  final c = ProviderContainer(
    overrides: [
      appDatabaseProvider.overrideWithValue(db),
      sharedPreferencesProvider.overrideWithValue(prefs),
      ledgerIdentityProvider.overrideWithValue(LedgerIdentity.local),
    ],
  );
  await c.read(assistantProvider.notifier).syncWithStorage();
  return c;
}

Future<void> runOperation(AppDatabase db, Map<String, dynamic> job) async {
  final bills = BillRepository(db);
  switch (job['op'] as String) {
    case 'upgrade':
      await db.customSelect('SELECT 1').get();
    case 'confirm' || 'undo':
      final c = await bootAssistant(db);
      final ctl = c.read(assistantProvider.notifier);
      if (job['op'] == 'confirm') {
        await ctl.confirmAction(1, 'a');
      } else {
        await ctl.undoAction(1, 'a');
      }
      await ctl.syncWithStorage(); // 等对话卡片落盘。
      c.dispose();
    case 'create':
      await bills.createBill(
        ledgerId: job['ledger'] as int,
        type: BillType.expense,
        amountCents: 2500,
        occurredAt: DateTime(2026, 12, 2),
        title: '团子的午饭',
        tagIds: (job['tags'] as List).cast<int>(),
      );
    case 'delete':
      await bills.softDeleteBill(job['bill'] as int);
    case 'retag':
      final bill = (await bills.getBill(job['bill'] as int))!;
      await bills.updateBill(
        id: bill.id,
        type: bill.type,
        amountCents: 12000,
        categoryId: bill.categoryId,
        account: bill.account,
        occurredAt: bill.occurredAt,
        note: '橙子改过',
        merchant: bill.merchant,
        tagIds: (job['tags'] as List).cast<int>(),
      );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final raw = Platform.environment[jobEnv];
  test('第十轮子进程', () async {
    // jobs 只有不杀进程的对照会给多个。
    for (final job in (jsonDecode(raw!) as List).cast<Map<String, dynamic>>()) {
      final triggers = (job['triggers'] as List? ?? const []).cast<String>();
      var hits = 0;
      final db = openDisk(
        job['db'] as String,
        setup: (sqlite) {
          sqlite.createFunction(
            functionName: 'die',
            directOnly: false,
            function: (_) {
              if (++hits < (job['nth'] as int? ?? 1)) return null;
              File(job['hit'] as String).writeAsStringSync('$pid', flush: true);
              // 只杀本进程（flutter_tester 子进程）。
              Process.killPid(pid, ProcessSignal.sigkill);
              sleep(const Duration(seconds: 30));
              return null;
            },
          );
          // 升级发生在第一条语句之前，它的断点要在打开连接时就装好。
          for (final sql in (job['setup'] as List? ?? const []).cast<String>()) {
            sqlite.execute(sql);
          }
        },
      );
      for (var i = 0; i < triggers.length; i++) {
        await db.customStatement(
          'CREATE TEMP TRIGGER kill_$i ${triggers[i]} BEGIN SELECT die(); END',
        );
      }
      await runOperation(db, job);
      await db.close();
      File(job['done'] as String).writeAsStringSync('done', flush: true);
    }
  }, skip: raw == null ? '只由 kill_test.dart 启动' : false);
}
