import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/app.dart';
import 'package:chengtuan_ledger/core/theme/app_themes.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/core/widgets/svg_asset_cache.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/refund_repository.dart';
import 'package:chengtuan_ledger/data/repositories/tag_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/features/bill_detail/bill_detail_page.dart';
import 'package:chengtuan_ledger/features/stats/stats_category_bills_page.dart';
import 'package:chengtuan_ledger/features/stats/stats_models.dart';
import 'package:chengtuan_ledger/features/stats/stats_page.dart';
import 'package:chengtuan_ledger/features/stats/stats_widgets.dart';

import 'test_fonts.dart';

Future<void> _settle(WidgetTester tester, [int rounds = 3]) async {
  for (var i = 0; i < rounds; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
    await tester.pump();
  }
  await tester.pumpAndSettle();
}

/// 测试数据里用到的 id。
class _Ids {
  late int me;
  late int her;
  late int dining; // 餐饮（一级）
  late int transport; // 交通（一级，直接记）
  late int shopping; // 购物（一级）
  late int salary; // 工资（收入一级）
  late int milkTeaBill;
  late int tag; // 没有账单的标签
}

Future<int> _bill(
  AppDatabase db, {
  required String title,
  required int cents,
  required DateTime at,
  required String category,
  int? memberId,
  BillType type = BillType.expense,
}) async {
  final ledger = (await db.select(db.ledgers).get()).first;
  final kind = type == BillType.income ? CategoryKind.income : CategoryKind.expense;
  final cat = (await db.select(db.categories).get())
      .firstWhere((c) => c.name == category && c.kind == kind);
  return BillRepository(db).createBill(
    ledgerId: ledger.id,
    type: type,
    amountCents: cents,
    categoryId: cat.id,
    occurredAt: at,
    title: title,
    memberId: memberId,
  );
}

Future<int> _catId(AppDatabase db, String name, CategoryKind kind) async =>
    (await db.select(db.categories).get())
        .firstWhere((c) => c.name == name && c.kind == kind && c.parentId == null)
        .id;

/// 本月：奶茶 30（退 10，净 20，我）、咖啡 15（她）、交通 40（我）、日用 5（她）、工资 1000（我）。
/// 上月 1 日：交通 10（我）、正餐 20（她）。去年同月 1 日：正餐 50（我）。
/// 都放在 1 日，保证落在「上期同期」（1 日到今天）里，测试不依赖今天几号。
Future<void> _seed(AppDatabase db, _Ids ids) async {
  final now = DateTime.now();
  final members = await db.select(db.members).get();
  ids.me = members.firstWhere((m) => m.name == '我').id;
  ids.her = members.firstWhere((m) => m.name == '她').id;
  ids.dining = await _catId(db, '餐饮', CategoryKind.expense);
  ids.transport = await _catId(db, '交通', CategoryKind.expense);
  ids.shopping = await _catId(db, '购物', CategoryKind.expense);
  ids.salary = await _catId(db, '工资', CategoryKind.income);
  final ledgerId = (await db.select(db.ledgers).get()).first.id;
  ids.tag = await TagRepository(db).createTag(ledgerId: ledgerId, name: '空标签');

  final thisMonth = DateTime(now.year, now.month, 1, 12);
  ids.milkTeaBill = await _bill(db,
      title: '奶茶账单', cents: 3000, at: thisMonth, category: '奶茶', memberId: ids.me);
  await RefundRepository(db).addRefund(
    billId: ids.milkTeaBill,
    amountCents: 1000,
    occurredAt: thisMonth.add(const Duration(hours: 1)),
    reason: '少料',
  );
  await _bill(db, title: '咖啡账单', cents: 1500, at: thisMonth, category: '咖啡', memberId: ids.her);
  await _bill(db, title: '打车账单', cents: 4000, at: thisMonth, category: '交通', memberId: ids.me);
  await _bill(db, title: '日用账单', cents: 500, at: thisMonth, category: '日用', memberId: ids.her);
  await _bill(db,
      title: '工资账单',
      cents: 100000,
      at: thisMonth,
      category: '月薪',
      memberId: ids.me,
      type: BillType.income);

  final lastMonth = DateTime(now.year, now.month - 1, 1, 12);
  await _bill(db, title: '上月打车', cents: 1000, at: lastMonth, category: '交通', memberId: ids.me);
  await _bill(db, title: '上月正餐', cents: 2000, at: lastMonth, category: '正餐', memberId: ids.her);

  await _bill(db,
      title: '去年正餐',
      cents: 5000,
      at: DateTime(now.year - 1, now.month, 1, 12),
      category: '正餐',
      memberId: ids.me);
}

class _Harness {
  _Harness(this.container, this.db);
  final ProviderContainer container;
  final AppDatabase db;
}

Future<_Harness> _pumpApp(WidgetTester tester, _Ids ids, {String? themeId}) async {
  tester.view.physicalSize = const Size(780, 1688);
  tester.view.devicePixelRatio = 2.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  late SharedPreferences prefs;
  late Directory tmpDir;
  late MediaStore store;
  late AppDatabase db;
  await tester.runAsync(() async {
    SharedPreferences.setMockInitialValues({
      'appearance.themeId': ?themeId,
    });
    prefs = await SharedPreferences.getInstance();
    tmpDir = await Directory.systemTemp.createTemp('chengtuan_stats_ui_');
    store = MediaStore(Directory('${tmpDir.path}/support'));
    await store.ensureDirectories();
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'stats-ui-device');
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    await _seed(db, ids);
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
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 150)));
  await tester.pumpAndSettle(const Duration(milliseconds: 100));

  await tester.tap(find.byKey(const ValueKey('nav-stats')));
  await tester.pumpAndSettle();
  expect(find.byType(StatsPage), findsOneWidget);
  await _settle(tester);
  return _Harness(container, db);
}

String _text(WidgetTester tester, String key) =>
    tester.widget<Text>(find.byKey(ValueKey(key))).data!;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await loadTestFonts();
    await SvgAssetCache.preload();
  });

  test('统计周期：月/年范围、翻页不能超过当前、粒度切换', () {
    final now = DateTime(2026, 3, 18);
    final m = StatsPeriod.current(StatsMode.month, now);
    expect(m.start, DateTime(2026, 3));
    expect(m.end, DateTime(2026, 4));
    expect(m.bucketCount, 31);
    expect(m.elapsedBuckets(now), 18);
    expect(m.canGoNext(now), isFalse);
    expect(m.shift(-1).canGoNext(now), isTrue);
    expect(m.previous.start, DateTime(2026, 2));
    expect(m.previous.bucketCount, 28);
    expect(m.previous.elapsedBuckets(now), 28);
    final y = m.withMode(StatsMode.year, now);
    expect(y.start, DateTime(2026));
    expect(y.end, DateTime(2027));
    expect(y.elapsedBuckets(now), 3);
    expect(y.canGoNext(now), isFalse);
    expect(y.previous.withMode(StatsMode.month, now).start, DateTime(2025, 12));
    expect(y.withMode(StatsMode.month, now), m);
    // 跨年：1 月的上一个月是去年 12 月。
    expect(StatsPeriod(StatsMode.month, DateTime(2026, 1)).previous.start, DateTime(2025, 12));
  });

  test('上期同期：本期没过完才截断，大小月/闰年按上期最后一天截', () {
    final now = DateTime(2026, 3, 18, 9);
    expect(StatsPeriod.current(StatsMode.month, now).previousSameSpanEnd(now), DateTime(2026, 2, 19));
    expect(StatsPeriod.current(StatsMode.year, now).previousSameSpanEnd(now), DateTime(2025, 3, 19));
    // 3 月 31 日对 2 月：截到 2 月底。
    final end = DateTime(2026, 3, 31, 20);
    expect(StatsPeriod.current(StatsMode.month, end).previousSameSpanEnd(end), DateTime(2026, 3, 1));
    // 闰日对平年：截到 2 月 28 日（含）。
    final leap = DateTime(2028, 2, 29);
    expect(StatsPeriod.current(StatsMode.year, leap).previousSameSpanEnd(leap), DateTime(2027, 3, 1));
    // 翻看历史周期：和上期全期比。
    expect(StatsPeriod(StatsMode.month, DateTime(2026, 1)).previousSameSpanEnd(now), isNull);
  });

  test('统计金额：千分位、负数、万元简写', () {
    expect(statsMoney(0), '¥0.00');
    expect(statsMoney(99999), '¥999.99');
    expect(statsMoney(100000), '¥1,000.00');
    expect(statsMoney(12345678), '¥123,456.78');
    expect(statsMoney(-123456789), '-¥1,234,567.89');
    expect(statsMoneyShort(999999), '¥9,999.99');
    expect(statsMoneyShort(1234567), '¥1.2万');
  });

  testWidgets('统计页：净额总览、与上月对比、分类排行与下钻、成员筛选与对比、年模式', (tester) async {
    final ids = _Ids();
    await _pumpApp(tester, ids);
    final now = DateTime.now();

    // —— 总览：净额（奶茶扣了 10 元退款）——
    expect(_text(tester, 'stats-expense-total'), '¥80.00');
    expect(_text(tester, 'stats-income-total'), '¥1,000.00');
    expect(_text(tester, 'stats-balance'), '¥920.00');
    // 本月没过完：和上月同期（1 日到今天）比。
    expect(_text(tester, 'stats-expense-compare'), '比上月同期多 ¥50.00');
    // 上期没有收入时不说「多 ¥全部」。
    expect(_text(tester, 'stats-income-compare'), '上月同期没有收入');
    // 下一期按钮在当前月不可点：点了也不变。
    await tester.tap(find.byKey(const ValueKey('stats-period-next')));
    await _settle(tester, 1);
    expect(_text(tester, 'stats-expense-total'), '¥80.00');

    // —— 分类排行：交通 40 > 餐饮 35 > 购物 5 ——
    final transportRow = find.byKey(ValueKey('stats-cat-row-${ids.transport}'));
    final diningRow = find.byKey(ValueKey('stats-cat-row-${ids.dining}'));
    final shoppingRow = find.byKey(ValueKey('stats-cat-row-${ids.shopping}'));
    await tester.scrollUntilVisible(shoppingRow, 200,
        scrollable: find.descendant(
            of: find.byKey(const ValueKey('stats-list')), matching: find.byType(Scrollable)));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(transportRow).dy, lessThan(tester.getTopLeft(diningRow).dy));
    expect(tester.getTopLeft(diningRow).dy, lessThan(tester.getTopLeft(shoppingRow).dy));
    expect(_text(tester, 'stats-cat-amount-${ids.transport}'), '¥40.00');
    expect(_text(tester, 'stats-cat-amount-${ids.dining}'), '¥35.00');
    expect(_text(tester, 'stats-cat-amount-${ids.shopping}'), '¥5.00');

    // 点餐饮 → 展开二级（奶茶净额 20、咖啡 15）。
    await tester.tap(diningRow);
    await tester.pumpAndSettle();
    expect(find.text('奶茶'), findsOneWidget);
    expect(find.text('咖啡'), findsOneWidget);
    // 查看餐饮全部 → 下钻列表：2 笔，合计 35。
    final allDining = find.byKey(ValueKey('stats-cat-all-${ids.dining}'));
    await tester.ensureVisible(allDining);
    await tester.pumpAndSettle();
    await tester.tap(allDining);
    await tester.pumpAndSettle();
    await _settle(tester);
    expect(find.byType(StatsCategoryBillsPage), findsOneWidget);
    expect(find.text('奶茶账单'), findsOneWidget);
    expect(find.text('咖啡账单'), findsOneWidget);
    expect(find.text('打车账单'), findsNothing);
    expect(_text(tester, 'stats-drill-total'), '¥35.00');
    // 点账单 → 账单详情。
    await tester.tap(find.text('奶茶账单'));
    await tester.pumpAndSettle();
    await _settle(tester);
    expect(find.byType(BillDetailPage), findsOneWidget);
    Navigator.of(tester.element(find.byType(BillDetailPage))).pop();
    await tester.pumpAndSettle();
    expect(find.byType(StatsCategoryBillsPage), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('stats-drill-back')));
    await tester.pumpAndSettle();
    expect(find.byType(StatsCategoryBillsPage), findsNothing);

    // 交通没有二级 → 点行直接下钻。
    await tester.ensureVisible(transportRow);
    await tester.pumpAndSettle();
    await tester.tap(transportRow);
    await tester.pumpAndSettle();
    await _settle(tester);
    expect(find.byType(StatsCategoryBillsPage), findsOneWidget);
    expect(find.text('打车账单'), findsOneWidget);
    expect(find.text('上月打车'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('stats-drill-back')));
    await tester.pumpAndSettle();

    // —— 成员对比（无成员筛选时显示）——
    final meAmount = find.byKey(ValueKey('stats-member-amount-${ids.me}'));
    await tester.scrollUntilVisible(meAmount, 200,
        scrollable: find.descendant(
            of: find.byKey(const ValueKey('stats-list')), matching: find.byType(Scrollable)));
    await tester.pumpAndSettle();
    expect(_text(tester, 'stats-member-amount-${ids.me}'), '¥60.00');
    expect(_text(tester, 'stats-member-amount-${ids.her}'), '¥20.00');

    // —— 成员筛选：只看「我」——
    await tester.tap(find.byKey(ValueKey('stats-member-filter-${ids.me}')));
    await _settle(tester);
    await tester.drag(find.byKey(const ValueKey('stats-list')), const Offset(0, 2000));
    await tester.pumpAndSettle();
    expect(_text(tester, 'stats-expense-total'), '¥60.00');
    expect(_text(tester, 'stats-expense-compare'), '比上月同期多 ¥50.00');
    expect(find.byKey(ValueKey('stats-member-amount-${ids.me}')), findsNothing);
    expect(_text(tester, 'stats-filter-summary'), contains('只看'));
    await tester.tap(find.byKey(const ValueKey('stats-member-all')));
    await _settle(tester);
    expect(_text(tester, 'stats-expense-total'), '¥80.00');
    expect(find.byKey(const ValueKey('stats-filter-summary')), findsNothing);

    // —— 标签筛选：没有账单的标签 → 空状态 + 一键清除筛选 ——
    await tester.tap(find.byKey(const ValueKey('stats-filter-tag')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('stats-tag-option-${ids.tag}')));
    await _settle(tester);
    expect(_text(tester, 'stats-expense-total'), '¥0.00');
    expect(find.byKey(const ValueKey('stats-filter-summary')), findsOneWidget);
    expect(find.byKey(const ValueKey('stats-trend-chart')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('stats-filter-clear')));
    await _settle(tester);
    expect(_text(tester, 'stats-expense-total'), '¥80.00');

    // —— 收入口径 ——
    await tester.tap(find.byKey(const ValueKey('stats-kind-income')));
    await _settle(tester, 1);
    expect(find.byKey(ValueKey('stats-cat-row-${ids.salary}')), findsOneWidget);
    expect(find.byKey(ValueKey('stats-cat-row-${ids.transport}')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('stats-kind-expense')));
    await _settle(tester, 1);

    // —— 上一月 ——
    await tester.tap(find.byKey(const ValueKey('stats-period-prev')));
    await _settle(tester);
    expect(_text(tester, 'stats-expense-total'), '¥30.00');
    // 翻看历史月份：和上月全月比；上上月没有账单。
    expect(_text(tester, 'stats-expense-compare'), '上月没有支出');
    await tester.tap(find.byKey(const ValueKey('stats-period-next')));
    await _settle(tester);
    expect(_text(tester, 'stats-expense-total'), '¥80.00');

    // —— 年模式：今年 = 本月 80（+ 上月 30，除非本月是 1 月）；
    // 去年全年 = 50（+ 上月 30 若本月是 1 月），去年同期（1 月 1 日到去年今天）= 50。——
    await tester.tap(find.byKey(const ValueKey('stats-mode-year')));
    await _settle(tester);
    final january = now.month == 1;
    final thisYear = january ? 8000 : 11000;
    final lastYear = january ? 8000 : 5000;
    const lastYearSameSpan = 5000;
    String yuan(int cents) => '¥${(cents ~/ 100)}.${(cents % 100).toString().padLeft(2, '0')}';
    expect(_text(tester, 'stats-expense-total'), yuan(thisYear));
    expect(
      _text(tester, 'stats-expense-compare'),
      '比去年同期多 ${yuan(thisYear - lastYearSameSpan)}',
    );
    expect(find.text('${now.year}年'), findsWidgets);
    // 年模式也不能翻到明年。
    await tester.tap(find.byKey(const ValueKey('stats-period-next')));
    await _settle(tester, 1);
    expect(_text(tester, 'stats-expense-total'), yuan(thisYear));
    await tester.tap(find.byKey(const ValueKey('stats-period-prev')));
    await _settle(tester);
    expect(_text(tester, 'stats-expense-total'), yuan(lastYear));

    // 点选周期：回到当前年。
    await tester.tap(find.byKey(const ValueKey('stats-period-label')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('stats-period-option-${now.year}')));
    await _settle(tester);
    expect(_text(tester, 'stats-expense-total'), yuan(thisYear));
  });

  testWidgets('统计页：数据变化（如同步写入）后自动刷新', (tester) async {
    final ids = _Ids();
    final h = await _pumpApp(tester, ids);
    expect(_text(tester, 'stats-expense-total'), '¥80.00');
    await tester.runAsync(() async {
      final now = DateTime.now();
      await _bill(h.db,
          title: '新账单', cents: 2000, at: DateTime(now.year, now.month, 1, 9), category: '交通');
    });
    await _settle(tester);
    expect(_text(tester, 'stats-expense-total'), '¥100.00');
    expect(_text(tester, 'stats-cat-amount-${ids.transport}'), '¥60.00');
  });

  for (final themeId in appThemeSpecs.keys) {
    testWidgets('统计页在主题 $themeId 下正常渲染', (tester) async {
      final ids = _Ids();
      await _pumpApp(tester, ids, themeId: themeId);
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('stats-donut')), findsOneWidget);
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('stats-trend-chart')),
        200,
        scrollable: find.descendant(
            of: find.byKey(const ValueKey('stats-list')), matching: find.byType(Scrollable)),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('stats-trend-caption')), findsOneWidget);
    });
  }
}
