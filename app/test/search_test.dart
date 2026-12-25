import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/app.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/core/widgets/svg_asset_cache.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/account_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/tag_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/features/bill_detail/bill_detail_page.dart';
import 'package:chengtuan_ledger/features/search/search_page.dart';

import 'test_fonts.dart';

Future<void> _settle(WidgetTester tester, [int rounds = 3]) async {
  for (var i = 0; i < rounds; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
    await tester.pump();
  }
  await tester.pumpAndSettle();
}

Future<int> _addBill(
  AppDatabase db, {
  required String merchant,
  required int cents,
  required DateTime occurredAt,
  required String categoryName,
  required String accountName,
  String note = '',
  List<int> tagIds = const [],
  BillType type = BillType.expense,
}) async {
  final ledger = (await db.select(db.ledgers).get()).first;
  final cats = await db.select(db.categories).get();
  final cat = cats.firstWhere(
    (c) => c.name == categoryName && c.kind == (type == BillType.income ? CategoryKind.income : CategoryKind.expense),
  );
  final accounts = await AccountRepository(db).getAccounts();
  final account = accounts.firstWhere((a) => a.name == accountName);
  return BillRepository(db).createBill(
    ledgerId: ledger.id,
    type: type,
    amountCents: cents,
    categoryId: cat.id,
    accountId: account.id,
    account: account.name,
    occurredAt: occurredAt,
    note: note,
    merchant: merchant,
    title: merchant,
    tagIds: tagIds,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await loadTestFonts();
    await SvgAssetCache.preload();
  });

  test('账单搜索仓库：备注/商户/分类名/标签名/账户名/金额、收支与日期筛选', () async {
    final db = AppDatabase(NativeDatabase.memory(), deviceId: 'device-search');
    addTearDown(db.close);
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    final ledger = (await db.select(db.ledgers).get()).first;
    final tagRepo = TagRepository(db);
    final parentTag = await tagRepo.createTag(ledgerId: ledger.id, name: '饮食');
    final childTag = await tagRepo.createTag(ledgerId: ledger.id, name: '下午茶', parentId: parentTag);
    await _addBill(
      db,
      merchant: '星巴克咖啡',
      cents: 2350,
      occurredAt: DateTime(2026, 12, 10, 14),
      categoryName: '咖啡',
      accountName: '微信支付',
      note: '和同事下午茶',
      tagIds: [childTag],
    );
    await _addBill(
      db,
      merchant: '超市采购',
      cents: 15650,
      occurredAt: DateTime(2026, 11, 20, 18),
      categoryName: '日用',
      accountName: '支付宝',
      note: '周末囤货',
    );
    await _addBill(
      db,
      merchant: '本月工资',
      cents: 800000,
      occurredAt: DateTime(2026, 12, 5, 9),
      categoryName: '工资',
      accountName: '银行卡',
      note: '12月工资',
      type: BillType.income,
    );
    final repo = BillRepository(db);
    Future<Set<String>> search(
      String q, {
      DateTime? start,
      DateTime? end,
      BillType? type,
    }) async {
      final list = filterBills(await repo.getAllItems(), await db.select(db.categories).get(), query: q, start: start, end: end, type: type);
      return {for (final it in list) it.bill.merchant};
    }

    expect(await search('星巴克'), {'星巴克咖啡'});
    expect(await search('下午茶'), {'星巴克咖啡'}, reason: '备注和标签名都能命中');
    expect(await search('咖啡'), {'星巴克咖啡'}, reason: '分类名命中');
    expect(await search('购物'), {'超市采购'}, reason: '父分类名也能命中');
    expect(await search('支付宝'), {'超市采购'}, reason: '账户名命中');
    expect(await search('23.5'), {'星巴克咖啡'}, reason: '金额 23.5 匹配 ¥23.50');
    expect(await search('¥23.50'), {'星巴克咖啡'});
    expect(await search('8000'), {'本月工资'});
    expect(await search('不存在的词'), isEmpty);
    expect(await search('下午茶 23.5'), {'星巴克咖啡'}, reason: '几个词分别在备注和金额里');
    expect(await search('  超市   支付宝 '), {'超市采购'});
    expect(await search('下午茶 支付宝'), isEmpty, reason: '每个词都要对得上');

    expect(await search('', type: BillType.expense), {'星巴克咖啡', '超市采购'});
    expect(await search('', type: BillType.income), {'本月工资'});
    expect(
      await search('', start: DateTime(2026, 12, 1), end: DateTime(2027, 1, 1)),
      {'星巴克咖啡', '本月工资'},
    );
    expect(
      await search('咖啡', start: DateTime(2026, 12, 1), end: DateTime(2027, 1, 1), type: BillType.expense),
      {'星巴克咖啡'},
    );
  });

  testWidgets('搜索页：主页入口、关键词/金额/收支/本月筛选、顶部合计与空结果', (tester) async {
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
      tmpDir = await Directory.systemTemp.createTemp('chengtuan_search_ui_');
      store = MediaStore(Directory('${tmpDir.path}/support'));
      await store.ensureDirectories();
      db = AppDatabase(NativeDatabase.memory(), deviceId: 'search-ui-device');
      await seedIfNeeded(db, now: DateTime(2026, 12, 1));
      final now = DateTime.now();
      await _addBill(
        db,
        merchant: '星巴克咖啡',
        cents: 2350,
        occurredAt: DateTime(now.year, now.month, 10, 14),
        categoryName: '咖啡',
        accountName: '微信支付',
        note: '和同事下午茶',
      );
      await _addBill(
        db,
        merchant: '超市采购',
        cents: 15650,
        occurredAt: DateTime(now.year, now.month - 1, 15, 18),
        categoryName: '日用',
        accountName: '支付宝',
        note: '周末囤货',
      );
      await _addBill(
        db,
        merchant: '本月工资',
        cents: 800000,
        occurredAt: DateTime(now.year, now.month, 5, 9),
        categoryName: '工资',
        accountName: '银行卡',
        note: '12月工资',
        type: BillType.income,
      );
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

    // 主页顶部搜索入口 → 搜索页。
    await tester.tap(find.byKey(const ValueKey('home-search-button')));
    await tester.pumpAndSettle();
    expect(find.byType(SearchPage), findsOneWidget);
    await _settle(tester);
    expect(tester.widget<Text>(find.byKey(const ValueKey('search-total-count'))).data, '共 3 笔');
    expect(tester.widget<Text>(find.byKey(const ValueKey('search-total-expense'))).data, '¥180.00');
    expect(tester.widget<Text>(find.byKey(const ValueKey('search-total-income'))).data, '¥8,000.00');

    // 金额搜索：23.5 → 匹配 ¥23.50。
    await tester.enterText(find.byKey(const ValueKey('search-field')), '23.5');
    await _settle(tester);
    expect(find.text('星巴克咖啡'), findsOneWidget);
    expect(find.text('超市采购'), findsNothing);
    expect(find.text('本月工资'), findsNothing);
    expect(tester.widget<Text>(find.byKey(const ValueKey('search-total-count'))).data, '共 1 笔');
    expect(tester.widget<Text>(find.byKey(const ValueKey('search-total-expense'))).data, '¥23.50');

    // 备注搜索。
    await tester.tap(find.byKey(const ValueKey('search-clear')));
    await _settle(tester);
    await tester.enterText(find.byKey(const ValueKey('search-field')), '下午茶');
    await _settle(tester);
    expect(find.text('星巴克咖啡'), findsOneWidget);
    expect(tester.widget<Text>(find.byKey(const ValueKey('search-total-count'))).data, '共 1 笔');

    // 清空 → 收支筛选。
    await tester.tap(find.byKey(const ValueKey('search-clear')));
    await _settle(tester);
    await tester.tap(find.byKey(const ValueKey('search-type-income')));
    await _settle(tester);
    expect(find.text('本月工资'), findsOneWidget);
    expect(find.text('星巴克咖啡'), findsNothing);
    expect(find.text('超市采购'), findsNothing);
    expect(tester.widget<Text>(find.byKey(const ValueKey('search-total-income'))).data, '¥8,000.00');
    await tester.tap(find.byKey(const ValueKey('search-type-all')));
    await _settle(tester);
    expect(find.text('星巴克咖啡'), findsOneWidget);
    expect(find.text('超市采购'), findsOneWidget);
    expect(find.text('本月工资'), findsOneWidget);

    // 本月筛选：上个月的超市采购被排除。
    await tester.tap(find.byKey(const ValueKey('search-date-month')));
    await _settle(tester);
    expect(find.text('超市采购'), findsNothing);
    expect(find.text('星巴克咖啡'), findsOneWidget);
    expect(find.text('本月工资'), findsOneWidget);
    expect(tester.widget<Text>(find.byKey(const ValueKey('search-total-count'))).data, '共 2 笔');
    expect(tester.widget<Text>(find.byKey(const ValueKey('search-total-expense'))).data, '¥23.50');
    await tester.tap(find.byKey(const ValueKey('search-date-all')));
    await _settle(tester);
    expect(find.text('超市采购'), findsOneWidget);
    expect(tester.widget<Text>(find.byKey(const ValueKey('search-total-count'))).data, '共 3 笔');

    // 无结果。
    await tester.enterText(find.byKey(const ValueKey('search-field')), '不存在的关键词');
    await _settle(tester);
    expect(find.byKey(const ValueKey('search-empty')), findsOneWidget);
    expect(find.text('没有找到匹配的账单'), findsOneWidget);
    expect(tester.widget<Text>(find.byKey(const ValueKey('search-total-count'))).data, '共 0 笔');

    // 点结果进入账单详情。
    await tester.tap(find.byKey(const ValueKey('search-clear')));
    await _settle(tester);
    await tester.tap(find.text('星巴克咖啡'));
    await tester.pumpAndSettle();
    expect(find.byType(BillDetailPage), findsOneWidget);
  });
}
