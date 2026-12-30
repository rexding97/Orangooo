import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/icons/icon_catalog.dart';
import 'database/app_database.dart';
import 'media/media_store.dart';
import 'repositories/account_repository.dart';
import 'repositories/attachment_repository.dart';
import 'repositories/bill_merge.dart';
import 'repositories/bill_repository.dart';
import 'repositories/budget_repository.dart';
import 'repositories/category_repository.dart';
import 'repositories/ledger_repository.dart';
import 'repositories/member_repository.dart';
import 'repositories/refund_repository.dart';
import 'repositories/item_repository.dart';
import 'repositories/recurring_repository.dart';
import 'repositories/savings_repository.dart';
import 'repositories/tag_repository.dart';

/// 在 `main()` 中 override。
final appDatabaseProvider = Provider<AppDatabase>((ref) {
  throw UnimplementedError('请在 main() 中 override appDatabaseProvider');
});

/// 在 `main()` 中 override（需要先 await MediaStore.open()）。
final mediaStoreProvider = Provider<MediaStore>((ref) {
  throw UnimplementedError('请在 main() 中 override mediaStoreProvider');
});

final ledgerRepositoryProvider = Provider<LedgerRepository>(
  (ref) => LedgerRepository(ref.watch(appDatabaseProvider)),
);
final memberRepositoryProvider = Provider<MemberRepository>(
  (ref) => MemberRepository(ref.watch(appDatabaseProvider)),
);
final categoryRepositoryProvider = Provider<CategoryRepository>(
  (ref) => CategoryRepository(ref.watch(appDatabaseProvider)),
);
final tagRepositoryProvider = Provider<TagRepository>(
  (ref) => TagRepository(ref.watch(appDatabaseProvider)),
);
final billRepositoryProvider = Provider<BillRepository>(
  (ref) => BillRepository(ref.watch(appDatabaseProvider)),
);
final attachmentRepositoryProvider = Provider<AttachmentRepository>(
  (ref) => AttachmentRepository(ref.watch(appDatabaseProvider)),
);
final refundRepositoryProvider = Provider<RefundRepository>(
  (ref) => RefundRepository(ref.watch(appDatabaseProvider)),
);
final recurringRepositoryProvider = Provider<RecurringRepository>(
  (ref) => RecurringRepository(ref.watch(appDatabaseProvider)),
);
final billMergerProvider = Provider<BillMerger>(
  (ref) => BillMerger(ref.watch(appDatabaseProvider)),
);
final accountRepositoryProvider = Provider<AccountRepository>(
  (ref) => AccountRepository(ref.watch(appDatabaseProvider)),
);
final budgetRepositoryProvider = Provider<BudgetRepository>(
  (ref) => BudgetRepository(ref.watch(appDatabaseProvider)),
);
final savingsRepositoryProvider = Provider<SavingsRepository>(
  (ref) => SavingsRepository(ref.watch(appDatabaseProvider)),
);
final itemRepositoryProvider = Provider<ItemRepository>(
  (ref) => ItemRepository(ref.watch(appDatabaseProvider)),
);

final membersProvider = StreamProvider(
  (ref) => ref.watch(memberRepositoryProvider).watchMembers(),
);
/// 所有未删除分类（含隐藏分类，供主页/详情回显旧账单；
/// 记一笔与管理页自行按 `hidden`、`kind` 过滤）。
final categoriesProvider = StreamProvider(
  (ref) => ref.watch(categoryRepositoryProvider).watchCategories(includeHidden: true),
);
final tagsProvider = StreamProvider(
  (ref) => ref.watch(tagRepositoryProvider).watchTags(),
);
final defaultLedgerProvider = StreamProvider(
  (ref) => ref.watch(ledgerRepositoryProvider).watchDefaultLedger(),
);
final recurringRulesProvider = StreamProvider(
  (ref) => ref.watch(recurringRepositoryProvider).watchRules(),
);
final accountsProvider = StreamProvider(
  (ref) => ref.watch(accountRepositoryProvider).watchAccounts(),
);
final budgetsProvider = StreamProvider(
  (ref) => ref.watch(budgetRepositoryProvider).watchBudgets(),
);
final savingsGoalsProvider = StreamProvider(
  (ref) => ref.watch(savingsRepositoryProvider).watchGoalDetails(),
);
// 首页的「待核对」提示。
final overBillsProvider = StreamProvider(
  (ref) => ref.watch(billRepositoryProvider).watchOverBills(),
);
final overdrawnGoalsProvider = StreamProvider(
  (ref) => ref.watch(savingsRepositoryProvider).watchOverdrawnGoals(),
);
final itemTypesProvider = StreamProvider(
  (ref) => ref.watch(itemRepositoryProvider).watchTypes(),
);
final itemsProvider = StreamProvider(
  (ref) => ref.watch(itemRepositoryProvider).watchItemDetails(),
);

/// 内置图标目录，供图标选择器 / 分类管理使用。
const builtinIconsProvider = builtinIcons;
