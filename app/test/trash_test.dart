// 回收站：三天内删掉的账单和不要了的识别都列出来，能放回去。
import 'dart:io';

import 'package:drift/drift.dart' show driftRuntimeOptions, Value;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/ai/ai_draft_store.dart';
import 'package:chengtuan_ledger/ai/ai_import_job.dart';
import 'package:chengtuan_ledger/core/theme/app_themes.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/bill_merge.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/ledger_repository.dart';
import 'package:chengtuan_ledger/data/repositories/refund_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/features/trash/trash_page.dart';

import 'ledger_ui_fakes.dart';
import 'test_fonts.dart';

void main() {
  setUpAll(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    await loadTestFonts();
  });

  test('还留多久、叫什么，说得清楚', () {
    final at = DateTime(2026, 12, 28, 10);
    expect(trashLeftLabel(at, at), '还留 3 天');
    expect(trashLeftLabel(at, DateTime(2026, 12, 29, 9)), '还留 3 天');
    expect(trashLeftLabel(at, DateTime(2026, 12, 29, 11)), '还留 2 天');
    expect(trashLeftLabel(at, DateTime(2026, 12, 31, 4)), '还留 6 小时');
    expect(trashLeftLabel(at, DateTime(2026, 12, 31, 9, 30)), '不到 1 小时就清掉');

    TrashedDraft of(Map<String, dynamic> json) => (key: 'k', at: at, json: json, images: const ['a', 'b']);
    expect(trashedDraftTitle(of({'pending': true})), '2 张还没识别的截图');
    expect(trashedDraftTitle(of({'drafts': [{'title': '奶茶', 'amount_cents': 1800}]})), '奶茶 ¥18.00');
    expect(
      trashedDraftTitle(of({'drafts': [{'type': 'income', 'merchant': '团子', 'amount_cents': 500}, {'title': '午饭'}]})),
      '收入 团子 ¥5.00 等 2 笔',
    );
    expect(trashedDraftTitle(of({'drafts': [{'title': ' ', 'amount_cents': 0}]})), '一笔没认全的');
  });

  group('账单', () {
    late AppDatabase db;
    late BillRepository bills;
    late int ledgerId;
    final day = DateTime(2026, 12, 18, 12);

    setUp(() async {
      db = AppDatabase(NativeDatabase.memory(), deviceId: 'dev-a');
      await seedIfNeeded(db, now: DateTime(2026, 12, 1));
      ledgerId = (await LedgerRepository(db).getDefaultLedger()).id;
      bills = BillRepository(db);
    });
    tearDown(() => db.close());

    Future<int> add(String title, int cents) =>
        bills.createBill(ledgerId: ledgerId, type: BillType.expense, amountCents: cents, occurredAt: day, title: title);

    test('只列三天内删的，最近删的在前；放回去退款也跟着回来', () async {
      final old = await add('上周删的', 100);
      final lunch = await add('午饭', 2500);
      final tea = await add('奶茶', 1800);
      await add('还在的', 900);
      await RefundRepository(db).addRefund(billId: lunch, amountCents: 500, occurredAt: day);
      await bills.softDeleteBill(old);
      await bills.softDeleteBill(lunch);
      await bills.softDeleteBill(tea);
      final now = DateTime.now();
      Future<void> deletedAt(int id, DateTime at) async {
        // 连退款、图片一起往前挪，和当时删的时间保持一致。
        for (final table in ['bills', 'refunds']) {
          await db.customStatement(
            'UPDATE $table SET deleted_at = ? WHERE ${table == 'bills' ? 'id' : 'bill_id'} = ?',
            [at.millisecondsSinceEpoch ~/ 1000, id],
          );
        }
      }

      await deletedAt(old, now.subtract(const Duration(days: 4)));
      await deletedAt(lunch, now.subtract(const Duration(days: 1)));

      final listed = await bills.getDeletedBills(since: now.subtract(const Duration(days: 3)));
      expect([for (final b in listed) b.title], ['奶茶', '午饭']);

      expect(await bills.restoreBills([lunch]), 1);
      final back = await bills.getBillDetail(lunch);
      expect((back!.bill.amount, back.refundedCents), (2500, 500));
      expect([for (final b in await bills.getDeletedBills(since: now.subtract(const Duration(days: 3)))) b.title], ['奶茶']);
    });

    test('合并掉的几笔也在回收站里；家人删了同步过来的同样列出来', () async {
      final a = await add('定金', 1000);
      final b = await add('尾款', 4000);
      await BillMerger(db).merge([a, b]);
      final since = DateTime.now().subtract(const Duration(days: 3));
      expect([for (final d in await bills.getDeletedBills(since: since)) d.title], ['定金']);

      // 别的手机删的：这边只是把那一行标成已删。
      final c = await add('家人删的', 300);
      await (db.update(db.bills)..where((x) => x.id.equals(c))).write(
        BillsCompanion(deletedAt: Value(DateTime.now()), deviceId: const Value('other-phone')),
      );
      expect([for (final d in await bills.getDeletedBills(since: since)) d.title], containsAll(['定金', '家人删的']));
    });
  });

  testWidgets('页面：两类都列出来，放回去就从这里消失；识别可以现在就删掉', (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 1.3;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    late AppDatabase db;
    late Directory dir;
    late MediaStore store;
    late SharedPreferences prefs;
    late int lunch;
    final now = DateTime.now();
    await tester.runAsync(() async {
      SharedPreferences.setMockInitialValues({});
      prefs = await SharedPreferences.getInstance();
      dir = await Directory.systemTemp.createTemp('trash_page_');
      store = MediaStore(dir);
      await store.ensureDirectories();
      db = AppDatabase(NativeDatabase.memory(), deviceId: 'test');
      await seedIfNeeded(db, now: DateTime(2026, 12, 1));
      final bills = BillRepository(db);
      lunch = await bills.createBill(
        ledgerId: (await LedgerRepository(db).getDefaultLedger()).id,
        type: BillType.expense, amountCents: 2500, occurredAt: DateTime(2026, 12, 18, 12), title: '午饭',
      );
      await bills.softDeleteBill(lunch);
      // 两次不要了的识别：一次认出了一笔，一次还没识别。
      final drafts = AiDraftStore(dir);
      for (final (key, json) in [
        ('1000', {'mode': 'auto', 'images': ['0.jpg'], 'originals': [null], 'drafts': [{'type': 'expense', 'amount_cents': 1800, 'title': '奶茶', 'image_indexes': [0]}]}),
        ('2000', {'pending': true, 'mode': 'auto', 'images': ['0.jpg'], 'originals': [null]}),
      ]) {
        final folder = Directory(p.join(dir.path, 'ai_drafts', key))..createSync(recursive: true);
        File(p.join(folder.path, '0.jpg')).writeAsBytesSync([1, 2, 3]);
        drafts
          ..write(key, json)
          ..trash(key, now: now.subtract(Duration(hours: key == '1000' ? 1 : 50)));
      }
    });
    final container = ProviderContainer(overrides: [
      sharedPreferencesProvider.overrideWithValue(prefs),
      appDatabaseProvider.overrideWithValue(db),
      mediaStoreProvider.overrideWithValue(store),
    ]);
    addTearDown(() async {
      container.dispose();
      await db.close();
      dir.deleteSync(recursive: true);
    });
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(theme: buildAppTheme(themeSpecById('')), home: const TrashPage()),
      ),
    );
    Future<void> wait() async {
      for (var i = 0; i < 4; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
        await settle(tester);
      }
    }

    await wait();
    expect(find.text('不要了的识别（2）'), findsOneWidget);
    expect(find.text('奶茶 ¥18.00'), findsOneWidget);
    expect(find.text('1 张还没识别的截图'), findsOneWidget);
    // 50 小时前丢的，还剩 22 小时不到一点。
    expect(find.textContaining(RegExp(r'还留 2[12] 小时')), findsOneWidget);
    expect(find.text('删掉的账单（1）'), findsOneWidget);
    expect(find.text('午饭 ¥25.00'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 账单放回去。
    await tester.tap(key('trash-bill-$lunch-restore'));
    await wait();
    expect(find.text('午饭 ¥25.00'), findsNothing);
    expect(find.textContaining('放回账本了'), findsOneWidget);
    expect((await tester.runAsync(() => BillRepository(db).getBill(lunch))), isNotNull);

    // 识别放回待核对。
    await tester.tap(key('trash-draft-1000-restore'));
    await wait();
    expect(find.text('奶茶 ¥18.00'), findsNothing);
    final waiting = container.read(aiJobsProvider);
    expect(waiting.single.drafts!.single.title, '奶茶');

    // 另一份现在就删掉：要确认。
    await tester.tap(key('trash-draft-2000-drop'));
    await wait();
    await tester.tap(key('trash-drop-confirm'));
    await wait();
    expect(key('trash-empty'), findsOneWidget);
    expect(Directory(p.join(dir.path, 'ai_drafts_trash', '2000')).existsSync(), isFalse);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  });
}
