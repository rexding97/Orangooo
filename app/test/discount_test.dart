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
import 'package:chengtuan_ledger/data/repositories/models.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/features/add_bill/add_bill_page.dart';
import 'package:chengtuan_ledger/features/bill_detail/bill_detail_page.dart';

import 'test_fonts.dart';

Future<({ProviderContainer container, AppDatabase db, MediaStore store, Directory dir})>
    _pumpApp(WidgetTester tester) async {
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
    tmpDir = await Directory.systemTemp.createTemp('chengtuan_discount_');
    store = MediaStore(Directory('${tmpDir.path}/support'));
    await store.ensureDirectories();
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'device-discount');
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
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
  return (container: container, db: db, store: store, dir: tmpDir);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await loadTestFonts();
    await SvgAssetCache.preload();
  });

  test('优惠：原价/优惠入库，更新与汇总一致', () async {
    final db = AppDatabase(NativeDatabase.memory(), deviceId: 'test');
    addTearDown(db.close);
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    final ledger = (await db.select(db.ledgers).get()).first;
    final cat = (await db.select(db.categories).get())
        .firstWhere((c) => c.name == '奶茶' && c.kind == CategoryKind.expense);
    final repo = BillRepository(db);
    final id = await repo.createBill(
      ledgerId: ledger.id,
      type: BillType.expense,
      amountCents: 25341,
      originalAmountCents: 59900,
      discountAmountCents: 34559,
      categoryId: cat.id,
      occurredAt: DateTime(2026, 12, 18, 12),
      title: '外套',
    );
    final bill = (await repo.getBill(id))!;
    expect(bill.amount, 25341);
    expect(bill.originalAmount, 59900);
    expect(bill.discountAmount, 34559);

    final list = await repo.getBillList(
      start: DateTime(2026, 12),
      end: DateTime(2027, 1),
    );
    final item = list.firstWhere((x) => x.bill.id == id);
    expect(item.hasDiscount, isTrue);
    expect(item.discountCents, 34559);
    expect(item.originalAmountCents, 59900);
    final summary = summarizeBillItems(list);
    expect(summary.expenseNetCents, 25341);
    expect(summary.discountCents, 34559);

    // 编辑时清除优惠。
    await repo.updateBill(
      id: id,
      type: BillType.expense,
      amountCents: 25341,
      originalAmountCents: 0,
      discountAmountCents: 0,
      categoryId: cat.id,
      account: '',
      occurredAt: DateTime(2026, 12, 18, 12),
      note: '',
      merchant: '',
      title: '外套',
      memberId: null,
    );
    final cleared = (await repo.getBill(id))!;
    expect(cleared.originalAmount, 0);
    expect(cleared.discountAmount, 0);
  });

  testWidgets('优惠：记一笔填写任意两个金额自动算第三个，主页/详情/统计都显示优惠', (tester) async {
    final h = await _pumpApp(tester);
    final router = h.container.read(appRouterProvider);
    router.push(AppRoutes.billNew);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('add-bill-discount-button')));
    await tester.pumpAndSettle();
    expect(find.text('优惠设置'), findsOneWidget);

    await tester.enterText(find.byKey(const ValueKey('discount-original-field')), '599');
    await tester.pump();
    await tester.enterText(find.byKey(const ValueKey('discount-amount-field')), '345.59');
    await tester.pump();
    final paidField = tester.widget<TextField>(find.byKey(const ValueKey('discount-paid-field')));
    expect(paidField.controller!.text, '253.41');

    await tester.tap(find.byKey(const ValueKey('discount-confirm')));
    await tester.pumpAndSettle();
    expect(find.textContaining('原价 ¥599.00 · 已优惠 ¥345.59'), findsOneWidget);

    await tester.tap(find.text('保存'));
    for (var i = 0; i < 300; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump();
      if (find.byType(AddBillPage).evaluate().isEmpty) break;
    }
    await tester.pumpAndSettle();
    expect(find.byType(AddBillPage), findsNothing);

    final bill = (await h.db.select(h.db.bills).get()).single;
    expect(bill.amount, 25341);
    expect(bill.originalAmount, 59900);
    expect(bill.discountAmount, 34559);

    // 主页卡片：原价划线 + 惠 ¥345.59。
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
    await tester.pumpAndSettle();
    final chip = find.byKey(ValueKey('bill-card-discount-${bill.id}'));
    expect(chip, findsOneWidget);
    expect(find.descendant(of: chip, matching: find.textContaining('惠¥345.59')), findsOneWidget);
    final orig = find.byKey(ValueKey('bill-card-original-${bill.id}'));
    expect(tester.widget<Text>(orig).data, '¥599.00');

    // 详情：原价 − 优惠 = 实付。
    router.push(AppRoutes.billDetailPath(bill.id));
    await tester.pumpAndSettle();
    expect(find.byType(BillDetailPage), findsOneWidget);
    expect(
      find.textContaining('原价 ¥599.00 − 优惠 ¥345.59 = 实付 ¥253.41'),
      findsOneWidget,
    );

    // 统计：展开顶部收支数据看到优惠合计。
    router.push(AppRoutes.stats);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('stats-summary-toggle')));
    await tester.pumpAndSettle();
    final discountTotal = find.byKey(const ValueKey('stats-discount-total'));
    expect(discountTotal, findsOneWidget);
    expect(tester.widget<Text>(discountTotal).data, '¥345.59');
  });
}
