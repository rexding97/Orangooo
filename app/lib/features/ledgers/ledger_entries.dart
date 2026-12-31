import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/router/app_router.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../data/ledgers/ledger_contracts.dart';
import '../../data/ledgers/ledger_providers.dart';
import '../../p2p/p2p_contracts.dart';
import '../settings/settings_widgets.dart';
import 'invite_code_dialog.dart';
import 'ledger_widgets.dart';

/// 宫格里的一个入口。
class LedgerEntry {
  const LedgerEntry(this.key, this.icon, this.label, {this.route, this.onTap});

  final String key;
  final IconData icon;
  final String label;
  final String? route;
  final VoidCallback? onTap;
}

/// 一本账的配置宫格：分类、账户、标签、预算这些。
///
/// 管的是界面正在显示的那本账。「我的」页直接放一份，账本设置页也用这一份，
/// 所以两边的入口永远一样。
class LedgerEntries extends StatelessWidget {
  const LedgerEntries({super.key, this.more = const []});

  /// 排在宫格最后的额外入口。
  final List<LedgerEntry> more;

  @override
  Widget build(BuildContext context) => LedgerEntryGrid(
    entries: [
      LedgerEntry('settings-categories', Icons.category_outlined, '分类', route: AppRoutes.settingsCategoriesPath()),
      const LedgerEntry('settings-accounts', Icons.account_balance_wallet_outlined, '资产账户',
          route: AppRoutes.settingsAccounts),
      const LedgerEntry('settings-tags', Icons.sell_outlined, '标签', route: AppRoutes.settingsTags),
      const LedgerEntry('settings-budget', Icons.pie_chart_outline_rounded, '预算', route: AppRoutes.settingsBudget),
      const LedgerEntry('settings-recurring', Icons.event_repeat_rounded, '周期记账',
          route: AppRoutes.settingsRecurring),
      const LedgerEntry('settings-reimbursement', Icons.receipt_long_outlined, '报销',
          route: AppRoutes.settingsReimbursement),
      const LedgerEntry('settings-savings', Icons.savings_outlined, '存钱计划', route: AppRoutes.settingsSavings),
      const LedgerEntry('settings-items', Icons.inventory_2_outlined, '物品', route: AppRoutes.settingsItems),
      const LedgerEntry('settings-ai', Icons.auto_awesome_outlined, 'AI 习惯', route: AppRoutes.settingsAi),
      const LedgerEntry('settings-import-file', Icons.upload_file_outlined, '导入账单',
          route: '${AppRoutes.assistant}?import=1'),
      const LedgerEntry('settings-backup', Icons.backup_outlined, '备份恢复', route: AppRoutes.settingsBackup),
      const LedgerEntry('settings-trash', Icons.delete_sweep_outlined, '回收站', route: AppRoutes.settingsTrash),
      ...more,
    ],
  );
}

/// 同步方式、邀请家人、设备、冲突记录这几行。只放在账本设置页里。
class LedgerSyncRows extends ConsumerStatefulWidget {
  const LedgerSyncRows({super.key, required this.ledger});

  final LocalLedger ledger;

  @override
  ConsumerState<LedgerSyncRows> createState() => _LedgerSyncRowsState();
}

class _LedgerSyncRowsState extends ConsumerState<LedgerSyncRows> {
  bool _busy = false;

  Future<void> _invite() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await showInviteCode(context, ref);
    } catch (e) {
      if (mounted) showAppSnack(context, friendlyError(e, '没能生成邀请码，请重试。'));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  SettingsMenuRow _row(String key, IconData icon, String title, String subtitle, VoidCallback onTap) =>
      SettingsMenuRow(
        key: ValueKey(key),
        icon: icon,
        title: title,
        subtitle: subtitle,
        onTap: _busy ? null : onTap,
      );

  @override
  Widget build(BuildContext context) {
    final ledger = widget.ledger;
    final backend = ref.watch(syncBackendProvider);
    final p2p = ref.watch(p2pLedgerServiceProvider);
    final conflicts = ref.watch(conflictSourceProvider);
    return ListenableBuilder(
      listenable: Listenable.merge([backend, conflicts]),
      builder: (context, _) {
        final fresh = conflicts.conflicts.where((e) => e.state == ConflictState.fresh).length;
        return SettingsMenuGroup(
          children: [
            _row(
              'settings-sync-mode',
              Icons.sync_rounded,
              '同步方式',
              '${ledgerModeLabel(ledger.mode)}'
                  '${ledger.mode == LedgerMode.local ? ' · 可以改成服务器同步或设备直连' : ' · ${syncPhaseLabel(backend.status.phase)}'}',
              () => context.push(AppRoutes.ledgerSyncMode),
            ),
            if (ledger.mode == LedgerMode.server && ledger.writable)
              _row('ledger-share-button', Icons.group_add_outlined, '邀请家人', '生成邀请码，对方登录自己的账号后输入', _invite),
            if (p2p != null)
              _row(
                'mode-devices',
                Icons.devices_rounded,
                '设备',
                '共 ${p2p.devices.length} 台 · 添加、移除、上次同步时间',
                () => context.push(AppRoutes.p2pDevices),
              ),
            // 服务器账本只有换新版后第一次核对时才会有，平时不占地方。
            if (p2p != null || conflicts.conflicts.isNotEmpty)
              _row(
                'mode-conflicts',
                Icons.compare_arrows_rounded,
                '冲突记录',
                fresh > 0 ? '有 $fresh 条新的，可以找回被盖掉的内容' : '两人同时改同一条时，被盖掉的内容在这里',
                () => context.push(AppRoutes.p2pConflicts),
              ),
          ],
        );
      },
    );
  }
}

/// 图标宫格：平时一行 4 个，屏幕窄或字调大了就自动少放几个，字不会挤出去。
class LedgerEntryGrid extends StatelessWidget {
  const LedgerEntryGrid({super.key, required this.entries});

  final List<LedgerEntry> entries;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final scale = MediaQuery.textScalerOf(context).scale(1).clamp(1.0, 3.0);
    return Container(
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: c.border),
        boxShadow: c.shadow1,
      ),
      clipBehavior: Clip.antiAlias,
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
      child: LayoutBuilder(
        builder: (context, box) {
          final columns = (box.maxWidth / (68 * scale)).floor().clamp(2, 4);
          final width = box.maxWidth / columns;
          return Wrap(
            children: [
              for (final e in entries) SizedBox(width: width, child: _Tile(e)),
            ],
          );
        },
      ),
    );
  }
}

class _Tile extends StatelessWidget {
  const _Tile(this.entry);

  final LedgerEntry entry;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final e = entry;
    return Semantics(
      container: true,
      button: true,
      child: InkWell(
        key: ValueKey(e.key),
        borderRadius: BorderRadius.circular(12),
        onTap: e.onTap ?? (e.route == null ? null : () => context.push(e.route!)),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(color: c.surface2, borderRadius: BorderRadius.circular(13)),
                child: Icon(e.icon, size: 21, color: c.text),
              ),
              const SizedBox(height: 6),
              Text(
                e.label,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: c.text, height: 1.2),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
