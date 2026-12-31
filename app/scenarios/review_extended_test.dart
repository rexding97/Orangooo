import 'dart:async';

import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_manager.dart';
import 'package:chengtuan_ledger/sync/sync_backend.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../test/ledger_test_storage.dart';
import '../test/sync_test_helpers.dart';

import 'dart:io';

import 'package:chengtuan_ledger/ai/agent_actions.dart';
import 'package:chengtuan_ledger/ai/assistant_api.dart';
import 'package:chengtuan_ledger/ai/assistant_query_runner.dart';
import 'package:chengtuan_ledger/ai/import/import_file.dart';
import 'package:chengtuan_ledger/ai/import/import_workspace.dart';
import 'package:chengtuan_ledger/data/cloud_backup/cloud_backup.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_storage.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/repositories/account_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/refund_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';

import '../test/p2p_test_helpers.dart' as peer;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late MediaStore media;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('ledger_extended');
    addTearDown(() => dir.delete(recursive: true));
    media = MediaStore(dir);
  });
  test('Y11 进度文件截断后保留备份开关或提示异常', () {
    CloudBackupState.load(media)
      ..enabled = true
      ..pending = 3
      ..save();
    expect(CloudBackupState.load(media).pending, 3);
    CloudBackupState.fileOf(media).writeAsStringSync('{"enabled":');
    final state = CloudBackupState.load(media);
    expect(state.enabled || state.lastError.isNotEmpty, isTrue);
  });
  test('Y12 三机分批断线重放后检查超额退款和冲突提示', () async {
    final devices = <peer.P2pDevice>[];
    for (final name in ['A', 'B', 'C']) {
      final d = await peer.P2pDevice.open(name);
      addTearDown(d.close);
      devices.add(d);
    }
    final db = devices.first.db;
    final date = DateTime(2026, 1, 2);
    await BillRepository(db).createBill(
      ledgerId: (await db.select(db.ledgers).getSingle()).id,
      type: BillType.expense,
      amountCents: 10000,
      occurredAt: date,
    );
    await peer.settle(devices);
    for (final d in devices) {
      final id = (await d.db.select(d.db.bills).getSingle()).id;
      for (var i = 0; i < 2; i++) {
        await RefundRepository(d.db).addRefund(
          billId: id,
          amountCents: 2000,
          occurredAt: date.add(Duration(days: i)),
        );
      }
    }
    await peer.pull(devices.last, devices.first, limit: 1, stopAfter: 1);
    await peer.settle(devices);
    final before = await devices.first.snapshot();
    await peer.settle(devices.reversed.toList());
    for (final d in devices) {
      expect(await d.snapshot(), before);
      final rows = await d.db.select(d.db.refunds).get();
      final total = rows
          .where((r) => r.deletedAt == null)
          .fold<int>(0, (s, r) => s + r.amount);
      final conflicts = await d.conflicts();
      debugPrint(
        'Y12 ${d.name} rows=${rows.length} refund=$total conflicts=${conflicts.length}',
      );
      // 2026-12-27 用户定的规则：不要求冲突记录。六条退款都保留，超额按 0 计并标「待核对」。
      expect(rows.where((r) => r.deletedAt == null), hasLength(6));
      final over = await BillRepository(d.db).getOverBills();
      expect(over.single.overCents, 2000);
      expect(over.single.netAmountCents, 0);
    }
  });
  test('Y14 旧库迁移建索引失败后移除障碍并重开', () async {
    final file = File('test/fixtures/ledger_v2.sqlite')
        .copySync('${dir.path}/old.db');
    const index = 'idx_accounts_ledger_sort';
    final broken = AppDatabase(
      NativeDatabase(file, setup: (s) => s.execute('CREATE TABLE $index(x)')),
      deviceId: 'review',
    );
    try {
      await expectLater(
        broken.customSelect('SELECT 1').get(),
        throwsA(predicate((e) => e.toString().contains(index))),
      );
    } finally {
      await broken.close();
    }
    final db = AppDatabase(
      NativeDatabase(
        file,
        setup: (s) {
          debugPrint(
            'Y14 before retry ${s.select("PRAGMA user_version").first}',
          );
          s.execute('DROP TABLE $index');
        },
      ),
      deviceId: 'review',
    );
    addTearDown(db.close);
    Future<Object?> scalar(String sql) async =>
        (await db.customSelect(sql).getSingle()).data.values.single;
    expect(await scalar('PRAGMA integrity_check'), 'ok');
    expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    expect(await scalar('PRAGMA user_version'), db.schemaVersion);
    for (final entry in {'bills': 2, 'refunds': 1, 'attachments': 1, 'moments': 0}.entries) {
      expect(await scalar('SELECT COUNT(*) FROM ${entry.key}'), entry.value);
    }
    expect(
      await scalar('SELECT COUNT(*) FROM bills WHERE excluded = 0 AND main_uuid IS NULL'),
      2,
    );
    final triggers = await db.customSelect(
      "SELECT name FROM sqlite_master WHERE type='trigger' AND name GLOB 'trg_p2p_*'",
    ).get();
    expect(
      triggers.map((row) => row.read<String>('name')),
      unorderedEquals([
        for (final table in AppDatabase.syncTables)
          for (final op in ['insert', 'update', 'delete']) 'trg_p2p_${table}_$op',
      ]),
    );
  });
  test('Y16 删除首账媒体后清理该账的备份状态', () async {
    CloudBackupState.load(media)
      ..enabled = true
      ..save();
    final other = File('${dir.path}/other')..writeAsStringSync('keep');
    await deleteMediaFiles(dir, '');
    expect(other.readAsStringSync(), 'keep');
    expect(CloudBackupState.fileOf(media).existsSync(), isFalse);
  });
  for (final n in [100, 1000, 5000]) {
    test('Y19 分批刷写 $n 个附件进度', () {
      final state = CloudBackupState.load(media);
      var bytes = 0;
      final file = CloudBackupState.fileOf(media);
      final timer = Stopwatch()..start();
      for (var i = 1; i <= n; i++) {
        if (state.markUploaded(i.toRadixString(16).padLeft(64, '0'))) {
          bytes += file.lengthSync();
        }
      }
      // 与正常结束路径一致，最后一个不足整批的部分也要保存。
      state.save();
      bytes += file.lengthSync();
      timer.stop();
      debugPrint(
        'Y19 n=$n total=$bytes final=${file.lengthSync()} ms=${timer.elapsedMilliseconds}',
      );
      expect(CloudBackupState.load(media).uploaded, state.uploaded);
    });
  }
  test('Y12 模拟服务器三台设备离线各退 40 元，合并后不得静默出现负支出', () async {
    final backend = FakeSyncBackend();
    Future<TestDevice> phone(String name) async {
      final d = await createTestDevice(backend, name);
      addTearDown(d.dispose);
      await d.service.login(
        serverUrl: 'https://ledger.test',
        username: 'demo',
        password: 'demo-pass',
      );
      await syncUntilIdle(d);
      return d;
    }

    final a = await phone('first');
    await addTestBill(
      a,
      merchant: '晚餐',
      amountCents: 10000,
      attachmentCount: 0,
    );
    await syncUntilIdle(a);
    final b = await phone('second');
    final c = await phone('third');
    backend.online = false;
    for (final d in [a, b, c]) {
      final bill = (await activeBills(d)).single;
      await RefundRepository(d.db).addRefund(
        billId: bill.id,
        amountCents: 4000,
        occurredAt: DateTime(2026, 12, 19),
      );
    }
    backend.online = true;
    for (final d in [a, b, c, c, b, a, a, b, c]) {
      await syncUntilIdle(d);
      expect(d.service.lastError, isNull);
    }
    final nets = <int>[];
    for (final d in [a, b, c]) {
      final items = await BillRepository(d.db)
          .getMonthSummary(start: DateTime(2026, 12), end: DateTime(2027));
      nets.add(items.expenseNetCents);
      // 2026-12-27 用户定的规则：超额按 0 计并标「待核对」，每端都查得出差额。
      final over = await BillRepository(d.db).getOverBills();
      expect(over.single.overCents, 2000);
    }
    debugPrint('Y12 monthly net cents: $nets');
    expect(nets.toSet(), hasLength(1));
    expect(nets.first, greaterThanOrEqualTo(0), reason: '超过原金额的合并结果必须显式处理');
  });

  test('Y16 切到第二本时阻塞媒体初始化再切第三本并重启', () async {
    // ignore: invalid_use_of_visible_for_testing_member
    SharedPreferences.setMockInitialValues({'device.id': 'review'});
    final prefs = await SharedPreferences.getInstance();
    final storage = TestStorage(dir);
    Future<DriftLedgerManager> boot() => bootstrapLedgers(
      prefs: prefs,
      storage: storage,
      backendFactory: (r, mode) => LocalBackend(),
    );
    final m = await boot();
    late String last;
    try {
      final b = await m.create(name: 'B', mode: LedgerMode.local);
      final c = await m.create(name: 'C', mode: LedgerMode.local);
      final entered = Completer<void>(), release = Completer<void>();
      storage.beforeMedia = (_) async {
        storage.beforeMedia = null;
        entered.complete();
        await release.future;
      };
      final first = m.activate(b.localId);
      await entered.future.timeout(const Duration(seconds: 5));
      final second = m.activate(c.localId);
      release.complete();
      await first;
      await second;
      last = c.localId;
      expect(m.active.localId, last);
    } finally {
      await m.close();
    }
    final reopened = await boot();
    addTearDown(reopened.close);
    expect(reopened.active.localId, last);
  });
  group('业务', () {
    late AppDatabase db;
    late int ledger;
    setUp(() async {
      db = AppDatabase(NativeDatabase.memory(), deviceId: 'review');
      addTearDown(db.close);
      await seedIfNeeded(db, now: DateTime(2026));
      ledger = (await db.select(db.ledgers).getSingle()).id;
    });
    test('Y13 助手撤销改账户时旧账户已删除', () async {
      final accounts = AccountRepository(db);
      final old = await accounts.createAccount(ledgerId: ledger, name: '旧账户');
      await accounts.createAccount(ledgerId: ledger, name: '新账户');
      final id = await BillRepository(db).createBill(
        ledgerId: ledger,
        type: BillType.expense,
        amountCents: 500,
        occurredAt: DateTime(2026),
        accountId: old,
        account: '旧账户',
      );
      final agent = AgentActionExecutor(db);
      const name = 'bill.update';
      final result = await agent.execute(
        await agent.prepare(
          AgentAction(
            id: '1',
            name: name,
            risk: agentActionRisk(name),
            arguments: {
              'bill_id': id,
              'patch': {'account': '新账户'},
            },
          ),
        ),
      );
      await accounts.deleteAccount(old);
      try {
        await agent.undo(result.undo);
      } on AgentActionException catch (e) {
        debugPrint('$e');
      }
      expect((await db.select(db.bills).getSingle()).accountId, isNot(old));
    });
    for (final date in [DateTime(2024, 2, 29), DateTime(2100, 12, 31)]) {
      test('Y17 全部时间和指定日对账 $date', () async {
        await BillRepository(db).createBill(
          ledgerId: ledger,
          type: BillType.expense,
          amountCents: 501,
          occurredAt: date,
        );
        Future<int> net(AssistantRange r) async => (await runAssistantQuery(
          db,
          AssistantQuery(type: 'all', ranges: [r]),
        )).ranges.single.expenseNet;
        expect(
          await net(AssistantRange(label: 'day', start: date, end: date)),
          501,
        );
        expect(await net(AssistantRange.all()), 501);
      });
    }
    test('Y18 同行同金额拆分后只取消一家商户', () async {
      final w = ImportWorkspace(
        id: 'review',
        db: db,
        file: ImportFile(
          name: 'sample.csv',
          tables: [
            ImportTable('样例', [
              ['日期', '金额'],
              ['2026-01-01', '20'],
            ]),
          ],
        ),
      );
      await w.open();
      const script =
          """draft = ['甲','乙'].map(m=>({row:2,time:'2026-01-01',type:'expense',amount:10,title:'午餐',merchant:m,category:'餐饮/正餐'}));""";
      await w.run(script);
      expect(w.chosen, hasLength(2));
      w.ready.first.pick(false);
      expect(w.chosen.single.merchant, '乙');
      final rerun = await w.run("draft = draft.reverse();");
      expect(rerun.containsKey('report'), isTrue);
      expect(w.ready.first.merchant, '乙');
      expect(w.chosen.map((b) => b.merchant), ['乙']);
    });
  });
}
