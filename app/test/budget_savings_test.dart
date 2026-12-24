import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/app.dart';
import 'package:image_picker/image_picker.dart';
import 'package:chengtuan_ledger/core/router/app_router.dart';
import 'package:chengtuan_ledger/core/services/image_picker_service.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/core/widgets/svg_asset_cache.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/budget_repository.dart';
import 'package:chengtuan_ledger/data/repositories/savings_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/features/budget/budget_page.dart';
import 'package:chengtuan_ledger/features/savings/savings_page.dart';

import 'test_fonts.dart';

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump();
  }
  await tester.pumpAndSettle();
}

Future<({ProviderContainer container, AppDatabase db, Directory dir})> _pumpApp(
  WidgetTester tester, {
  Future<void> Function(AppDatabase db)? prepare,
  ImagePickerService? picker,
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
    tmpDir = await Directory.systemTemp.createTemp('chengtuan_budget_');
    store = MediaStore(Directory('${tmpDir.path}/support'));
    await store.ensureDirectories();
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'device-budget');
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    if (prepare != null) await prepare(db);
  });
  final container = ProviderContainer(overrides: [
    sharedPreferencesProvider.overrideWithValue(prefs),
    appDatabaseProvider.overrideWithValue(db),
    mediaStoreProvider.overrideWithValue(store),
    if (picker != null) imagePickerServiceProvider.overrideWithValue(picker),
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

class _FakePicker implements ImagePickerService {
  _FakePicker(this.paths);
  final List<String> paths;

  @override
  Future<List<XFile>> pickMultiple({int? limit}) async {
    final n = limit == null ? paths.length : (paths.length < limit ? paths.length : limit);
    return [for (var i = 0; i < n; i++) XFile(paths[i])];
  }

  @override
  Future<XFile?> pickFromCamera() async => null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await loadTestFonts();
    await SvgAssetCache.preload();
  });

  test('预算与存钱仓库：唯一性、更新、删除与流水汇总', () async {
    final db = AppDatabase(NativeDatabase.memory(), deviceId: 'test');
    addTearDown(db.close);
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    final ledger = (await db.select(db.ledgers).get()).first;
    final cat = (await db.select(db.categories).get())
        .firstWhere((c) => c.name == '餐饮' && c.kind == CategoryKind.expense);
    final budgets = BudgetRepository(db);
    final overallId = await budgets.createBudget(
      ledgerId: ledger.id,
      period: BudgetPeriod.monthly,
      amountCents: 300000,
    );
    await expectLater(
      budgets.createBudget(
        ledgerId: ledger.id,
        period: BudgetPeriod.monthly,
        amountCents: 100000,
      ),
      throwsA(isA<StateError>()),
    );
    final catId = await budgets.createBudget(
      ledgerId: ledger.id,
      categoryId: cat.id,
      period: BudgetPeriod.monthly,
      amountCents: 50000,
    );
    await budgets.updateBudget(
      id: overallId,
      period: BudgetPeriod.monthly,
      amountCents: 320000,
    );
    var all = await budgets.getBudgets();
    expect(all.length, 2);
    expect(all.firstWhere((b) => b.id == overallId).amount, 320000);
    await budgets.deleteBudget(catId);
    all = await budgets.getBudgets();
    expect(all.map((b) => b.id), [overallId]);

    final savings = SavingsRepository(db);
    final goalId = await savings.createGoal(
      ledgerId: ledger.id,
      name: '旅行基金',
      targetAmountCents: 500000,
      deadline: DateTime(2027, 6, 1),
      note: '去海边',
    );
    await savings.addEntry(goalId: goalId, amountCents: 300000, occurredAt: DateTime(2026, 12, 1));
    await savings.addEntry(goalId: goalId, amountCents: -50000, occurredAt: DateTime(2026, 12, 2));
    var details = await savings.getGoalDetails();
    expect(details.single.savedCents, 250000);
    expect(details.single.entries.length, 2);
    expect(details.single.progress, closeTo(0.5, 1e-9));
    expect(details.single.isCompleted, isFalse);
    await savings.deleteGoal(goalId);
    details = await savings.getGoalDetails();
    expect(details, isEmpty);
    final allEntries = await db.select(db.savingsEntries).get();
    expect(allEntries.every((e) => e.deletedAt != null), isTrue);
  });

  testWidgets('预算页：设置总预算、分类预算进度；存钱计划：新建、存入、取出', (tester) async {
    final now = DateTime.now();
    final h = await _pumpApp(tester, prepare: (db) async {
      final ledger = (await db.select(db.ledgers).get()).first;
      final cat = (await db.select(db.categories).get())
          .firstWhere((c) => c.name == '餐饮' && c.kind == CategoryKind.expense);
      await BillRepository(db).createBill(
        ledgerId: ledger.id,
        type: BillType.expense,
        amountCents: 20000,
        categoryId: cat.id,
        occurredAt: DateTime(now.year, now.month, 10, 12),
      );
      await BudgetRepository(db).createBudget(
        ledgerId: ledger.id,
        categoryId: cat.id,
        period: BudgetPeriod.monthly,
        amountCents: 50000,
      );
    });
    final router = h.container.read(appRouterProvider);
    router.push(AppRoutes.settingsBudget);
    await _settle(tester);
    expect(find.byType(BudgetPage), findsOneWidget);
    expect(find.textContaining('本期已支出 ¥200.00'), findsOneWidget);
    expect(find.textContaining('已花 ¥200.00 / 预算 ¥500.00'), findsOneWidget);

    // 添加月度总预算。
    await tester.tap(find.byKey(const ValueKey('budget-set-overall')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('budget-add-overall')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('budget-amount-field')), '1000');
    await tester.tap(find.byKey(const ValueKey('budget-save')));
    await _settle(tester);
    expect(find.textContaining('预算 ¥1,000.00 · 剩余 ¥800.00'), findsOneWidget);
    expect(tester.widget<Text>(find.byKey(const ValueKey('budget-overall-spent'))).data, '¥200.00');

    // 年度预算空状态。
    await tester.tap(find.byKey(const ValueKey('budget-tab-yearly')));
    await _settle(tester);
    expect(find.textContaining('还没有设置年度总预算'), findsOneWidget);
    expect(find.textContaining('本期已支出 ¥200.00'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('budget-tab-monthly')));
    await _settle(tester);

    // 存钱计划。
    router.push(AppRoutes.settingsSavings);
    await _settle(tester);
    expect(find.byType(SavingsPage), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('savings-add')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('savings-name-field')), '旅行基金');
    await tester.enterText(find.byKey(const ValueKey('savings-target-field')), '5000');
    await tester.tap(find.byKey(const ValueKey('savings-goal-save')));
    for (var i = 0; i < 200; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
      if (find.byKey(const ValueKey('savings-goal-dialog')).evaluate().isEmpty) break;
    }
    await _settle(tester);
    final goal = (await h.db.select(h.db.savingsGoals).get()).single;
    expect(goal.name, '旅行基金');
    expect(goal.targetAmount, 500000);
    expect(find.byKey(ValueKey('savings-goal-${goal.id}')), findsOneWidget);

    await tester.tap(find.byKey(ValueKey('savings-deposit-${goal.id}')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('savings-entry-amount')), '1000');
    await tester.tap(find.byKey(const ValueKey('savings-entry-save')));
    await _settle(tester);
    expect(tester.widget<Text>(find.byKey(ValueKey('savings-saved-${goal.id}'))).data, '¥1,000.00');
    expect(find.textContaining('还差 ¥4,000.00'), findsWidgets);

    await tester.tap(find.byKey(ValueKey('savings-withdraw-${goal.id}')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('savings-entry-amount')), '200');
    await tester.tap(find.byKey(const ValueKey('savings-entry-save')));
    await _settle(tester);
    expect(tester.widget<Text>(find.byKey(ValueKey('savings-saved-${goal.id}'))).data, '¥800.00');
    expect(find.textContaining('还差 ¥4,200.00'), findsWidgets);
    final details = await SavingsRepository(h.db).getGoalDetails();
    expect(details.single.savedCents, 80000);
  });

  testWidgets('存钱计划：新建目标时可添加图片附件并在卡片显示', (tester) async {
    final imgPath = File('assets/demo/demo_2.png').absolute.path;
    final h = await _pumpApp(tester, picker: _FakePicker([imgPath]));
    final router = h.container.read(appRouterProvider);
    router.push(AppRoutes.settingsSavings);
    await _settle(tester);
    await tester.tap(find.byKey(const ValueKey('savings-add')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('savings-name-field')), '带图目标');
    await tester.enterText(find.byKey(const ValueKey('savings-target-field')), '1000');
    await tester.ensureVisible(find.byKey(const ValueKey('savings-images-editor')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('添加图片'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('添加图片'));
    await _settle(tester);
    expect(find.textContaining('目标图片 · 1 张'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('savings-goal-save')));
    for (var i = 0; i < 200; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
      if (find.byKey(const ValueKey('savings-goal-dialog')).evaluate().isEmpty) break;
    }
    await _settle(tester);
    final goal = (await h.db.select(h.db.savingsGoals).get()).single;
    final atts = (await h.db.select(h.db.attachments).get())
        .where((a) => a.deletedAt == null)
        .toList();
    expect(atts.length, 1);
    expect(atts.single.ownerType, AttachmentOwnerType.savingsGoal);
    expect(atts.single.ownerId, goal.id);
    await _settle(tester);
    expect(find.byKey(ValueKey('savings-images-${goal.id}')), findsOneWidget);
    expect(find.byKey(const ValueKey('attachment-thumb-0')), findsOneWidget);
  });
}
