import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../features/accounts/account_detail_page.dart';
import '../../features/accounts/account_management_page.dart';
import '../../features/add_bill/add_bill_page.dart';
import '../../features/ai_import/ai_import_page.dart';
import '../../features/assistant/assistant_page.dart';
import '../../features/budget/budget_page.dart';
import '../../features/bill_detail/add_refund_page.dart';
import '../../features/bill_detail/bill_detail_page.dart';
import '../../features/categories/category_management_page.dart';
import '../../features/home/home_page.dart';
import '../../features/items/item_detail_page.dart';
import '../../features/items/item_edit_page.dart';
import '../../features/items/items_page.dart';
import '../../features/period/period_page.dart';
import '../../features/trash/trash_page.dart';
import '../../features/recurring/recurring_management_page.dart';
import '../../features/reimbursement/reimbursement_page.dart';
import '../../features/savings/savings_page.dart';
import '../../features/search/search_page.dart';
import '../../features/about/about_page.dart';
import '../../features/about/notices_page.dart';
import '../../features/about/update_page.dart';
import '../../features/settings/ai_settings_page.dart';
import '../../features/settings/backup_settings_page.dart';
import '../../features/settings/cloud_backup_page.dart';
import '../../features/settings/migration_page.dart';
import '../../features/settings/legacy_import_page.dart';
import '../../features/settings/screenshot_capture_settings_page.dart';
import '../../features/settings/settings_page.dart';
import '../../features/settings/account_page.dart';
import '../../features/settings/account_security_page.dart';
import '../../features/settings/ai_advanced_settings_page.dart';
import '../../features/settings/theme_settings_page.dart';
import '../../features/stats/stats_page.dart';
import '../../features/tags/tag_detail_page.dart';
import '../../features/tags/tag_management_page.dart';
import '../../data/ledgers/ledger_providers.dart';
import '../../features/ledgers/ledger_settings_page.dart';
import '../../features/ledgers/my_ledgers_page.dart';
import '../../features/ledgers/new_ledger_page.dart';
import '../../features/ledgers/sync_mode_page.dart';
import '../../features/ledgers/ledger_import_page.dart';
import '../../features/ledgers/moved_ledger_page.dart';
import '../../features/p2p/devices_page.dart';
import '../../features/p2p/invite_page.dart';
import '../../features/p2p/join_page.dart';
import '../../features/p2p/conflicts_page.dart';
import '../../features/p2p/p2p_settings_page.dart';
import '../../features/p2p/diagnostics_page.dart';
import '../../data/database/tables.dart';

/// 路由路径常量。
abstract final class AppRoutes {
  static const home = '/';
  static const search = '/search';
  static const stats = '/stats';
  static const assistant = '/assistant';

  /// 所有待核对的账；关掉时带回记下了几笔。
  static const pending = '/pending';
  static const billNew = '/bill/new';
  static const billDetail = '/bill/:id';
  static const billRefund = '/bill/:id/refund';
  static const settings = '/settings';
  static const settingsTheme = '/settings/theme';
  static const settingsCategories = '/settings/categories';
  static const settingsAccounts = '/settings/accounts';
  static const settingsAccountDetail = '/settings/accounts/:id';
  static const settingsTags = '/settings/tags';
  static const settingsTagDetail = '/settings/tags/:id';
  static const settingsRecurring = '/settings/recurring';
  static const settingsReimbursement = '/settings/reimbursement';
  static const settingsBudget = '/settings/budget';
  static const settingsSavings = '/settings/savings';
  static const settingsItems = '/settings/items';
  static const settingsItemNew = '/settings/items/new';
  static const settingsItemDetail = '/settings/items/:id';
  static const settingsItemEdit = '/settings/items/:id/edit';
  static const account = '/settings/account';
  static const accountSecurity = '/settings/account/security';
  static const settingsScreenshotCapture = '/settings/screenshot-capture';
  static const settingsPeriod = '/settings/period';
  static const settingsTrash = '/settings/trash';
  static const settingsAi = '/settings/ai';
  static const settingsAiChannel = '/settings/ai-channel';
  static const settingsBackup = '/settings/backup';
  static const settingsCloudBackup = '/settings/backup/cloud';
  static const settingsAbout = '/settings/about';
  static const legacyImport = '/settings/import-legacy';
  static const settingsMigrate = '/settings/migrate';
  static const settingsUpdate = '/settings/about/update';
  static const settingsNotices = '/settings/about/notices';
  static const ledgersMine = '/ledgers';
  static const ledgerNew = '/ledgers/new';
  static const ledgerSettings = '/ledgers/settings';
  static const ledgerSyncMode = '/ledgers/mode';
  static const ledgerImport = '/ledgers/import';
  static const ledgerMoved = '/ledgers/moved';
  static const p2pDevices = '/p2p/devices';
  static const p2pInvite = '/p2p/invite';
  static const p2pJoin = '/p2p/join';
  static const p2pConflicts = '/p2p/conflicts';
  static const p2pSettings = '/p2p/settings';
  static const p2pDiagnostics = '/p2p/diagnostics';

  // 简写别名（页面里常用）
  static const items = settingsItems;
  static const itemNew = settingsItemNew;

  static String billDetailPath(int id) => '/bill/$id';
  static String billRefundPath(int id, {int? edit}) =>
      '/bill/$id/refund${edit == null ? '' : '?edit=$edit'}';
  static String billEditPath(int id) => '/bill/new?edit=$id';
  static String billCopyPath(int id) => '/bill/new?copy=$id';
  static String accountDetailPath(int id) => '/settings/accounts/$id';
  static String tagDetailPath(int id) => '/settings/tags/$id';
  static String itemDetailPath(int id) => '/settings/items/$id';
  static String itemEditPath(int id) => '/settings/items/$id/edit';

  static String settingsCategoriesPath({String kind = 'expense'}) =>
      '$settingsCategories?kind=$kind';
}

final appRouterProvider = Provider<GoRouter>((ref) {
  return GoRouter(
    initialLocation: AppRoutes.home,
    // 正在设置另一本账时，有的页面做完会回首页或「我的」；那两页属于平时用的账本，
    // 这时只回到这本账的设置。
    redirect: (context, state) {
      if (state.matchedLocation != AppRoutes.home && state.matchedLocation != AppRoutes.settings) {
        return null;
      }
      return ref.read(visitingLedgerProvider)() ? AppRoutes.ledgerSettings : null;
    },
    routes: [
      GoRoute(
        path: AppRoutes.home,
        builder: (context, state) => HomePage(
          tab: HomeTab.fromName(state.uri.queryParameters['tab']),
        ),
      ),
      GoRoute(
        path: AppRoutes.search,
        builder: (context, state) => SearchPage(initialQuery: state.uri.queryParameters['q'] ?? ''),
      ),
      GoRoute(
        path: AppRoutes.stats,
        builder: (context, state) => StatsPage(filter: state.uri.queryParameters),
      ),
      GoRoute(
        path: AppRoutes.pending,
        builder: (context, state) => const AiImportPage.pending(),
      ),
      GoRoute(
        path: AppRoutes.assistant,
        builder: (context, state) =>
            AssistantPage(pickFile: state.uri.queryParameters['import'] == '1'),
      ),
      GoRoute(
        path: AppRoutes.billNew,
        builder: (context, state) {
          final editId = int.tryParse(state.uri.queryParameters['edit'] ?? '');
          final copyId = int.tryParse(state.uri.queryParameters['copy'] ?? '');
          return AddBillPage(editBillId: editId, copyBillId: editId == null ? copyId : null);
        },
      ),
      GoRoute(
        path: AppRoutes.billDetail,
        builder: (context, state) {
          final id = int.tryParse(state.pathParameters['id'] ?? '');
          if (id == null) return const HomePage();
          return BillDetailPage(billId: id);
        },
      ),
      GoRoute(
        path: AppRoutes.billRefund,
        builder: (context, state) {
          final id = int.tryParse(state.pathParameters['id'] ?? '');
          if (id == null) return const HomePage();
          return AddRefundPage(
            billId: id,
            refundId: int.tryParse(state.uri.queryParameters['edit'] ?? ''),
          );
        },
      ),
      GoRoute(
        path: AppRoutes.settings,
        builder: (context, state) => const SettingsPage(),
      ),
      GoRoute(
        path: AppRoutes.settingsTheme,
        builder: (context, state) => const ThemeSettingsPage(),
      ),
      GoRoute(
        path: AppRoutes.settingsAccounts,
        builder: (context, state) => const AccountManagementPage(),
      ),
      GoRoute(
        path: AppRoutes.settingsAccountDetail,
        builder: (context, state) {
          final id = int.tryParse(state.pathParameters['id'] ?? '');
          if (id == null) return const AccountManagementPage();
          return AccountDetailPage(accountId: id);
        },
      ),
      GoRoute(
        path: AppRoutes.settingsTags,
        builder: (context, state) => const TagManagementPage(),
      ),
      GoRoute(
        path: AppRoutes.settingsTagDetail,
        builder: (context, state) {
          final id = int.tryParse(state.pathParameters['id'] ?? '');
          if (id == null) return const TagManagementPage();
          return TagDetailPage(tagId: id);
        },
      ),
      GoRoute(
        path: AppRoutes.settingsRecurring,
        builder: (context, state) => const RecurringManagementPage(),
      ),
      GoRoute(
        path: AppRoutes.settingsReimbursement,
        builder: (context, state) => const ReimbursementPage(),
      ),
      GoRoute(
        path: AppRoutes.settingsBudget,
        builder: (context, state) => const BudgetPage(),
      ),
      GoRoute(
        path: AppRoutes.settingsSavings,
        builder: (context, state) => const SavingsPage(),
      ),
      GoRoute(
        path: AppRoutes.settingsItems,
        builder: (context, state) => const ItemsPage(),
      ),
      GoRoute(
        path: AppRoutes.settingsItemNew,
        builder: (context, state) => const ItemEditPage(),
      ),
      GoRoute(
        path: AppRoutes.settingsItemDetail,
        builder: (context, state) {
          final id = int.tryParse(state.pathParameters['id'] ?? '');
          if (id == null) return const ItemsPage();
          return ItemDetailPage(itemId: id);
        },
      ),
      GoRoute(
        path: AppRoutes.settingsItemEdit,
        builder: (context, state) {
          final id = int.tryParse(state.pathParameters['id'] ?? '');
          if (id == null) return const ItemsPage();
          return ItemEditPage(editItemId: id);
        },
      ),
      GoRoute(
        path: AppRoutes.account,
        builder: (context, state) => const AccountPage(),
      ),
      GoRoute(
        path: AppRoutes.accountSecurity,
        builder: (context, state) => const AccountSecurityPage(),
      ),
      GoRoute(
        path: AppRoutes.settingsAi,
        builder: (context, state) => const AiSettingsPage(),
      ),
      GoRoute(
        path: AppRoutes.settingsAiChannel,
        builder: (context, state) => const AiAdvancedSettingsPage(),
      ),
      GoRoute(
        path: AppRoutes.settingsBackup,
        builder: (context, state) => const BackupSettingsPage(),
      ),
      GoRoute(
        path: AppRoutes.settingsCloudBackup,
        builder: (context, state) => const CloudBackupPage(),
      ),
      GoRoute(
        path: AppRoutes.ledgersMine,
        builder: (context, state) => const MyLedgersPage(),
      ),
      GoRoute(
        path: AppRoutes.ledgerNew,
        builder: (context, state) => const NewLedgerPage(),
      ),
      GoRoute(
        path: AppRoutes.ledgerSettings,
        builder: (context, state) => const LedgerSettingsPage(),
      ),
      GoRoute(
        path: AppRoutes.ledgerSyncMode,
        builder: (context, state) => const SyncModePage(),
      ),
      GoRoute(
        path: AppRoutes.ledgerImport,
        builder: (context, state) => const LedgerImportPage(),
      ),
      GoRoute(
        path: AppRoutes.ledgerMoved,
        builder: (context, state) => const MovedLedgerPage(),
      ),
      GoRoute(
        path: AppRoutes.p2pDevices,
        builder: (context, state) => const DevicesPage(),
      ),
      GoRoute(
        path: AppRoutes.p2pInvite,
        builder: (context, state) => const InvitePage(),
      ),
      GoRoute(
        path: AppRoutes.p2pJoin,
        builder: (context, state) => const JoinPage(),
      ),
      GoRoute(
        path: AppRoutes.p2pConflicts,
        builder: (context, state) => const ConflictsPage(),
      ),
      GoRoute(
        path: AppRoutes.p2pSettings,
        builder: (context, state) => const P2pSettingsPage(),
      ),
      GoRoute(
        path: AppRoutes.p2pDiagnostics,
        builder: (context, state) => const DiagnosticsPage(),
      ),
      GoRoute(
        path: AppRoutes.legacyImport,
        builder: (context, state) => const LegacyImportPage(),
      ),
      GoRoute(
        path: AppRoutes.settingsMigrate,
        builder: (context, state) => const MigrationPage(),
      ),
      GoRoute(
        path: AppRoutes.settingsAbout,
        builder: (context, state) => const AboutPage(),
      ),
      GoRoute(
        path: AppRoutes.settingsUpdate,
        builder: (context, state) => const UpdatePage(),
      ),
      GoRoute(
        path: AppRoutes.settingsNotices,
        builder: (context, state) => const NoticesPage(),
      ),
      GoRoute(
        path: AppRoutes.settingsScreenshotCapture,
        builder: (context, state) => const ScreenshotCaptureSettingsPage(),
      ),
      GoRoute(
        path: AppRoutes.settingsPeriod,
        builder: (context, state) => const PeriodPage(),
      ),
      GoRoute(
        path: AppRoutes.settingsTrash,
        builder: (context, state) => const TrashPage(),
      ),
      GoRoute(
        path: AppRoutes.settingsCategories,
        builder: (context, state) {
          final kind = state.uri.queryParameters['kind'] == 'income'
              ? CategoryKind.income
              : CategoryKind.expense;
          return CategoryManagementPage(initialKind: kind);
        },
      ),
    ],
  );
});
