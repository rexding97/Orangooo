// 失败时不能编造零金额或“已删除”。重试后真正的空数据仍走原有空状态。
import 'dart:async';
import 'dart:io';

import 'package:chengtuan_ledger/core/theme/app_themes.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_providers.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/category_repository.dart';
import 'package:chengtuan_ledger/data/repositories/item_repository.dart';
import 'package:chengtuan_ledger/data/repositories/ledger_repository.dart';
import 'package:chengtuan_ledger/data/repositories/models.dart';
import 'package:chengtuan_ledger/features/accounts/account_detail_page.dart';
import 'package:chengtuan_ledger/features/accounts/account_management_page.dart';
import 'package:chengtuan_ledger/features/add_bill/add_bill_page.dart';
import 'package:chengtuan_ledger/features/bill_detail/add_refund_page.dart';
import 'package:chengtuan_ledger/features/bill_detail/bill_detail_page.dart';
import 'package:chengtuan_ledger/features/bill_detail/bill_peek_sheet.dart';
import 'package:chengtuan_ledger/features/bills/bill_collection_view.dart';
import 'package:chengtuan_ledger/features/budget/budget_page.dart';
import 'package:chengtuan_ledger/features/categories/category_management_page.dart';
import 'package:chengtuan_ledger/features/items/item_detail_page.dart';
import 'package:chengtuan_ledger/features/items/item_edit_page.dart';
import 'package:chengtuan_ledger/features/reimbursement/reimbursement_page.dart';
import 'package:chengtuan_ledger/features/search/search_page.dart';
import 'package:chengtuan_ledger/features/stats/stats_category_bills_page.dart';
import 'package:chengtuan_ledger/features/stats/stats_models.dart';
import 'package:chengtuan_ledger/features/tags/tag_detail_page.dart';
import 'package:chengtuan_ledger/features/tags/tag_management_page.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Reads extends Fake
    implements
        BillRepository,
        LedgerRepository,
        CategoryRepository,
        ItemRepository {
  _Reads(this.source);
  String source;
  Stream<List<Tag>>? tagStream;
  int attempts = 0;
  @override
  Future<BillDetail?> getBillDetail(int billId) async {
    attempts++;
    if (source == 'edit') throw StateError('模拟故障');
    return null;
  }

  @override
  Future<ItemDetail?> getItemDetail(int id) async {
    attempts++;
    if (source == 'edit') throw StateError('模拟故障');
    return null;
  }

  Stream<T> read<T>(String key, T value) =>
      key == source ? Stream.error(StateError('模拟故障')) : Stream.value(value);

  @override
  Stream<List<BillListItem>> watchBillList({
    required DateTime start,
    required DateTime end,
    int? memberId,
    int? tagId,
    int? accountId,
  }) =>
      source == 'slowYear' && end.year > start.year && start.month == end.month
      ? Stream.fromFuture(Completer<List<BillListItem>>().future)
      : read('bills', []);
  @override
  Stream<List<BillListItem>> watchAllItems() => read('bills', []);
  @override
  Stream<List<BillListItem>> watchReimbursementItems() => read('bills', []);
  @override
  Stream<BillDetail?> watchBillDetail(int billId) => read('detail', null);
  @override
  Stream<ItemDetail?> watchItemDetail(int id) => read('item', null);
  @override
  Future<Ledger> getDefaultLedger() async {
    if (source == 'profile') throw StateError('模拟偏好读取失败');
    return Ledger(
      id: 1,
      uuid: 'orange',
      createdAt: DateTime(2024),
      updatedAt: DateTime(2024),
      deviceId: 'orange',
      rev: 1,
      name: '橙子',
      currency: 'CNY',
    );
  }

  @override
  Future<List<Category>> getCategories({
    bool includeHidden = false,
    CategoryKind? kind,
  }) async {
    if (source == 'categoryEdit') throw StateError('模拟故障');
    return [];
  }
}

Widget _app(Widget page, _Reads r) => ProviderScope(
  overrides: [
    mediaStoreProvider.overrideWithValue(MediaStore(Directory.systemTemp)),
    ledgerIdentityProvider.overrideWithValue(LedgerIdentity.local),
    billRepositoryProvider.overrideWithValue(r),
    ledgerRepositoryProvider.overrideWithValue(r),
    categoryRepositoryProvider.overrideWithValue(r),
    itemRepositoryProvider.overrideWithValue(r),
    itemTypesProvider.overrideWith((_) => r.read('types', [])),
    membersProvider.overrideWith((_) => r.read('members', [])),
    tagsProvider.overrideWith((_) => r.tagStream ?? r.read('tags', [])),
    budgetsProvider.overrideWith((_) => r.read('budgets', [])),
    accountsProvider.overrideWith((_) => r.read('accounts', [])),
    categoriesProvider.overrideWith((_) => r.read('categories', [])),
  ],
  child: MaterialApp(theme: buildAppTheme(appThemes.first), home: page),
);

void main() {
  testWidgets('切到年度预算后等待读取时不展示月度计算结果', (tester) async {
    await tester.pumpWidget(_app(const BudgetPage(), _Reads('slowYear')));
    await tester.pumpAndSettle();
    final card = find.byKey(const ValueKey('budget-overall-card'));
    expect(card, findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('budget-tab-yearly')));
    await tester.pump();
    expect(card, findsNothing);
    await tester.pump(const Duration(milliseconds: 200));
    expect(card, findsNothing);
  });

  for (final (label, page) in const [
    ('账单编辑', AddBillPage(editBillId: 1)),
    ('账单复制', AddBillPage(copyBillId: 1)),
    ('物品编辑', ItemEditPage(editItemId: 1)),
    ('退款编辑', AddRefundPage(billId: 1, refundId: 1)),
  ]) {
    testWidgets('$label 读取原记录失败时禁止提交空表单，重试只读一次', (tester) async {
      final r = _Reads('edit');
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [sharedPreferencesProvider.overrideWithValue(prefs)],
          child: _app(page, r),
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump();
      expect(find.byType(TextField), findsNothing);
      expect(find.textContaining('模拟故障'), findsNothing);
      expect(find.text('重试'), findsOneWidget);
      expect(r.attempts, 1);
      await tester.tap(find.text('重试'));
      await tester.pump();
      await tester.pump();
      expect(r.attempts, 2);
      expect(find.text('重试'), findsOneWidget);
    });
  }

  testWidgets('核对草稿时图片复制失败留在本页，连点只提交一次并能重试', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final gate = Completer<void>();
    var calls = 0;
    String? submitted;
    final slot = DraftSlot(
      title: '核对早餐',
      isRefund: false,
      remember: false,
      reimbursement: null,
      refundTitle: null,
      onPickRefund: () async => null,
      onDone: (values, step) async {
        calls++;
        if (calls == 1) {
          await gate.future;
          throw const FileSystemException('模拟复制失败');
        }
        submitted = values.title;
      },
    );
    final page = AddBillPage(
      draft: slot,
      prefill: const BillPrefill(
        isIncome: false,
        amountCents: 1200,
        title: '橙子早餐',
      ),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [sharedPreferencesProvider.overrideWithValue(prefs)],
        child: _app(page, _Reads('profile')),
      ),
    );
    await tester.pumpAndSettle();
    final confirm = find.byKey(const ValueKey('add-bill-confirm'));
    await tester.tap(confirm);
    await tester.tap(confirm);
    expect(calls, 1);
    gate.complete();
    await tester.pumpAndSettle();
    expect(find.textContaining('草稿图片保存失败'), findsOneWidget);
    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect(calls, 2);
    expect(submitted, '橙子早餐');
  });

  testWidgets('记账途中标签读取中断，重试恢复已输入的标题', (tester) async {
    final controller = StreamController<List<Tag>>();
    addTearDown(controller.close);
    final r = _Reads('')..tagStream = controller.stream;
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [sharedPreferencesProvider.overrideWithValue(prefs)],
        child: _app(const AddBillPage(), r),
      ),
    );
    controller.add([]);
    await tester.pumpAndSettle();
    final title = find.byKey(const ValueKey('add-bill-title-field'));
    await tester.enterText(title, '橙子早餐');
    controller.addError(StateError('模拟故障'));
    await tester.pumpAndSettle();
    expect(find.text('保存'), findsNothing);
    r.tagStream = null;
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(title).controller!.text, '橙子早餐');
  });

  for (final source in ['members', 'accounts', 'tags', 'categories']) {
    testWidgets('记一笔 $source 读取失败时不使用空选项提交，重试后可填表', (tester) async {
      final r = _Reads(source);
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [sharedPreferencesProvider.overrideWithValue(prefs)],
          child: _app(const AddBillPage(), r),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('保存'), findsNothing);
      expect(find.text('重试'), findsOneWidget);
      r.source = '';
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      expect(find.text('重试'), findsNothing);
      expect(
        find.byKey(const ValueKey('add-bill-title-field')),
        findsOneWidget,
      );
    });
  }

  final drill = StatsCategoryBillsPage(
    query: (
      period: StatsPeriod(StatsMode.month, DateTime(2024, 5)),
      memberId: null,
      tagId: null,
      accountId: null,
    ),
    kind: StatsKind.expense,
    topCategoryId: 0,
    title: '未分类',
  );
  for (final (name, page, source, restored) in [
    ('账户列表', const AccountManagementPage(), 'accounts', '还没有账户'),
    ('标签列表', const TagManagementPage(), 'tags', '还没有标签'),
    ('账户详情', const AccountDetailPage(accountId: 1), 'accounts', '账户不存在或已删除'),
    ('标签详情', const TagDetailPage(tagId: 1), 'tags', '标签不存在或已删除'),
    ('账单详情', const BillDetailPage(billId: 1), 'detail', '账单不存在或已删除'),
    ('物品详情', const ItemDetailPage(itemId: 1), 'item', '物品不存在或已删除'),
    ('预算设置', const BudgetPage(), 'budgets', '还没有分类预算'),
    ('预算分类', const BudgetPage(), 'categories', '还没有分类预算'),
    ('预算支出', const BudgetPage(), 'bills', '还没有分类预算'),
    ('报销', const ReimbursementPage(), 'bills', 'reimburse-summary'),
    ('搜索', const SearchPage(), 'bills', 'search-total-expense'),
    ('搜索分类', const SearchPage(), 'categories', 'search-total-expense'),
    (
      '账户明细',
      const Scaffold(body: BillCollectionView(accountId: 1)),
      'bills',
      'collection-expense',
    ),
    ('统计下钻', drill, 'bills', 'stats-drill-total'),
    ('下钻分类', drill, 'categories', 'stats-drill-total'),
    ('分类管理', const CategoryManagementPage(), 'categoryEdit', 'cat-add-top'),
    ('退款原账单', const AddRefundPage(billId: 1), 'detail', '原账单不存在或已删除'),
  ]) {
    testWidgets('$name 读取失败能重试，成功后才显示真实空状态', (tester) async {
      final r = _Reads(source);
      await tester.pumpWidget(_app(page, r));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump();
      final normal = restored.contains('-')
          ? find.byKey(ValueKey(restored))
          : find.textContaining(restored);
      expect(normal, findsNothing);
      expect(find.textContaining('模拟故障'), findsNothing);
      expect(find.text('重试'), findsOneWidget);
      r.source = '';
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      expect(find.text('重试'), findsNothing);
      expect(normal, findsWidgets);
    });
  }
  testWidgets('相似账单：只有成功查询为空才显示已删除', (tester) async {
    final r = _Reads('detail');
    await tester.pumpWidget(
      _app(
        Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => showBillPeek(context, [1]),
              child: const Text('查看'),
            ),
          ),
        ),
        r,
      ),
    );
    await tester.tap(find.text('查看'));
    await tester.pumpAndSettle();
    expect(find.text('已删除'), findsNothing);
    r.source = '';
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(find.text('已删除'), findsOneWidget);
  });
}
