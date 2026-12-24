import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/app.dart';
import 'package:chengtuan_ledger/core/router/app_router.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/core/widgets/svg_asset_cache.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/features/add_bill/add_bill_page.dart';
import 'package:chengtuan_ledger/features/bill_detail/bill_detail_page.dart';
import 'package:chengtuan_ledger/features/reimbursement/reimbursement_page.dart';

import 'test_fonts.dart';

Future<void> _settle(WidgetTester tester, [int rounds = 6]) async {
  for (var i = 0; i < rounds; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump();
  }
  await tester.pumpAndSettle();
}

Future<({ProviderContainer container, AppDatabase db, Directory dir})> _pumpApp(
  WidgetTester tester, {
  Future<void> Function(AppDatabase db)? prepare,
}) async {
  tester.view.physicalSize = const Size(780, 1688);
  tester.view.devicePixelRatio = 2.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  late SharedPreferences prefs;
  late Directory tmpDir;
  late MediaStore store;
  late AppDatabase db;
  await tester.runAsync(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    tmpDir = await Directory.systemTemp.createTemp('chengtuan_reimburse_');
    store = MediaStore(Directory('${tmpDir.path}/support'));
    await store.ensureDirectories();
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'device-reimburse');
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    if (prepare != null) await prepare(db);
  });
  final container = ProviderContainer(overrides: [
    sharedPreferencesProvider.overrideWithValue(prefs),
    appDatabaseProvider.overrideWithValue(db),
    mediaStoreProvider.overrideWithValue(store),
  ]);
  addTearDown(() async {
    container.dispose();
    await db.close();
    if (tmpDir.existsSync()) {
      try {
        tmpDir.deleteSync(recursive: true);
      } catch (_) {}
    }
  });
  await tester.pumpWidget(
    UncontrolledProviderScope(container: container, child: const ChengtuanApp()),
  );
  await tester.pumpAndSettle(const Duration(milliseconds: 100));
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
  await tester.pumpAndSettle(const Duration(milliseconds: 100));
  return (container: container, db: db, dir: tmpDir);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await loadTestFonts();
    await SvgAssetCache.preload();
  });

  testWidgets('报销管理：汇总、筛选、设为已报销、改回待报销', (tester) async {
    final now = DateTime.now();
    late int pendingId;
    late int doneId;
    final h = await _pumpApp(tester, prepare: (db) async {
      final ledger = (await db.select(db.ledgers).get()).first;
      final cat = (await db.select(db.categories).get())
          .firstWhere((c) => c.name == '餐饮' && c.kind == CategoryKind.expense);
      final repo = BillRepository(db);
      pendingId = await repo.createBill(
        ledgerId: ledger.id,
        type: BillType.expense,
        amountCents: 10000,
        categoryId: cat.id,
        occurredAt: DateTime(now.year, now.month, 10, 12),
        title: '差旅打车',
      );
      await repo.updateReimbursement(billId: pendingId, status: ReimburseStatus.pending);
      doneId = await repo.createBill(
        ledgerId: ledger.id,
        type: BillType.expense,
        amountCents: 30000,
        categoryId: cat.id,
        occurredAt: DateTime(now.year, now.month, 11, 12),
        title: '客户招待',
      );
      await repo.updateReimbursement(
        billId: doneId,
        status: ReimburseStatus.done,
        reimbursedCents: 25000,
        reimbursedAt: DateTime(now.year, now.month, 12),
        reimburseNote: '报 250',
      );
    });
    final router = h.container.read(appRouterProvider);
    router.push(AppRoutes.settingsReimbursement);
    await _settle(tester);
    expect(find.byType(ReimbursementPage), findsOneWidget);
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('reimburse-pending-total'))).data,
      '¥100.00',
    );
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('reimburse-done-total'))).data,
      '¥250.00',
    );
    expect(find.byKey(ValueKey('reimburse-card-$pendingId')), findsOneWidget);
    expect(find.byKey(ValueKey('reimburse-card-$doneId')), findsNothing);

    // 待报销 → 设为已报销（弹窗默认已填好金额）。
    await tester.tap(find.byKey(ValueKey('reimburse-done-action-$pendingId')));
    await tester.pumpAndSettle();
    expect(find.text('报销设置'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('reimburse-save')));
    await _settle(tester);
    var bill = await BillRepository(h.db).getBill(pendingId);
    expect(bill!.reimburseStatus, ReimburseStatus.done);
    expect(bill.reimbursedAmount, 10000);

    // 切到已报销标签，两笔都在；把第一笔改回待报销。
    await tester.tap(find.byKey(const ValueKey('reimburse-tab-done')));
    await _settle(tester);
    expect(find.byKey(ValueKey('reimburse-card-$pendingId')), findsOneWidget);
    expect(find.byKey(ValueKey('reimburse-card-$doneId')), findsOneWidget);
    await tester.tap(find.byKey(ValueKey('reimburse-pending-action-$pendingId')));
    await _settle(tester);
    bill = await BillRepository(h.db).getBill(pendingId);
    expect(bill!.reimburseStatus, ReimburseStatus.pending);
    expect(bill.reimbursedAmount, 0);

    // 点卡片可进账单详情。
    await tester.tap(find.byKey(const ValueKey('reimburse-tab-all')));
    await _settle(tester);
    await tester.tap(find.byKey(ValueKey('reimburse-card-$doneId')));
    await tester.pumpAndSettle();
    expect(find.byType(BillDetailPage), findsOneWidget);
  });

  testWidgets('记一笔保存后：通知「查看账单」可直接跳到刚记的账单', (tester) async {
    final h = await _pumpApp(tester);
    final router = h.container.read(appRouterProvider);
    router.push(AppRoutes.billNew);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('keypad-1')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('keypad-2')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    for (var i = 0; i < 200; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
      if (find.byType(AddBillPage).evaluate().isEmpty) break;
    }
    await _settle(tester);
    final bill = (await h.db.select(h.db.bills).get()).single;
    expect(bill.amount, 1200);
    expect(find.text('查看账单'), findsOneWidget);
    await tester.tap(find.text('查看账单'));
    await tester.pumpAndSettle();
    expect(find.byType(BillDetailPage), findsOneWidget);
  });
}
