// 主页 UX 回归：窄屏 + 大字号不溢出；多选不跳动、返回键先退出多选。
import 'dart:async';
import 'dart:io';
import 'package:chengtuan_ledger/core/theme/home_layout.dart';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/ai/ai_import_job.dart';
import 'package:chengtuan_ledger/app.dart';
import 'package:chengtuan_ledger/ai/assistant_controller.dart';
import 'package:chengtuan_ledger/core/router/app_router.dart';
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
import 'package:chengtuan_ledger/data/repositories/attachment_repository.dart';
import 'package:chengtuan_ledger/data/repositories/member_repository.dart';
import 'package:chengtuan_ledger/data/repositories/moment_repository.dart';
import 'package:chengtuan_ledger/data/repositories/refund_repository.dart';
import 'package:chengtuan_ledger/data/repositories/tag_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';

import 'package:chengtuan_ledger/features/home/home_page.dart';

import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_providers.dart';
import 'package:chengtuan_ledger/features/bill_detail/bill_detail_page.dart';
import 'ledger_ui_fakes.dart';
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
  DateTime? demoTime,
  bool withLedger = false,
  bool lots = false,
  bool jobs = false,
  bool Function()? monthFails,
  bool Function()? budgetFails,
  Stream<List<Tag>> Function()? tagsStream,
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
      await seedDemoData(db, mediaStore: store, now: demoTime);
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
  late final FakeLedgerManager manager;
  late final FakeBackend backend;
  if (withLedger) {
    manager = FakeLedgerManager([testLedger('ux', '小家账本')]);
    backend = FakeBackend(manager.ledgers.single.mode);
    manager.runtimes['ux'] = LedgerRuntime(
      localId: 'ux', db: db, mediaStore: store, backendFactory: (_) => backend,
    );
    addTearDown(manager.dispose);
    addTearDown(backend.dispose);
  }
  final container = ProviderContainer(
    overrides: [
      sharedPreferencesProvider.overrideWithValue(prefs),
      if (withLedger) ledgerManagerProvider.overrideWithValue(manager),
      if (withLedger) syncBackendProvider.overrideWithValue(backend),
      appDatabaseProvider.overrideWithValue(db),
      mediaStoreProvider.overrideWithValue(store),
      if (monthFails != null)
        monthBillsProvider.overrideWith((_, arg) => monthFails()
            ? Stream.error(StateError('模拟月账单故障'))
            : Stream.value([])),
      if (budgetFails != null)
        budgetsProvider.overrideWith((_) => budgetFails()
            ? Stream.error(StateError('模拟预算故障'))
            : Stream.value([])),
      if (tagsStream != null) tagsProvider.overrideWith((_) => tagsStream()),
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

/// 写库和列表刷新走真实的异步，等内容出现再断言，不用固定延时去猜。
Future<void> _waitFor(WidgetTester tester, Finder finder, {Finder? gone}) async {
  for (var i = 0; i < 100; i++) {
    await tester.pump(const Duration(milliseconds: 100));
    if (finder.evaluate().isNotEmpty && (gone == null || gone.evaluate().isEmpty)) break;
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
  }
  await _settle(tester);
  expect(finder, findsWidgets);
}

Future<void> _writeMoment(WidgetTester tester, String body, {String? mood}) async {
  await tester.enterText(find.byKey(const ValueKey('moment-body')), body);
  if (mood != null) {
    await tester.ensureVisible(find.text(mood));
    await tester.tap(find.text(mood));
  }
  final save = find.byKey(const ValueKey('moment-save'));
  await tester.ensureVisible(save);
  await _settle(tester);
  await tester.tap(save);
  await _waitFor(tester, find.text(body), gone: save);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await loadTestFonts();
    await SvgAssetCache.preload();
  });

  testWidgets('底栏四页常驻，图记是按钮，统计从账单顶栏打开', (tester) async {
    final container = await _pump(tester, width: 360, empty: true, withLedger: true);
    Finder entry(String name) => find.byKey(ValueKey('nav-$name'));
    expect(tester.getCenter(entry('stats')).dy, lessThan(100));
    final controls = [
      entry('bills'), entry('time'), find.byKey(const ValueKey('home-ai-button')),
      entry('assistant'), entry('me'),
    ];
    final positions = controls.map(tester.getCenter).toList();
    for (var i = 1; i < positions.length; i++) {
      expect(positions[i].dx, greaterThan(positions[i - 1].dx));
    }
    for (final tab in ['time', 'assistant', 'me', 'bills']) {
      await tester.tap(entry(tab));
      await _settle(tester);
      expect(controls.map(tester.getCenter), positions);
      expect(find.byKey(const ValueKey('home-manual-button')),
          tab == 'bills' ? findsOneWidget : findsNothing);
      expect(tester.takeException(), isNull);
    }
    await tester.tap(entry('time'));
    await _settle(tester);
    await tester.binding.handlePopRoute();
    await _settle(tester);
    await tester.tap(entry('stats'));
    await _settle(tester);
    expect(container.read(appRouterProvider).state.uri.path, AppRoutes.stats);
  });

  testWidgets('离开助手后不被自动跳转打断，再次请求同一页仍能打开', (tester) async {
    final container = await _pump(tester, width: 390, empty: true);
    final signal = container.read(assistantProvider.notifier).openPage;
    final assistant = find.byKey(const ValueKey('nav-assistant'));
    await tester.tap(assistant);
    await _settle(tester);
    await tester.tap(find.byKey(const ValueKey('nav-time')));
    await _settle(tester);
    signal.value = AppRoutes.stats;
    await _settle(tester);
    expect(find.byTooltip('上个月'), findsOneWidget);
    await tester.tap(assistant);
    await _settle(tester);
    expect(find.byKey(const ValueKey('assistant-input')), findsOneWidget);
    signal.value = AppRoutes.stats;
    await _settle(tester);
    expect(container.read(appRouterProvider).state.uri.path, AppRoutes.stats);
  });

  // 固定在月中，避免每月 1 号运行时演示数据把前几天的账单都放进同一天。
  final now = DateTime.now();
  final demoTime = DateTime(now.year, now.month, 15, 18);

  testWidgets('没花钱的日子也能写时光：一天写两条，翻月回来还在，删一条不影响另一条', (tester) async {
    final container = await _pump(tester, width: 390, empty: true);
    await tester.tap(find.byKey(const ValueKey('nav-time')));
    await _settle(tester);
    expect(find.text('这个月还没有记录'), findsOneWidget);
    for (final text in ['早晨看日出', '夜里看星星']) {
      await tester.tap(find.byKey(const ValueKey('time-write')));
      await _settle(tester);
      await _writeMoment(tester, text);
    }
    expect(find.text('当天小票'), findsNothing);
    // 写进了账本数据库，并且排进了待同步队列，不是只留在这部手机的文件里。
    final db = container.read(appDatabaseProvider);
    final queued = await tester.runAsync(() => db
        .customSelect("SELECT COUNT(*) AS c FROM sync_outbox WHERE table_name = 'moments'")
        .getSingle());
    expect(queued!.data['c'], 2);
    await tester.tap(find.byTooltip('上个月'));
    await _settle(tester);
    expect(find.text('早晨看日出'), findsNothing);
    await tester.tap(find.byTooltip('下个月'));
    await _waitFor(tester, find.text('早晨看日出'));
    expect(find.text('夜里看星星'), findsOneWidget);
    await tester.tap(find.text('早晨看日出'));
    await _settle(tester);
    await tester.tap(find.byTooltip('删除这条时光'));
    await _settle(tester);
    await tester.tap(find.text('确认删除'));
    await _waitFor(tester, find.text('夜里看星星'), gone: find.text('早晨看日出'));
    expect(find.text('早晨看日出'), findsNothing);
  });

  testWidgets('有账单的日子写两句：时光和当天小票在同一天，改字后小票还是一份', (tester) async {
    await _pump(tester, width: 390, demoTime: demoTime);
    await tester.tap(find.byKey(const ValueKey('nav-time')));
    await _waitFor(tester, find.text('写两句'));
    await tester.tap(find.text('写两句').first);
    await _settle(tester);
    await _writeMoment(tester, '下班后一起散步', mood: '开心');
    await tester.tap(find.text('下班后一起散步'));
    await _settle(tester);
    expect(find.text('修改时光'), findsOneWidget);
    await _writeMoment(tester, '沿河散步，看到了晚霞');
    expect(find.text('下班后一起散步'), findsNothing);
    expect(find.text('开心'), findsOneWidget);
    expect(find.text('3 笔 · 支出 ¥37.00'), findsOneWidget);
  });

  testWidgets('键盘弹起挡住底部按钮时，右上角的保存一直点得到', (tester) async {
    await _pump(tester, width: 390, empty: true);
    await tester.tap(find.byKey(const ValueKey('nav-time')));
    await _settle(tester);
    await tester.tap(find.byKey(const ValueKey('time-write')));
    await _settle(tester);
    await tester.enterText(find.byKey(const ValueKey('moment-body')), '键盘还开着');
    tester.view.viewInsets = const FakeViewPadding(bottom: 900);
    addTearDown(tester.view.resetViewInsets);
    await _settle(tester);
    final top = find.byKey(const ValueKey('moment-save-top'));
    expect(tester.getCenter(top).dy, lessThan(120));
    await tester.tap(top);
    tester.view.resetViewInsets();
    await _waitFor(tester, find.text('键盘还开着'), gone: top);
    expect(find.text('这个月还没有记录'), findsNothing);
  });

  testWidgets('收藏页签：收一条，出现在收藏里而不在时间线上，点开能改', (tester) async {
    await _pump(tester, width: 390, demoTime: demoTime);
    await tester.tap(find.byKey(const ValueKey('nav-time')));
    await _waitFor(tester, find.text('当天小票'));
    await tester.tap(find.byKey(const ValueKey('time-tab-saved')));
    await _settle(tester);
    expect(find.text('这里还没有收藏'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('collect-add')));
    await _settle(tester);
    expect(find.text('收一条'), findsOneWidget);
    // 收藏不用选心情。
    expect(find.text('贴一张心情'), findsNothing);
    await tester.enterText(find.byKey(const ValueKey('moment-title')), '成都三日攻略');
    await _writeMoment(tester, '宽窄巷子早上去，人少');
    expect(find.text('成都三日攻略'), findsOneWidget);
    expect(find.text('这里还没有收藏'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('time-tab-timeline')));
    await _settle(tester);
    expect(find.text('成都三日攻略'), findsNothing);
    expect(find.text('当天小票'), findsWidgets);
    // 在时间线页签点「写一篇」时选放进收藏，存好后翻到收藏页签。
    await tester.tap(find.byKey(const ValueKey('time-write')));
    await _settle(tester);
    await tester.tap(find.byKey(const ValueKey('moment-kind-collect')));
    await _settle(tester);
    await _writeMoment(tester, '想买的空气炸锅');
    expect(find.text('成都三日攻略'), findsOneWidget);
    await tester.tap(find.text('想买的空气炸锅'));
    await _settle(tester);
    expect(find.text('修改收藏'), findsOneWidget);
  });

  testWidgets('一件事：新建、圈进账单和时光、看合计、移出、拆掉，账单和时光都还在', (tester) async {
    final container = await _pump(tester, width: 390, demoTime: demoTime);
    final db = container.read(appDatabaseProvider);
    await tester.runAsync(() async {
      final ledger = await LedgerRepository(db).getDefaultLedger();
      await MomentRepository(db).createMoment(ledgerId: ledger.id, occurredAt: demoTime, body: '下班后一起散步');
    });
    await tester.tap(find.byKey(const ValueKey('nav-time')));
    await _waitFor(tester, find.text('当天小票'));
    await tester.tap(find.byKey(const ValueKey('time-tab-events')));
    await _settle(tester);
    expect(find.text('还没有圈起来的事'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('event-add')));
    await _settle(tester);
    await tester.enterText(find.byKey(const ValueKey('event-name')), '周二的小日子');
    await tester.tap(find.byKey(const ValueKey('event-name-ok')));
    await _waitFor(tester, find.text('还没圈东西进来'));

    await tester.tap(find.byKey(const ValueKey('event-pick')));
    await _waitFor(tester, find.text('下班后一起散步'));
    // 当天三笔账单（奶茶净额 13、正餐 22、交通 2）和一条时光：圈两笔账单和那条时光。
    for (final text in ['下班后一起散步', '¥13.00', '¥22.00']) {
      final row = find.ancestor(of: find.text(text), matching: find.byType(Row)).first;
      await tester.tap(find.descendant(of: row, matching: find.byType(Checkbox)));
      await tester.pump();
    }
    expect(find.text('圈进 3 条'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('event-pick-ok')));
    await _waitFor(tester, find.text('一共花了'));
    expect(find.text('¥35.00'), findsOneWidget);
    expect(find.textContaining('2 笔账单 · 1 条时光'), findsOneWidget);

    // 移出一笔，合计跟着变；原账单还在。
    await tester.tap(find.text('移出').first);
    await _waitFor(tester, find.textContaining('1 笔账单 · 1 条时光'));
    final billsBefore = (await tester.runAsync(() => db.select(db.bills).get()))!.where((b) => b.deletedAt == null).length;

    await tester.tap(find.byKey(const ValueKey('event-menu')));
    await _settle(tester);
    await tester.tap(find.text('拆掉这件事'));
    await _settle(tester);
    await tester.tap(find.byKey(const ValueKey('event-delete-ok')));
    await _waitFor(tester, find.text('还没有圈起来的事'));
    final billsAfter = (await tester.runAsync(() => db.select(db.bills).get()))!.where((b) => b.deletedAt == null).length;
    expect(billsAfter, billsBefore);
    await tester.tap(find.byKey(const ValueKey('time-tab-timeline')));
    await _waitFor(tester, find.text('下班后一起散步'));
  });

  testWidgets('往年今日：去年的今天写过，时间线顶上有一条，点了翻到那个月', (tester) async {
    final container = await _pump(tester, width: 390, empty: true);
    final today = DateTime.now();
    final lastYear = DateTime(today.year - 1, today.month, today.day, 20);
    // 2 月 29 日这一天跑的话去年没有同一天，这条用例不成立。
    if (lastYear.month != today.month) return;
    await tester.runAsync(() async {
      final db = container.read(appDatabaseProvider);
      final ledger = await LedgerRepository(db).getDefaultLedger();
      await MomentRepository(db).createMoment(ledgerId: ledger.id, occurredAt: lastYear, title: '西湖边的晚风');
    });
    await tester.tap(find.byKey(const ValueKey('nav-time')));
    await _waitFor(tester, find.text('去年今日 · 西湖边的晚风'));
    await tester.tap(find.byKey(const ValueKey('time-on-this-day')));
    await _waitFor(tester, find.text('${lastYear.year}年${lastYear.month}月'));
    expect(find.text('西湖边的晚风'), findsOneWidget);
  });

  testWidgets('搜索时光：按标题和正文找，找不到会说明，账单不在这里搜', (tester) async {
    final container = await _pump(tester, width: 390, demoTime: demoTime);
    await tester.runAsync(() async {
      final db = container.read(appDatabaseProvider);
      final ledger = await LedgerRepository(db).getDefaultLedger();
      final repo = MomentRepository(db);
      await repo.createMoment(
        ledgerId: ledger.id, occurredAt: DateTime(2026, 3, 8, 10), title: '第一次看海', body: '橙子说下次带风筝',
      );
      await repo.createMoment(ledgerId: ledger.id, occurredAt: DateTime(2026, 5, 1, 9), body: '给团子买了 100% 纯棉的小毯子');
    });
    await tester.tap(find.byKey(const ValueKey('nav-time')));
    await _settle(tester);
    await tester.tap(find.byKey(const ValueKey('time-search')));
    await _settle(tester);
    final field = find.byKey(const ValueKey('time-search-field'));
    await tester.enterText(field, '看海');
    await _waitFor(tester, find.text('第一次看海'));
    // 不是这个月的也找得到，并且写着是哪一天。
    expect(find.textContaining('2026年3月8日'), findsOneWidget);
    expect(find.textContaining('纯棉'), findsNothing);
    // % 按字面找，不是「什么都匹配」。
    await tester.enterText(field, '100%');
    await _waitFor(tester, find.textContaining('纯棉'));
    expect(find.text('第一次看海'), findsNothing);
    // 演示账单里有「下午茶」，但这里只找时光。
    await tester.enterText(field, '下午茶');
    await _waitFor(tester, find.text('没有找到「下午茶」'));
  });

  testWidgets('窄屏两倍字号下，带照片的时光、三个页签和搜索都不溢出', (tester) async {
    final container = await _pump(tester, width: 320, scale: 2.0, empty: true);
    await tester.runAsync(() async {
      final db = container.read(appDatabaseProvider);
      final ledger = await LedgerRepository(db).getDefaultLedger();
      await MomentRepository(db).createMoment(
        ledgerId: ledger.id, occurredAt: DateTime.now(), title: '风车下的春日野餐', mood: '开心',
        body: '赶上了最后一片郁金香。和团子坐在树下，分完了两份三明治，风刚刚好。' * 3,
        images: const [
          NewAttachment(sha256: 'aa', originalPath: 'media/originals/aa/a.jpg', thumbPath: 'media/thumbs/a.jpg'),
          NewAttachment(sha256: 'bb', originalPath: 'media/originals/bb/b.jpg', thumbPath: 'media/thumbs/b.jpg'),
        ],
      );
    });
    await tester.tap(find.byKey(const ValueKey('nav-time')));
    await _waitFor(tester, find.text('风车下的春日野餐'));
    expect(tester.takeException(), isNull);
    for (final tab in ['events', 'saved', 'timeline']) {
      await tester.tap(find.byKey(ValueKey('time-tab-$tab')));
      await _settle(tester);
      expect(tester.takeException(), isNull, reason: tab);
    }
    await tester.tap(find.byKey(const ValueKey('time-search')));
    await _settle(tester);
    await tester.enterText(find.byKey(const ValueKey('time-search-field')), '郁金香');
    await _waitFor(tester, find.text('风车下的春日野餐'));
    expect(tester.takeException(), isNull);
  });

  testWidgets('写到一半按返回要确认，放弃后什么都没留下', (tester) async {
    await _pump(tester, width: 390, empty: true);
    await tester.tap(find.byKey(const ValueKey('nav-time')));
    await _settle(tester);
    await tester.tap(find.byKey(const ValueKey('time-write')));
    await _settle(tester);
    await tester.enterText(find.byKey(const ValueKey('moment-body')), '还没写完');
    await tester.binding.handlePopRoute();
    await _settle(tester);
    expect(find.text('放弃这次修改？'), findsOneWidget);
    await tester.tap(find.text('继续写'));
    await _settle(tester);
    expect(find.text('还没写完'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await _settle(tester);
    await tester.tap(find.text('放弃修改'));
    await _settle(tester);
    expect(find.text('这个月还没有记录'), findsOneWidget);
    expect(find.text('还没写完'), findsNothing);
  });

  testWidgets('时光按日展示账单原图入口和备注，小票显示退款后净额并能回原账单', (tester) async {
    await _pump(tester, width: 390, demoTime: demoTime);
    await tester.tap(find.byKey(const ValueKey('nav-time')));
    await _settle(tester);
    expect(find.text('下午茶，和老公一起'), findsOneWidget);
    expect(find.byKey(const ValueKey('attachment-thumb-0')), findsWidgets);
    await tester.tap(find.text('当天小票').first);
    await _settle(tester);
    final tea = find.text('-¥13.00');
    expect(tea, findsOneWidget);
    await tester.tap(tea);
    await _settle(tester);
    expect(find.byType(BillDetailPage), findsOneWidget);
    await tester.binding.handlePopRoute();
    await _settle(tester);
    expect(find.text('当天小票'), findsWidgets);
  });

  testWidgets('时光遵守隐藏图片设置，仍可查看小票和备注', (tester) async {
    final container = await _pump(tester, width: 390, demoTime: demoTime);
    await tester.runAsync(() => container.read(homeLayoutProvider.notifier)
        .setLayout(const HomeLayout(images: HomeImages.none)));
    await tester.tap(find.byKey(const ValueKey('nav-time')));
    await _settle(tester);
    expect(find.byKey(const ValueKey('attachment-thumb-0')), findsNothing);
    expect(find.text('下午茶，和老公一起'), findsOneWidget);
    expect(find.text('3 笔 · 支出 ¥37.00'), findsOneWidget);
  });

  testWidgets('时光加载失败可重试，成功后才展示空月份', (tester) async {
    var broken = true;
    await _pump(tester, width: 390, empty: true, monthFails: () => broken);
    await tester.tap(find.byKey(const ValueKey('nav-time')));
    await _settle(tester);
    expect(find.text('时光加载失败'), findsOneWidget);
    expect(find.text('这个月还没有记录'), findsNothing);
    broken = false;
    await tester.tap(find.text('重试'));
    await _settle(tester);
    expect(find.text('这个月还没有记录'), findsOneWidget);
  });

  testWidgets('时光在窄屏大字号下翻月、切页、返回本月', (tester) async {
    await _pump(tester, width: 320, scale: 2.0, empty: true);
    await tester.tap(find.byKey(const ValueKey('nav-time')));
    await _settle(tester);
    expect(find.text('这个月还没有记录'), findsOneWidget);
    await tester.tap(find.byTooltip('上个月'));
    await _settle(tester);
    await tester.tap(find.byKey(const ValueKey('nav-bills')));
    await _settle(tester);
    await tester.tap(find.byKey(const ValueKey('nav-time')));
    await _settle(tester);
    final now = DateTime.now();
    final last = DateTime(now.year, now.month - 1);
    final month = find.text('${last.year}年${last.month}月');
    expect(month, findsOneWidget);
    await tester.tap(month);
    await _settle(tester);
    expect(find.text('${now.year}年${now.month}月'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('首页预算读取失败时不误报没设预算，恢复后才显示', (tester) async {
    var broken = true;
    final container = await _pump(tester, width: 390, empty: true, budgetFails: () => broken);
    await tester.runAsync(() => container.read(homeLayoutProvider.notifier)
        .setLayout(const HomeLayout(stats: [HomeStat.budget])));
    await _settle(tester);
    expect(find.text('没设预算'), findsNothing);
    expect(find.text('预算加载失败'), findsOneWidget);
    broken = false;
    await tester.tap(find.text('重试'));
    await _settle(tester);
    expect(find.text('没设预算'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('首页选中标签后读取中断不扩大到全部账单', (tester) async {
    final stream = StreamController<List<Tag>>();
    addTearDown(stream.close);
    List<Tag>? restored;
    final container = await _pump(tester, width: 390, lots: true,
        tagsStream: () => restored == null ? stream.stream : Stream.value(restored));
    final tags = await tester.runAsync(() => TagRepository(container.read(appDatabaseProvider)).getTags());
    final tag = tags!.singleWhere((t) => t.name == '很长的标签名字0');
    stream.add([tag]);
    await _settle(tester);
    String expense() => tester.widget<Text>(find.byKey(const ValueKey('home-expense'))).data!;
    final total = expense();
    final pill = find.byKey(ValueKey('tag-filter-${tag.id}'));
    await tester.ensureVisible(pill);
    await tester.tap(pill);
    await _settle(tester);
    final selected = expense();
    expect(selected, isNot(total));
    stream.addError(StateError('模拟筛选故障'));
    await _settle(tester);
    expect(expense(), selected);
    expect(find.text('标签筛选加载失败'), findsOneWidget);
    restored = [tag];
    await tester.tap(find.text('重试'));
    await _settle(tester);
    expect(pill, findsOneWidget);
    expect(expense(), selected);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('首页月账单读取失败时隐藏金额，重试后真实空账单显示零', (tester) async {
    var broken = true;
    await _pump(tester, width: 390, empty: true, monthFails: () => broken);
    final expense = find.byKey(const ValueKey('home-expense'));
    expect(expense, findsNothing);
    expect(find.textContaining('模拟月账单故障'), findsNothing);
    broken = false;
    await tester.tap(find.text('重试'));
    await _settle(tester);
    expect(tester.widget<Text>(expense).data, '¥0.00');
    await tester.pumpWidget(const SizedBox());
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
    expect(find.textContaining('上次结果'), findsOneWidget);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
    await _settle(tester);
    expect(expense(), isNot(before));
    expect(find.textContaining('上次结果'), findsNothing);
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
    final offset = position.pixels;
    await tester.tap(find.byKey(const ValueKey('nav-time')));
    await _settle(tester);
    await tester.tap(find.byKey(const ValueKey('nav-bills')));
    await _settle(tester);
    expect(tester.state<ScrollableState>(find.byType(Scrollable).first).position.pixels, offset);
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
