import 'dart:io';

import 'package:drift/native.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/app.dart';
import 'package:chengtuan_ledger/core/router/app_router.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/core/widgets/svg_asset_cache.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/recurring/recurring_generator.dart';
import 'package:chengtuan_ledger/data/recurring/recurring_schedule.dart';
import 'package:chengtuan_ledger/data/repositories/recurring_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/features/add_bill/add_bill_page.dart';
import 'package:chengtuan_ledger/features/home/widgets/bill_card.dart';
import 'package:chengtuan_ledger/features/recurring/recurring_management_page.dart';

import 'test_fonts.dart';

class _Harness {
  _Harness({required this.container, required this.db, required this.tmpDir});
  final ProviderContainer container;
  final AppDatabase db;
  final Directory tmpDir;
}

Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 8),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) fail('等待 UI 超时');
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
    await tester.pump(const Duration(milliseconds: 16));
  }
  await tester.pumpAndSettle();
}

Future<void> _tapVisible(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<_Harness> _pumpApp(
  WidgetTester tester, {
  Future<void> Function(AppDatabase db)? seedExtra,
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
    tmpDir = await Directory.systemTemp.createTemp('chengtuan_m3_ui_');
    store = MediaStore(Directory('${tmpDir.path}/support'));
    await store.ensureDirectories();
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'm3-ui-device');
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    if (seedExtra != null) await seedExtra(db);
  });
  final container = ProviderContainer(
    overrides: [
      sharedPreferencesProvider.overrideWithValue(prefs),
      appDatabaseProvider.overrideWithValue(db),
      mediaStoreProvider.overrideWithValue(store),
    ],
  );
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
  await tester.pump(const Duration(milliseconds: 50));
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 180)));
  await tester.pump(const Duration(milliseconds: 50));
  await tester.pumpAndSettle(const Duration(milliseconds: 100));
  return _Harness(container: container, db: db, tmpDir: tmpDir);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await loadTestFonts();
    await SvgAssetCache.preload();
  });

  testWidgets('记一笔：设为周期 + 待报销；主页筛选与详情改成已报销后净额扣减', (tester) async {
    final h = await _pumpApp(tester);
    final router = h.container.read(appRouterProvider);
    router.push(AppRoutes.billNew);
    await tester.pumpAndSettle();
    expect(find.byType(AddBillPage), findsOneWidget);

    // 金额 12 元。
    await tester.tap(find.byKey(const ValueKey('keypad-1')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('keypad-2')));
    await tester.pumpAndSettle();

    // 打开「设为周期」，选每周、每 2 周。
    final recurringToggle = find.byKey(const ValueKey('recurring-toggle'));
    await tester.ensureVisible(recurringToggle);
    await tester.pumpAndSettle();
    await _tapVisible(tester, recurringToggle);
    await _tapVisible(tester, find.byKey(const ValueKey('recurring-freq-weekly')));
    await _tapVisible(tester, find.byKey(const ValueKey('recurring-every-inc')));
    expect(find.text('2 周'), findsOneWidget);

    // 打开报销弹窗，选「待报销」。
    final reimburseEntry = find.byKey(const ValueKey('reimburse-editor-entry'));
    await _tapVisible(tester, reimburseEntry);
    await tester.tap(find.byKey(const ValueKey('reimburse-status-pending')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('reimburse-save')));
    await tester.pumpAndSettle();
    expect(find.text('待报销'), findsOneWidget);

    // 保存：同时创建账单与周期规则。
    await tester.tap(find.text('保存'));
    await _pumpUntil(tester, () => find.byType(AddBillPage).evaluate().isEmpty);

    final ruleRepo = RecurringRepository(h.db);
    final rules = await tester.runAsync(ruleRepo.getRules) ?? const <RecurringRule>[];
    expect(rules.length, 1);
    expect(rules.single.frequency, RecurringFrequency.weekly);
    expect(rules.single.everyN, 2);
    expect(rules.single.amount, 1200);
    final bills = await tester.runAsync(
          () => (h.db.select(h.db.bills)..where((b) => b.deletedAt.isNull())).get(),
        ) ??
        const <Bill>[];
    expect(bills.length, 1);
    final bill = bills.single;
    expect(bill.recurringRuleId, rules.single.id);
    expect(bill.recurringOccurrence, isNotNull);
    expect(
      bill.uuid,
      recurringBillUuid(rules.single.uuid, bill.recurringOccurrence!),
    );
    expect(bill.reimburseStatus, ReimburseStatus.pending);

    // 主页：卡片显示「周期」「待报销」，并在筛选胶囊上显示待报销合计。
    await tester.pumpAndSettle();
    expect(find.byType(BillCard), findsOneWidget);
    expect(find.text('周期'), findsOneWidget);
    expect(find.text('待报销'), findsWidgets);
    expect(
      find.text('待报销 ¥12.00'),
      findsOneWidget,
    );

    // 点「待报销」筛选只剩这笔；再点取消。
    await tester.tap(find.byKey(const ValueKey('reimburse-pending-filter')));
    await tester.pumpAndSettle();
    expect(find.byType(BillCard), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('reimburse-pending-filter')));
    await tester.pumpAndSettle();

    // 进入详情：显示「周期」、待报销状态，设置成已报销 5 元。
    await tester.tap(find.byType(BillCard));
    await tester.pumpAndSettle();
    expect(find.text('周期'), findsOneWidget);
    expect(find.byKey(const ValueKey('bill-detail-reimburse-summary')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('bill-reimburse-edit')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('reimburse-status-done')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('reimburse-amount-field')), '5');
    await tester.enterText(find.byKey(const ValueKey('reimburse-note-field')), '公司报销');
    await tester.tap(find.byKey(const ValueKey('reimburse-save')));
    await _pumpUntil(
      tester,
      () => find.textContaining('净额 ¥7.00').evaluate().isNotEmpty,
    );
    expect(find.textContaining('净额 ¥7.00'), findsWidgets);
    expect(find.textContaining('已报销 ¥5.00'), findsWidgets);
    expect(find.byKey(const ValueKey('bill-detail-net-formula')), findsOneWidget);
    expect(find.textContaining('原价 ¥12.00 − 已报销 ¥5.00'), findsOneWidget);
    expect(find.text('公司报销'), findsOneWidget);
  });

  testWidgets('周期记账管理页：查看、暂停、删除规则，已生成账单保留', (tester) async {
    late RecurringRule seededRule;
    final h = await _pumpApp(
      tester,
      seedExtra: (db) async {
        final ledger = (await db.select(db.ledgers).get()).first;
        seededRule = await RecurringRepository(db).createRule(
          ledgerId: ledger.id,
          frequency: RecurringFrequency.monthly,
          everyN: 1,
          startDate: DateTime(2026, 11, 30),
          type: BillType.expense,
          amountCents: 2500,
          merchant: '云端相册',
          title: '云端相册',
        );
        await RecurringGenerator(db).generateDue(now: DateTime(2026, 12, 18));
      },
    );
    final rule = seededRule;

    final router = h.container.read(appRouterProvider);
    router.push(AppRoutes.settingsRecurring);
    await tester.pump();
    await _pumpUntil(
      tester,
      () => find.text('云端相册').evaluate().isNotEmpty,
    );
    expect(find.byType(RecurringManagementPage), findsOneWidget);
    expect(find.textContaining('每月 · 2026-11-30 起'), findsOneWidget);

    // 暂停。
    await tester.tap(find.byKey(ValueKey('rule-enabled-${rule.id}')));
    await _pumpUntil(
      tester,
      () => find.text('已暂停').evaluate().isNotEmpty,
    );
    final paused = await tester.runAsync(() => RecurringRepository(h.db).getRule(rule.id));
    expect(paused!.enabled, isFalse);

    // 删除规则（确认弹窗），已生成的账单保留。
    await tester.tap(find.byKey(ValueKey('rule-delete-${rule.id}')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('rule-delete-confirm')));
    await _pumpUntil(tester, () => find.byType(RecurringManagementPage).evaluate().isNotEmpty && find.text('云端相册').evaluate().isEmpty);
    final rulesAfter = await tester.runAsync(() => RecurringRepository(h.db).getRules());
    expect(rulesAfter, isEmpty);
    final bills = await tester.runAsync(
      () => (h.db.select(h.db.bills)..where((b) => b.deletedAt.isNull())).get(),
    );
    expect(bills!.length, 1);
    expect(bills.single.recurringRuleId, rule.id);
  });

  testWidgets('周期规则编辑：账户可选「不指定」，不会自动选第一个账户', (tester) async {
    late RecurringRule seededRule;
    late int accountId;
    final h = await _pumpApp(
      tester,
      seedExtra: (db) async {
        final ledger = (await db.select(db.ledgers).get()).first;
        final acc = (await db.select(db.accounts).get()).first;
        accountId = acc.id;
        seededRule = await RecurringRepository(db).createRule(
          ledgerId: ledger.id,
          frequency: RecurringFrequency.monthly,
          everyN: 1,
          startDate: DateTime(2026, 11, 30),
          type: BillType.expense,
          amountCents: 2500,
          title: '视频会员',
          accountId: acc.id,
          account: acc.name,
        );
      },
    );
    final rule = seededRule;
    final router = h.container.read(appRouterProvider);
    router.push(AppRoutes.settingsRecurring);
    await tester.pump();
    await _pumpUntil(tester, () => find.text('视频会员').evaluate().isNotEmpty);

    await tester.tap(find.byKey(ValueKey('rule-edit-${rule.id}')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('rule-edit-account-none')), findsOneWidget);
    expect(find.byKey(ValueKey('rule-edit-account-$accountId')), findsOneWidget);
    await tester.ensureVisible(find.byKey(const ValueKey('rule-edit-account-none')));
    await tester.tap(find.byKey(const ValueKey('rule-edit-account-none')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('rule-edit-save')));
    await tester.pumpAndSettle();
    await _pumpUntil(tester, () => find.byKey(const ValueKey('rule-edit-save')).evaluate().isEmpty);
    final saved = await tester.runAsync(() => RecurringRepository(h.db).getRule(rule.id));
    expect(saved!.accountId, isNull);
    expect(saved.account, '');

    // 再次编辑：保持「不指定」，不会被自动选成第一个账户。
    await tester.tap(find.byKey(ValueKey('rule-edit-${rule.id}')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('rule-edit-save')));
    await tester.pumpAndSettle();
    await _pumpUntil(tester, () => find.byKey(const ValueKey('rule-edit-save')).evaluate().isEmpty);
    final again = await tester.runAsync(() => RecurringRepository(h.db).getRule(rule.id));
    expect(again!.accountId, isNull);
  });
}
