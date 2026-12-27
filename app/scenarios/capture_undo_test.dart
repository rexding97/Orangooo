// 用旧版截图草稿走真实核对保存和撤销路径。
import 'dart:io';

import 'package:chengtuan_ledger/ai/ai_draft_store.dart';
import 'package:chengtuan_ledger/ai/ai_import_job.dart';
import 'package:chengtuan_ledger/ai/bill_review.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_providers.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _key = '1797667200000000';

Map<String, dynamic> _draft(
  String title,
  int cents, {
  String type = 'expense',
  int? refundOf,
}) => {
  'type': type,
  'amount_cents': cents,
  'title': title,
  'category': type == 'refund' ? null : '餐饮/奶茶',
  'occurred_at': '2026-12-19T10:00:00',
  'refund_of': refundOf,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late AppDatabase db;
  late MediaStore store;
  late SharedPreferences prefs;
  late AiDraftStore drafts;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('once_');
    addTearDown(() => tmp.delete(recursive: true));
    // ignore: invalid_use_of_visible_for_testing_member
    SharedPreferences.setMockInitialValues({'device.id': 'test-device'});
    prefs = await SharedPreferences.getInstance();
    store = MediaStore(tmp);
    await store.ensureDirectories();
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'once');
    addTearDown(db.close);
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    drafts = AiDraftStore(store.rootDir);
  });

  /// 写一份没有草稿编号的旧版草稿文件。
  Future<Map<String, dynamic>> legacy(List<Map<String, dynamic>> list) async {
    await drafts.keepImages(_key, ['assets/demo/demo_1.png']);
    final json = {
      'images': ['0.png'],
      'drafts': list,
    };
    drafts.write(_key, json);
    return json;
  }

  /// 打开一次 App。
  Future<ProviderContainer> boot() async {
    final c = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWithValue(db),
        mediaStoreProvider.overrideWithValue(store),
        sharedPreferencesProvider.overrideWithValue(prefs),
        // 不起同步服务。
        ledgerIdentityProvider.overrideWithValue(LedgerIdentity.local),
      ],
    );
    addTearDown(c.dispose);
    await c.read(aiJobsProvider.notifier).restored;
    return c;
  }

  Future<BillReview> review(ProviderContainer c) async {
    final r = c.read(billReviewProvider)(c.read(aiJobsProvider));
    await r.refresh();
    return r;
  }

  Future<List<Bill>> bills() =>
      (db.select(db.bills)..where((b) => b.deletedAt.isNull())).get();

  for (final edit in [false, true]) {
    test('V25 截图保存后立即撤销，已被手工改动=$edit', () async {
      await legacy([_draft('午饭', 1000)]);
      final saved = await (await review(await boot())).save();
      final id = (await bills()).single.id;
      if (edit) await BillRepository(db).updateTexts(id, note: '人工核对');
      if (edit) {
        await expectLater(saved.undo(), throwsA(isA<ReviewUndoConflict>()));
        expect((await bills()).map((b) => b.note), ['人工核对']);
      } else {
        await saved.undo();
        expect(await bills(), isEmpty);
      }
    });
  }

  test('V29 撤销事务失败后仍能再次撤销', () async {
    await legacy([_draft('午饭', 1000)]);
    final saved = await (await review(await boot())).save();
    await db.customStatement(
      "CREATE TRIGGER stop_delete BEFORE UPDATE OF deleted_at ON bills BEGIN SELECT RAISE(ABORT,'undo blocked'); END",
    );
    await expectLater(
      saved.undo(),
      throwsA(predicate((e) => e.toString().contains('undo blocked'))),
    );
    expect(await bills(), hasLength(1));
    await db.customStatement('DROP TRIGGER stop_delete');
    expect(saved.canUndo, isTrue);
    await saved.undo();
    expect(await bills(), isEmpty);
  });
}
