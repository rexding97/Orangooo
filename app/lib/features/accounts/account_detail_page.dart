import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/router/app_router.dart';
import '../../core/theme/app_colors.dart';
import '../../core/utils/account_kind_ui.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../core/widgets/load_failure.dart';
import '../../data/database/app_database.dart';
import '../../data/providers.dart';
import '../bills/bill_collection_view.dart';

/// 资产账户详情：账户信息 + 概览（支出/收入/结余）+ 该账户的账单列表。
class AccountDetailPage extends ConsumerWidget {
  const AccountDetailPage({super.key, required this.accountId});

  final int accountId;

  void _back(BuildContext context) {
    if (context.canPop()) {
      context.pop();
    } else {
      context.go(AppRoutes.settingsAccounts);
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final accountsAsync = ref.watch(accountsProvider);
    final accounts = accountsAsync.value ?? const <Account>[];
    final members = ref.watch(membersProvider).value ?? const <Member>[];
    Account? account;
    for (final a in accounts) {
      if (a.id == accountId) {
        account = a;
        break;
      }
    }
    if (account == null || accountsAsync.hasError) {
      return Scaffold(
        backgroundColor: c.bg,
        body: SafeArea(
          child: Column(
            children: [
              SizedBox(
                height: 46,
                child: Row(
                  children: [
                    const SizedBox(width: 14),
                    CandyIconButton(
                      icon: Icons.chevron_left_rounded,
                      tooltip: '返回',
                      onTap: () => _back(context),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: Center(
                  child: accountsAsync.hasError
                      ? LoadFailure(
                          message: '账户加载失败',
                          onRetry: () => ref.invalidate(accountsProvider),
                        )
                      : accountsAsync.value == null
                      // 直接打开详情时账户列表还在加载，先别误报「不存在」。
                      ? SizedBox(
                          width: 24,
                          height: 24,
                          child: CircularProgressIndicator(
                            strokeWidth: 2.5,
                            color: c.primary,
                          ),
                        )
                      : Text(
                          '账户不存在或已删除',
                          style: TextStyle(fontSize: 13, color: c.text2),
                        ),
                ),
              ),
            ],
          ),
        ),
      );
    }
    Member? owner;
    for (final m in members) {
      if (m.id == account.memberId) owner = m;
    }
    final subtitleParts = <String>[
      accountKindLabel(account.kind),
      if (account.note.trim().isNotEmpty) account.note.trim(),
      owner == null ? '共用' : owner.name,
      if (account.archived) '已停用',
    ];
    return Scaffold(
      backgroundColor: c.bg,
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: SizedBox(
                height: 46,
                child: Row(
                  children: [
                    CandyIconButton(
                      icon: Icons.chevron_left_rounded,
                      tooltip: '返回',
                      onTap: () => _back(context),
                    ),
                    Expanded(
                      child: Center(
                        child: Text(
                          account.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w800,
                            color: c.text,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 36),
                  ],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
              child: Row(
                children: [
                  AccountKindIcon(account.kind, size: 32, colorSlot: account.colorSlot),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      subtitleParts.join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w600,
                        color: c.text2,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: BillCollectionView(
                accountId: account.id,
                emptyText: '这个账户还没有账单',
              ),
            ),
          ],
        ),
      ),
    );
  }
}
