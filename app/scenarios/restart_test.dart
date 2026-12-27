import 'dart:io';

import 'package:chengtuan_ledger/ai/ai_draft_store.dart';
import 'package:chengtuan_ledger/ai/ai_import_job.dart';
import 'package:chengtuan_ledger/ai/bill_review.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_manager.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/sync/sync_backend.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../test/ledger_test_storage.dart';
import 'fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late SharedPreferences prefs;
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('restart_');
    addTearDown(() => tmp.delete(recursive: true));
    // 独立故障测试位于默认 test/ 目录之外，必须隔离本机设置。
    // ignore: invalid_use_of_visible_for_testing_member
    SharedPreferences.setMockInitialValues({'device.id': 'test-device'});
    prefs = await SharedPreferences.getInstance();
  });
  test('L01 先切换到坏库再切到正常账本，队列和重启结果一致', () async {
    final storage = TestStorage(Directory('${tmp.path}/phone'));
    Future<DriftLedgerManager> boot() => bootstrapLedgers(
      prefs: prefs,
      storage: storage,
      backendFactory: (r, mode) => LocalBackend(),
    );
    final m = await boot();
    final bad = await m.create(name: '旧账', mode: LedgerMode.local);
    final good = await m.create(name: '新账', mode: LedgerMode.local);
    storage.broken.add('ledger_${bad.localId}');
    try {
      final first = expectLater(
        m.activate(bad.localId),
        throwsA(isA<FileSystemException>()),
      );
      final next = m.activate(good.localId);
      await Future.wait([first, next]);
      expect(m.active.localId, good.localId);
    } finally {
      await m.close();
    }
    final reopened = await boot();
    addTearDown(reopened.close);
    expect(reopened.active.localId, good.localId);
  });
  for (final manual in [false, true]) {
    test('S06 旧草稿重启后不应重复入账，手动勾选=$manual', () async {
      final a = await ScenarioPhone.create(tmp, 'draft');
      final drafts = AiDraftStore(a.store.rootDir);
      const key = '1797667200000000';
      await drafts.keepImages(key, ['assets/demo/demo_1.png']);
      drafts.write(key, {
        'images': ['0.png'],
        'drafts': [
          {
            'type': 'expense',
            'amount_cents': 1000,
            'category': '餐饮/奶茶',
            'occurred_at': '2026-12-19T10:00:00',
            'image_indexes': [0],
          },
        ],
      });
      Future<ProviderContainer> boot() async {
        final c = ProviderContainer(
          overrides: [
            appDatabaseProvider.overrideWithValue(a.db),
            mediaStoreProvider.overrideWithValue(a.store),
            sharedPreferencesProvider.overrideWithValue(prefs),
          ],
        );
        await c.read(aiJobsProvider.notifier).restored;
        return c;
      }

      final c = await boot();
      final jobs = c.read(aiJobsProvider);
      expect(jobs, hasLength(1));
      final review = c.read(billReviewProvider)(jobs);
      await review.refresh();
      if (manual) {
        review.setSkip(review.entries, true);
        review.setSkip(review.entries, false);
      }
      expect(review.ready, hasLength(1));
      // 只回放提交前的草稿文件，保留已提交数据库，模拟两个存储之间中断。
      final previous = drafts.readAll().single;
      await review.save();
      expect((await a.db.select(a.db.bills).get()).length, 1);
      c.dispose();
      drafts.write(previous.key, previous.json);
      final restarted = await boot();
      addTearDown(restarted.dispose);
      final again = restarted.read(billReviewProvider)(
        restarted.read(aiJobsProvider),
      );
      await again.refresh();
      if (again.ready.isNotEmpty) await again.save();
      expect((await a.db.select(a.db.bills).get()).length, 1);
    });
  }
}
