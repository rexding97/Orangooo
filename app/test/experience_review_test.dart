// flutter test --no-pub test/experience_review_test.dart
// 固定界面输入，区分查询失败与成功返回空列表。断言期望行为。
import 'dart:async';

import 'package:chengtuan_ledger/core/theme/app_themes.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_providers.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/models.dart';
import 'package:chengtuan_ledger/features/items/items_page.dart';
import 'package:chengtuan_ledger/features/recurring/recurring_management_page.dart';
import 'package:chengtuan_ledger/features/savings/savings_page.dart';
import 'package:chengtuan_ledger/features/stats/stats_page.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Stream<List<T>> _rows<T>(bool fail) =>
    fail ? Stream.error(StateError('模拟读取失败')) : Stream.value(<T>[]);

// 只替换账单流，生产统计汇总、环比计算和页面状态都照常运行。
class _MonthlyBills extends Fake implements BillRepository {
  _MonthlyBills(this.failApril, this.april);
  final Stream<List<BillListItem>>? april;
  final bool Function() failApril;

  @override
  Stream<List<BillListItem>> watchBillList({
    required DateTime start,
    required DateTime end,
    int? memberId,
    int? tagId,
    int? accountId,
  }) {
    if (start.month == 4 && april != null) return april!;
    if (start.month == 4 && failApril()) return _rows(true);
    if (start.month != 4 && start.month != 5) return _rows(false);
    final cents = start.month == 5 ? 8000 : 3000;
    return Stream.value([
      BillListItem(
        bill: Bill(
          id: start.month,
          uuid: 'orange-${start.month}',
          createdAt: start,
          updatedAt: start,
          deviceId: 'orange',
          rev: 1,
          ledgerId: 1,
          type: BillType.expense,
          amount: cents,
          account: '',
          occurredAt: start,
          note: '',
          merchant: '',
          title: '橙子',
          reimburseStatus: ReimburseStatus.none,
          reimbursedAmount: 0,
          reimburseNote: '',
          originalAmount: 0,
          discountAmount: 0,
          excluded: false,
        ),
        category: null,
        member: null,
        tags: [],
        attachments: [],
        refundedCents: 0,
        netAmountCents: cents,
      ),
    ]);
  }
}

Widget _app(
  Widget page, {
  required bool Function() fail,
  Stream<List<BillListItem>>? april,
  Stream<List<RecurringRule>>? rules,
}) => ProviderScope(
  overrides: [
    ledgerIdentityProvider.overrideWithValue(LedgerIdentity.local),
    membersProvider.overrideWith((_) => _rows(false)),
    accountsProvider.overrideWith((_) => _rows(false)),
    categoriesProvider.overrideWith((_) => _rows(false)),
    tagsProvider.overrideWith((_) => _rows(false)),
    itemTypesProvider.overrideWith((_) => _rows(false)),
    itemsProvider.overrideWith((_) => _rows(fail())),
    savingsGoalsProvider.overrideWith((_) => _rows(fail())),
    recurringRulesProvider.overrideWith((_) => rules ?? _rows(fail())),
    billRepositoryProvider.overrideWithValue(_MonthlyBills(fail, april)),
  ],
  child: MaterialApp(theme: buildAppTheme(appThemes.first), home: page),
);

void main() {
  testWidgets('UX01/05 上期慢查询不影响本期，切月后不展示旧数字，真实空月份为零', (tester) async {
    final april = StreamController<List<BillListItem>>.broadcast();
    addTearDown(april.close);
    await tester.pumpWidget(
      _app(
        const StatsPage(filter: {'month': '2024-05'}),
        fail: () => false,
        april: april.stream,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final amount = find.byKey(const ValueKey('stats-expense-total'));
    expect(tester.widget<Text>(amount).data, '¥80.00');
    expect(find.text('上月没有支出'), findsNothing);
    expect(find.textContaining('失败'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('stats-period-prev')));
    await tester.pump();
    expect(amount, findsNothing);
    expect(find.byKey(const ValueKey('stats-list')), findsNothing);
    // 四月还未返回时切回五月，迟到的四月数据只能用于环比。
    await tester.tap(find.byKey(const ValueKey('stats-period-next')));
    await tester.pump();
    april.add([]);
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(amount).data, '¥80.00');
    expect(find.text('上月没有支出'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('stats-period-prev')));
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(amount).data, '¥0.00');
  });

  testWidgets('UX03 已显示的周期规则读取中断，错误时不再显示旧规则，恢复后重新展示', (tester) async {
    final rules = StreamController<List<RecurringRule>>();
    addTearDown(rules.close);
    final start = DateTime(2024, 5);
    final rent = RecurringRule(
      id: 1,
      uuid: 'orange-rent',
      createdAt: start,
      updatedAt: start,
      deviceId: 'orange',
      rev: 1,
      ledgerId: 1,
      enabled: true,
      frequency: RecurringFrequency.monthly,
      everyN: 1,
      startDate: start,
      type: BillType.expense,
      amount: 250000,
      account: '',
      note: '',
      merchant: '',
      title: '橙子房租',
      tagUuids: '[]',
    );
    await tester.pumpWidget(
      _app(
        const RecurringManagementPage(),
        fail: () => false,
        rules: rules.stream,
      ),
    );
    rules.add([rent]);
    await tester.pumpAndSettle();
    expect(find.textContaining('橙子房租'), findsOneWidget);
    rules.addError(StateError('模拟读取失败'));
    await tester.pumpAndSettle();
    expect(find.textContaining('橙子房租'), findsNothing);
    expect(find.textContaining('还没有周期记账规则'), findsNothing);
    expect(find.text('重试'), findsOneWidget);
    rules.add([rent]);
    await tester.pumpAndSettle();
    expect(find.textContaining('橙子房租'), findsOneWidget);
    expect(find.text('重试'), findsNothing);
  });

  for (final fail in [false, true]) {
    final state = fail ? '读取失败' : '正常对照';
    testWidgets('UX01 五月切到四月 $state', (tester) async {
      var broken = fail;
      await tester.pumpWidget(
        _app(const StatsPage(filter: {'month': '2024-05'}), fail: () => broken),
      );
      await tester.pumpAndSettle();
      final amount = find.byKey(const ValueKey('stats-expense-total'));
      expect(tester.widget<Text>(amount).data, '¥80.00');
      final prev = find.byKey(const ValueKey('stats-period-prev'));
      await tester.tap(prev);
      await tester.pumpAndSettle();
      expect(find.textContaining('4月'), findsWidgets);
      if (fail) {
        expect(amount, findsNothing);
        expect(find.textContaining('失败'), findsWidgets);
        expect(find.textContaining('模拟读取失败'), findsNothing);
        broken = false;
        await tester.tap(find.text('重试'));
        await tester.pumpAndSettle();
      }
      expect(tester.widget<Text>(amount).data, '¥30.00');
    });
    testWidgets('UX05 五月查看四月对比 $state', (tester) async {
      var broken = fail;
      await tester.pumpWidget(
        _app(const StatsPage(filter: {'month': '2024-05'}), fail: () => broken),
      );
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('stats-expense-total')))
            .data,
        '¥80.00',
      );
      if (fail) {
        expect(find.text('上月没有支出'), findsNothing);
        expect(
          find.byKey(const ValueKey('stats-income-compare')),
          findsNothing,
        );
        expect(find.textContaining('上月数据加载失败'), findsOneWidget);
        broken = false;
        await tester.tap(find.text('重试'));
        await tester.pumpAndSettle();
      }
      expect(find.text('比上月多 ¥50.00'), findsOneWidget);
    });
    for (final (id, page, hint) in const [
      ('UX02', SavingsPage(), '还没有存钱目标'),
      ('UX03', RecurringManagementPage(), '还没有周期记账规则'),
      ('UX04', ItemsPage(), '还没有物品'),
    ]) {
      testWidgets('$id $hint $state', (tester) async {
        var broken = fail;
        await tester.pumpWidget(_app(page, fail: () => broken));
        await tester.pumpAndSettle();
        if (fail) {
          expect(find.textContaining(hint), findsNothing);
          expect(find.textContaining('失败'), findsWidgets);
          expect(find.textContaining('模拟读取失败'), findsNothing);
          expect(find.byKey(const ValueKey('savings-summary')), findsNothing);
          broken = false;
          await tester.tap(find.text('重试'));
          await tester.pumpAndSettle();
        }
        expect(find.textContaining(hint), findsOneWidget);
      });
    }
  }
}
