import 'dart:io';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/app.dart';
import 'package:chengtuan_ledger/core/theme/app_themes.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/core/widgets/candy_widgets.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_providers.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/category_repository.dart';
import 'package:chengtuan_ledger/data/repositories/ledger_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/features/add_bill/add_bill_page.dart';
import 'package:chengtuan_ledger/features/bill_detail/add_refund_page.dart';
import 'package:chengtuan_ledger/features/bill_detail/bill_detail_page.dart';
import 'package:chengtuan_ledger/features/ledgers/ledger_writable.dart';
import 'package:chengtuan_ledger/features/ledgers/moved_ledger_page.dart';
import 'package:chengtuan_ledger/p2p/p2p_contracts.dart';
import 'package:chengtuan_ledger/sync/convert/moved_ledger.dart';

import 'ledger_ui_fakes.dart';
import 'test_fonts.dart';

// 账本正在加入、转化没完成或已停用时，不能记新账。

class _NoMoved extends Fake implements MovedLedger {}

void main() {
  setUpAll(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    await loadTestFonts();
  });

  test('原因按状态给；恢复后马上可写；没有账本管理时按可写', () async {
    final manager = FakeLedgerManager([testLedger('a', '日常'), testLedger('b', '别的', state: LedgerState.joining)]);
    final container = ProviderContainer(overrides: [ledgerManagerProvider.overrideWithValue(manager)]);
    addTearDown(container.dispose);
    container.listen(ledgerReadOnlyReasonProvider, (_, _) {});
    String? reason() => container.read(ledgerReadOnlyReasonProvider);
    expect(reason(), isNull, reason: '别的账本没传完不影响当前这本');
    for (final (state, text) in [
      (LedgerState.joining, '还没传完'),
      (LedgerState.converting, '转化还没完成'),
      (LedgerState.archived, '只能查看'),
    ]) {
      await manager.setState('a', state);
      expect(reason(), contains(text));
    }
    await manager.setState('a', LedgerState.ready);
    expect(reason(), isNull);

    final bare = ProviderContainer();
    addTearDown(bare.dispose);
    expect(bare.read(ledgerReadOnlyReasonProvider), isNull);
  });

  late FakeLedgerManager manager;
  late AppDatabase db;
  late int billId;

  Future<void> open(WidgetTester tester, Widget Function() page, {double scale = 1, bool withManager = true, double width = 390, LedgerState state = LedgerState.converting, List<Override> extra = const []}) async {
    tester.view.physicalSize = Size(width, 844);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = scale;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final overrides = <Override>[];
    late Directory dir;
    await tester.runAsync(() async {
      SharedPreferences.setMockInitialValues({});
      dir = await Directory.systemTemp.createTemp('read_only_');
      final store = MediaStore(dir);
      await store.ensureDirectories();
      db = AppDatabase(NativeDatabase.memory(), deviceId: 'test');
      await seedIfNeeded(db, now: DateTime(2026, 12, 1));
      final category = (await CategoryRepository(db).getCategories()).firstWhere((c) => c.parentId != null);
      billId = await BillRepository(db).createBill(
        ledgerId: (await LedgerRepository(db).getDefaultLedger()).id,
        type: BillType.expense,
        amountCents: 1000,
        categoryId: category.id,
        occurredAt: DateTime.now(),
        title: '测试账单',
      );
      overrides.addAll([
        sharedPreferencesProvider.overrideWithValue(await SharedPreferences.getInstance()),
        appDatabaseProvider.overrideWithValue(db),
        mediaStoreProvider.overrideWithValue(store),
      ]);
    });
    manager = FakeLedgerManager([testLedger('a', '日常', state: state)]);
    overrides.addAll(extra);
    if (withManager) overrides.add(ledgerManagerProvider.overrideWithValue(manager));
    final container = ProviderContainer(overrides: overrides);
    addTearDown(() async {
      container.dispose();
      await db.close();
      dir.deleteSync(recursive: true);
    });
    await tester.pumpWidget(UncontrolledProviderScope(container: container, child: page()));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 150)));
    await settle(tester);
  }

  Widget host(Widget page) => MaterialApp(theme: buildAppTheme(themeSpecById('')), home: page);

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  }

  testWidgets('首页：有提示，记一笔和图记点不动；恢复后能用', (tester) async {
    await open(tester, () => const ChengtuanApp());
    expect(key('home-read-only'), findsOneWidget);
    expect(find.textContaining('转化还没完成'), findsOneWidget);
    for (final id in ['home-manual-button', 'home-ai-button']) {
      await tester.tap(key(id));
      await settle(tester);
      expect(key('home-read-only'), findsOneWidget, reason: '$id 不该打开别的页面');
      expect(find.byType(AddBillPage), findsNothing);
    }
    expect(find.text('测试账单'), findsOneWidget, reason: '照常能看');
    await tester.tap(key('nav-time'));
    await settle(tester);
    expect(tester.widget<GestureDetector>(key('home-ai-button')).onTap, isNull);
    // 只读账本里不能写时光。
    expect(find.text('写一篇'), findsNothing);
    expect(find.text('写两句'), findsNothing);
    await tester.tap(key('nav-bills'));
    await settle(tester);

    await manager.setState('a', LedgerState.ready);
    await settle(tester);
    expect(key('home-read-only'), findsNothing);
    await tester.tap(key('home-manual-button'));
    await settle(tester);
    expect(find.byType(AddBillPage), findsOneWidget);
    await close(tester);
  });

  testWidgets('首页：窄屏加大字号，提示不溢出', (tester) async {
    await open(tester, () => const ChengtuanApp(), scale: 1.3, width: 360);
    expect(key('home-read-only'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await close(tester);
  });

  testWidgets('首页：最窄的屏加最大的字，只有一笔账单时也不溢出', (tester) async {
    await open(tester, () => const ChengtuanApp(), scale: 2, width: 320, state: LedgerState.ready);
    expect(tester.takeException(), isNull);
    await close(tester);
  });

  testWidgets('账单详情：最窄的屏加最大的字，底部三个按钮不溢出', (tester) async {
    await open(tester, () => host(BillDetailPage(billId: billId)), scale: 2, width: 320, state: LedgerState.ready);
    expect(key('detail-copy-bill'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await close(tester);
  });

  testWidgets('首页：这本账被转到服务器时有提示，照常能记账，点了去引导页', (tester) async {
    final service = FakeP2pLedger()
      ..moved = const LedgerMoved(
        serverUrl: 'https://ledger.test',
        ledgerUuid: 'u',
        inviteCode: 'c',
        byDeviceName: '小明的手机',
      );
    await open(
      tester,
      () => const ChengtuanApp(),
      state: LedgerState.ready,
      scale: 1.3,
      width: 360,
      extra: [
        p2pLedgerServiceProvider.overrideWithValue(service),
        syncBackendProvider.overrideWithValue(FakeBackend(LedgerMode.p2p)),
        movedLedgerProvider.overrideWithValue(_NoMoved()),
      ],
    );
    expect(find.textContaining('是「小明的手机」转的'), findsOneWidget);
    expect(key('home-read-only'), findsNothing);
    expect(tester.takeException(), isNull);
    await tapKey(tester, 'moved-start');
    expect(find.byType(MovedLedgerPage), findsOneWidget);
    await close(tester);
  });

  testWidgets('没有接入多账本时首页照常能记', (tester) async {
    await open(tester, () => const ChengtuanApp(), withManager: false);
    expect(key('home-read-only'), findsNothing);
    await tester.tap(key('home-manual-button'));
    await settle(tester);
    expect(find.byType(AddBillPage), findsOneWidget);
    await close(tester);
  });

  testWidgets('记一笔页面：有提示，保存点不动', (tester) async {
    await open(tester, () => host(const AddBillPage()));
    expect(find.textContaining('暂时不能记账'), findsOneWidget);
    expect(tester.widget<CandyPillButton>(find.widgetWithText(CandyPillButton, '保存')).onTap, isNull);
    await close(tester);
  });

  testWidgets('退款页面：有提示，保存后没有多出退款', (tester) async {
    await open(tester, () => host(AddRefundPage(billId: billId)));
    expect(find.textContaining('暂时不能记账'), findsOneWidget);
    await tester.enterText(find.byType(TextField).first, '1');
    await tester.tap(find.text('保存').last, warnIfMissed: false);
    await settle(tester);
    expect(await tester.runAsync(() => db.select(db.refunds).get()), isEmpty);
    await close(tester);
  });

  testWidgets('账单详情：编辑和再记一笔点不动', (tester) async {
    await open(tester, () => host(BillDetailPage(billId: billId)));
    for (final label in ['编辑账单', '再记一笔']) {
      final button = find.ancestor(of: find.text(label), matching: find.byType(InkWell)).first;
      expect(tester.widget<InkWell>(button).onTap, isNull, reason: label);
    }
    await manager.setState('a', LedgerState.ready);
    await settle(tester);
    final button = find.ancestor(of: find.text('编辑账单'), matching: find.byType(InkWell)).first;
    expect(tester.widget<InkWell>(button).onTap, isNotNull);
    await close(tester);
  });
}
