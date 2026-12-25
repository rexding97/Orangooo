// 主页 UX 回归：窄屏 + 大字号不溢出；多选不跳动、返回键先退出多选。
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/ai/ai_import_job.dart';
import 'package:chengtuan_ledger/app.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/core/widgets/svg_asset_cache.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/demo_seed.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/category_repository.dart';
import 'package:chengtuan_ledger/data/repositories/ledger_repository.dart';
import 'package:chengtuan_ledger/data/repositories/member_repository.dart';
import 'package:chengtuan_ledger/data/repositories/refund_repository.dart';
import 'package:chengtuan_ledger/data/repositories/tag_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';

import 'test_fonts.dart';

class _FakeJobs extends AiJobsController {
  @override
  List<AiJob> build() {
    super.build();
    final running = AiJob(
      id: 1,
      imagePaths: const ['a', 'b'],
    )..status = AiJobStatus.recognizing;
    final ready = AiJob(
      id: 2,
      mode: AiImportMode.batch,
      imagePaths: const ['a', 'b', 'c'],
    )..status = AiJobStatus.ready;
    final failed =
        AiJob(id: 3, imagePaths: const ['a'])
          ..status = AiJobStatus.failed
          ..errorMessage = '连接识别服务器超时，请检查网络后重试（错误码 timeout）';
    return [running, ready, failed];
  }
}

Future<ProviderContainer> _pump(
  WidgetTester tester, {
  required double width,
  double scale = 1.0,
  String theme = 'cream-strawberry',
  bool empty = false,
  bool lots = false,
  bool jobs = false,
}) async {
  tester.view.physicalSize = Size(width * 2, 800 * 2);
  tester.view.devicePixelRatio = 2.0;
  tester.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  late SharedPreferences prefs;
  late AppDatabase db;
  late MediaStore store;
  late Directory tmp;
  await tester.runAsync(() async {
    SharedPreferences.setMockInitialValues({'appearance.themeId': theme});
    prefs = await SharedPreferences.getInstance();
    tmp = await Directory.systemTemp.createTemp('ux_shots_');
    store = MediaStore(Directory('${tmp.path}/support'));
    await store.ensureDirectories();
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'ux');
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    if (!empty) {
      await seedDemoData(db, mediaStore: store);
    }
    if (lots) {
      final bills = BillRepository(db);
      final ledger = await LedgerRepository(db).getDefaultLedger();
      final cats = await CategoryRepository(db).getCategories();
      final tags = TagRepository(db);
      final tagIds = <int>[
        for (var i = 0; i < 6; i++)
          await tags.createTag(
            ledgerId: ledger.id,
            name: '很长的标签名字$i',
            colorSlot: i % 4,
          ),
      ];
      final members = await MemberRepository(db).getMembers();
      final id = await bills.createBill(
        ledgerId: ledger.id,
        type: BillType.expense,
        amountCents: 12345678,
        categoryId: cats.firstWhere((c) => c.parentId != null).id,
        occurredAt: DateTime.now().subtract(const Duration(minutes: 1)),
        title: '超级无敌长的账单标题用来测试省略号会不会把重要信息藏起来',
        note: '戴森吸尘器 V15 Detect 旗舰款 × 1\n规格：金色 / 含全套配件\n单价 ¥123,456.78，满减后另有赠品若干，第三行备注',
        memberId: members.last.id,
        tagIds: tagIds,
      );
      await RefundRepository(
        db,
      ).addRefund(billId: id, amountCents: 345600, occurredAt: DateTime.now());
      await bills.batchSetReimbursement([id], ReimburseStatus.done);
    }
  });
  final container = ProviderContainer(
    overrides: [
      sharedPreferencesProvider.overrideWithValue(prefs),
      appDatabaseProvider.overrideWithValue(db),
      mediaStoreProvider.overrideWithValue(store),
      if (jobs) aiJobsProvider.overrideWith(_FakeJobs.new),
    ],
  );
  addTearDown(() async {
    container.dispose();
    await db.close();
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  });
  final key = GlobalKey();
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: RepaintBoundary(key: key, child: const ChengtuanApp()),
    ),
  );
  await tester.pump(const Duration(milliseconds: 100));
  await tester.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 150)),
  );
  await tester.pump(const Duration(milliseconds: 100));
  await tester.pump(const Duration(milliseconds: 100));
  return container;
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await loadTestFonts();
    await SvgAssetCache.preload();
  });

  testWidgets('切月份时不闪空白和转圈：新的读好之前留着原来的', (tester) async {
    await _pump(tester, width: 390);
    String expense() => tester.widget<Text>(find.byKey(const ValueKey('home-expense'))).data!;
    final before = expense();
    expect(before, isNot('¥0.00'));
    await tester.tap(find.bySemanticsLabel('上个月'));
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(expense(), before);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
    await _settle(tester);
    expect(expense(), isNot(before));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  for (final theme in ['cream-strawberry', 'starlight-cocoa']) {
    testWidgets('320 宽 + 2 倍字体：顶栏不溢出', (tester) async {
    await _pump(tester, width: 320, scale: 2);
    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('home-manual-button')), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('360dp + 1.3 倍字号：主页（含任务条、大额、多标签）不溢出 · $theme', (tester) async {
      await _pump(
        tester,
        width: 360,
        scale: 1.3,
        theme: theme,
        lots: true,
        jobs: true,
      );
      expect(tester.takeException(), isNull);
      expect(find.text('识别好了，没认出账单，点我查看'), findsOneWidget);
      expect(find.byKey(const ValueKey('home-month-pill')), findsOneWidget);
      // 负数金额写成 -¥，而不是 ¥-。
      expect(find.textContaining('¥-'), findsNothing);
      await tester.scrollUntilVisible(
        find.textContaining('超级无敌'),
        300,
        scrollable: find.byType(Scrollable).first,
        maxScrolls: 40,
      );
      await _settle(tester);
      expect(find.text('+3'), findsOneWidget, reason: '超过 3 个标签时显示 +N');
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('主页往下翻：顶栏一直在，点标题回到最上面', (tester) async {
    await _pump(tester, width: 360, lots: true);
    final top = find.byKey(const ValueKey('home-scroll-top'));
    final manual = find.byKey(const ValueKey('home-manual-button'));
    final position = tester.state<ScrollableState>(find.byType(Scrollable).first).position;
    final before = tester.getTopLeft(manual);
    expect(find.textContaining('回到最上面'), findsNothing);
    position.jumpTo(position.maxScrollExtent);
    await _settle(tester);
    expect(position.pixels, greaterThan(400));
    expect(tester.getTopLeft(manual), before);
    expect(find.textContaining('回到最上面'), findsOneWidget);
    await tester.tap(top);
    await _settle(tester);
    expect(position.pixels, 0);
    expect(find.textContaining('回到最上面'), findsNothing);
  });

  testWidgets('多选：概览不消失、卡片不跳；返回键先退出多选', (tester) async {
    await _pump(tester, width: 360, scale: 1.3, lots: true);
    final card = find.textContaining('超级无敌');
    await tester.scrollUntilVisible(
      card,
      300,
      scrollable: find.byType(Scrollable).first,
      maxScrolls: 40,
    );
    await _settle(tester);
    final before = tester.getTopLeft(card.first).dy;
    await tester.longPress(card.first);
    await _settle(tester);
    expect(find.textContaining('已选 1 / 共'), findsOneWidget);
    expect(tester.getTopLeft(card.first).dy, before, reason: '进入多选时列表不应跳动');
    expect(
      find.byWidgetPredicate(
        (w) =>
            w.key is ValueKey &&
            '${(w.key! as ValueKey).value}'.startsWith('bill-card-check-'),
      ),
      findsWidgets,
    );

    final handled = await tester.binding.handlePopRoute();
    await _settle(tester);
    expect(handled, isTrue);
    expect(find.textContaining('已选 1 / 共'), findsNothing);
    expect(find.byKey(const ValueKey('nav-stats')), findsOneWidget);
  });
}
