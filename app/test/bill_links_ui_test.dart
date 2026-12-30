// 详情页里的「计入收支」和「主从账单」两张卡片，连同挑账单的页面。
import 'dart:io';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/core/theme/app_themes.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/ledger_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/features/add_bill/add_bill_page.dart';
import 'package:chengtuan_ledger/features/bill_detail/bill_links_card.dart';
import 'package:chengtuan_ledger/features/bills/bill_picker_page.dart';

import 'ledger_ui_fakes.dart';
import 'test_fonts.dart';

void main() {
  setUpAll(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    await loadTestFonts();
  });

  late AppDatabase db;
  late BillRepository bills;
  final ids = <String, int>{};
  final day = DateTime(2026, 12, 18, 12);

  /// 打开「[of]」这笔的卡片。账本里有：聚餐、蛋糕、团子转我的（收入）、帮同事垫的。
  Future<void> open(
    WidgetTester tester, {
    String of = '聚餐',
    double width = 390,
    double scale = 1,
    Future<void> Function()? arrange,
    Widget Function(int billId)? page,
  }) async {
    tester.view.physicalSize = Size(width, 844);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = scale;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    late SharedPreferences prefs;
    late Directory dir;
    late MediaStore store;
    await tester.runAsync(() async {
      SharedPreferences.setMockInitialValues({});
      prefs = await SharedPreferences.getInstance();
      dir = await Directory.systemTemp.createTemp('bill_links_');
      store = MediaStore(dir);
      await store.ensureDirectories();
      db = AppDatabase(NativeDatabase.memory(), deviceId: 'test');
      await seedIfNeeded(db, now: DateTime(2026, 12, 1));
      bills = BillRepository(db);
      final ledger = (await LedgerRepository(db).getDefaultLedger()).id;
      ids.clear();
      for (final (title, cents, type) in [
        ('聚餐', 50000, BillType.expense),
        ('蛋糕', 12000, BillType.expense),
        ('团子转我的', 20000, BillType.income),
        ('帮同事垫的一笔很长很长很长的名字', 30000, BillType.expense),
      ]) {
        ids[title] = await bills.createBill(
          ledgerId: ledger, type: type, amountCents: cents, occurredAt: day.add(Duration(minutes: ids.length)), title: title,
        );
      }
      await arrange?.call();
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
        child: MaterialApp(
          theme: buildAppTheme(themeSpecById('')),
          home: page?.call(ids[of]!) ?? Scaffold(body: SingleChildScrollView(child: BillLinksCard(billId: ids[of]!))),
        ),
      ),
    );
    await wait(tester);
  }

  testWidgets('没有关联的账单：能改成不计入收支，能撤销', (tester) async {
    await open(tester);
    expect(find.text('照常计入'), findsOneWidget);
    expect(key('bill-detail-link'), findsOneWidget);

    await tester.tap(key('bill-detail-counting-toggle'));
    await wait(tester);
    expect(find.text('不计入收支'), findsOneWidget);
    expect(find.textContaining('不算进支出、收入、预算和统计'), findsOneWidget);
    expect((await tester.runAsync(() => bills.getBill(ids['聚餐']!)))!.excluded, isTrue);

    await tester.tap(find.text('撤销'));
    await wait(tester);
    expect(find.text('照常计入'), findsOneWidget);
    expect((await tester.runAsync(() => bills.getBill(ids['聚餐']!)))!.excluded, isFalse);
    await close(tester);
  });

  testWidgets('挑几笔从账单：这笔变成主账单，列出从账单和合计；能逐笔解除', (tester) async {
    await open(tester);
    await tester.tap(key('bill-detail-link'));
    await wait(tester);
    await tester.tap(key('bill-link-as-main'));
    await wait(tester);
    expect(find.byType(BillPickerPage), findsOneWidget);
    expect(key('bill-pick-${ids['聚餐']}'), findsNothing, reason: '不能关联到它自己');
    final confirm = key('bill-picker-confirm');
    expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
    await tester.tap(key('bill-pick-${ids['蛋糕']}'));
    await tester.tap(key('bill-pick-${ids['团子转我的']}'));
    await wait(tester);
    expect(find.text('关联（2 笔）'), findsOneWidget);
    await tester.tap(confirm);
    await wait(tester);

    expect(find.byType(BillPickerPage), findsNothing);
    expect(find.text('主账单 · 带 2 笔'), findsOneWidget);
    // 聚餐 500 + 蛋糕 120 − 团子转回来的 200。
    expect(find.text('连同从账单一共花了 ¥420.00'), findsOneWidget);
    expect(key('bill-sub-${ids['蛋糕']}'), findsOneWidget);
    expect(find.text('+¥200.00'), findsOneWidget);

    await tester.tap(key('bill-sub-unlink-${ids['团子转我的']}'));
    await wait(tester);
    expect(find.text('主账单 · 带 1 笔'), findsOneWidget);
    expect(find.text('连同从账单一共花了 ¥620.00'), findsOneWidget);
    await tester.tap(find.text('撤销'));
    await wait(tester);
    expect(find.text('主账单 · 带 2 笔'), findsOneWidget);
    await close(tester);
  });

  testWidgets('从账单：写着主账单是哪笔，能解除；带着从账单的不能再挂到别处', (tester) async {
    await open(tester, of: '蛋糕', arrange: () => bills.linkSubBills(ids['聚餐']!, [ids['蛋糕']!]));
    expect(find.text('从账单'), findsOneWidget);
    expect(find.text('主账单：聚餐'), findsOneWidget);
    await tester.tap(key('bill-detail-unlink'));
    await wait(tester);
    expect(key('bill-detail-link'), findsOneWidget);

    // 改挂到「聚餐」下面：挑主账单时不列从账单，也不列自己。
    await tester.runAsync(() => bills.linkSubBills(ids['聚餐']!, [ids['团子转我的']!]));
    await wait(tester);
    await tester.tap(key('bill-detail-link'));
    await wait(tester);
    await tester.tap(key('bill-link-as-sub'));
    await wait(tester);
    expect(key('bill-pick-${ids['团子转我的']}'), findsNothing);
    expect(key('bill-pick-${ids['蛋糕']}'), findsNothing);
    await tester.tap(key('bill-pick-${ids['聚餐']}'));
    await wait(tester);
    expect(find.text('主账单：聚餐'), findsOneWidget);
    await close(tester);
  });

  testWidgets('最窄的屏加大字号，名字很长、合计是反过来的，都不溢出', (tester) async {
    await open(
      tester,
      of: '团子转我的',
      width: 320,
      scale: 2,
      arrange: () async {
        await bills.linkSubBills(ids['团子转我的']!, [ids['聚餐']!, ids['帮同事垫的一笔很长很长很长的名字']!]);
        await bills.setExcluded([ids['帮同事垫的一笔很长很长很长的名字']!], true);
      },
    );
    expect(find.text('主账单 · 带 2 笔'), findsOneWidget);
    // 收入 200 下面挂了 500 的支出（另一笔不计入收支）：反过来成了净支出。
    expect(find.textContaining('净支出 ¥300.00'), findsOneWidget);
    expect(find.textContaining('不计入收支'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await close(tester);
  });

  testWidgets('改账单的页面里也能标成不计入收支，再打开还是标着的', (tester) async {
    await open(tester, page: (id) => AddBillPage(editBillId: id));
    final row = key('add-bill-excluded');
    if (row.evaluate().isEmpty) {
      await tester.tap(key('add-bill-more-toggle'));
      await wait(tester);
    }
    await tester.ensureVisible(row);
    await wait(tester);
    expect(find.text('照常计入'), findsOneWidget);
    await tester.tap(row);
    await wait(tester);
    expect(find.textContaining('不计入：照常留着'), findsOneWidget);
    // 金额键盘开着的时候保存按钮在它下面，先收起来。
    if (key('add-bill-confirm').evaluate().isEmpty) {
      await tester.tap(key('keypad-collapse'));
      await wait(tester);
    }
    await tester.tap(key('add-bill-confirm'));
    await wait(tester);
    final saved = (await tester.runAsync(() => bills.getBill(ids['聚餐']!)))!;
    expect((saved.excluded, saved.amount, saved.title), (true, 50000, '聚餐'));
    await close(tester);
  });

  test('合计的说法：花了、收入，或者反过来', () {
    expect(billGroupTotalLabel(BillType.expense, 42000), '连同从账单一共花了 ¥420.00');
    expect(billGroupTotalLabel(BillType.income, 42000), '连同从账单一共收入 ¥420.00');
    expect(billGroupTotalLabel(BillType.expense, -500), contains('净收入 ¥5.00'));
    expect(billGroupTotalLabel(BillType.income, -500), contains('净支出 ¥5.00'));
    expect(billGroupTotalLabel(BillType.expense, 0), '连同从账单一共花了 ¥0.00');
  });
}

/// 数据库的读写在测试的假时钟外面跑，中间让它真的走一会儿。
Future<void> wait(WidgetTester tester) async {
  for (var i = 0; i < 4; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
    await settle(tester);
  }
}

Future<void> close(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(seconds: 5));
}
