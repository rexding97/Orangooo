import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/router/app_router.dart';
import '../../core/services/app_info_service.dart';
import '../../core/services/app_news.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/theme/theme_controller.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../core/widgets/themed_svg.dart';
import '../../data/ledgers/ledger_contracts.dart';
import '../../data/ledgers/ledger_providers.dart';
import '../../sync/sync_providers.dart';
import '../ledgers/ledger_entries.dart';
import '../ledgers/ledger_widgets.dart';
import '../period/period_store.dart';
import 'settings_widgets.dart';

/// “我的”页：上半是正在用的这本账的配置入口，下半是所有账本通用的配置。
class SettingsPage extends ConsumerStatefulWidget {
  const SettingsPage({super.key, this.onBack});

  final VoidCallback? onBack;

  @override
  ConsumerState<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends ConsumerState<SettingsPage> {
  void _back() {
    if (context.canPop()) {
      context.pop();
    } else {
      context.go(AppRoutes.home);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final themeState = ref.watch(themeControllerProvider);
    final themeName = themeState.spec.name;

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
                    CandyIconButton(icon: Icons.chevron_left_rounded, tooltip: '返回', onTap: widget.onBack ?? _back),
                    Expanded(
                      child: Center(
                        child: Text(
                          '我的',
                          style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: c.text),
                        ),
                      ),
                    ),
                    const SizedBox(width: 36),
                  ],
                ),
              ),
            ),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(16, 6, 16, 24),
                children: [
                  const _LedgerSection(),
                  const SizedBox(height: 18),
                  const _SectionTitle('通用配置', '所有账本都一样'),
                  SettingsMenuGroup(
                    children: [
                      const _AccountRow(),
                      SettingsMenuRow(
                        key: const ValueKey('settings-p2p'),
                        icon: Icons.devices_rounded,
                        title: '设备直连设置',
                        subtitle: '发现服务、后台同步、连接诊断；只对设备直连的账本生效',
                        onTap: () => context.push(AppRoutes.p2pSettings),
                      ),
                      SettingsMenuRow(
                        key: const ValueKey('settings-screenshot-capture'),
                        icon: Icons.screenshot_monitor_outlined,
                        title: '截屏记账',
                        subtitle: '支付 / 账单页面悬浮截屏，识别后记到正在使用的账本',
                        onTap: () => context.push(AppRoutes.settingsScreenshotCapture),
                      ),
                      SettingsMenuRow(
                        key: const ValueKey('settings-ai-channel'),
                        icon: Icons.auto_awesome_outlined,
                        title: 'AI 渠道',
                        subtitle: '用服务器的 AI 还是自己的 AI、测试识别',
                        onTap: () => context.push(AppRoutes.settingsAiChannel),
                      ),
                      SettingsMenuRow(
                        icon: Icons.palette_outlined,
                        title: '主题与外观',
                        subtitle: '当前：$themeName · 6 套主题可切换',
                        onTap: () => context.push(AppRoutes.settingsTheme),
                      ),
                      // 私人记录，只在这台手机上，所以放在通用配置里，不跟着账本走。
                      SettingsMenuRow(
                        key: const ValueKey('settings-period'),
                        icon: Icons.water_drop_outlined,
                        title: '生理期',
                        subtitle: periodBrief(ref.watch(periodStoreProvider), ref.watch(periodTodayProvider)()),
                        onTap: () => context.push(AppRoutes.settingsPeriod),
                      ),
                      SettingsMenuRow(
                        key: const ValueKey('settings-import-legacy'),
                        icon: Icons.drive_file_move_outline,
                        title: '从旧版导入',
                        subtitle: '同机交接，或从旧格式文件恢复本机副本',
                        onTap: () => context.push(AppRoutes.legacyImport),
                      ),
                      // 平时不显示，手机上装了独立的新版才出现。
                      if (ref.watch(migrationReadyProvider).value ?? false)
                        SettingsMenuRow(
                          key: const ValueKey('settings-migrate'),
                          icon: Icons.move_up_rounded,
                          title: '迁移到新版',
                          subtitle: '新版已经装好，把全部账本和图片一次带过去',
                          onTap: () => context.push(AppRoutes.settingsMigrate),
                        ),
                      SettingsMenuRow(
                        key: const ValueKey('settings-about'),
                        icon: Icons.favorite_outline_rounded,
                        title: '关于橙团记账',
                        subtitle: switch (ref.watch(appNewsProvider).newer) {
                          final r? => '有新版本 v${r.version}，点这里更新',
                          null => '版本更新、公告、隐私说明和使用许可',
                        },
                        onTap: () => context.push(AppRoutes.settingsAbout),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  Center(
                    child: Text(
                      ref.watch(appInfoProvider).value?.versionLabel ?? '',
                      style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w700, color: c.text2),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _AccountRow extends ConsumerWidget {
  const _AccountRow();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final account = ref.watch(serverAccountProvider);
    return ListenableBuilder(
      listenable: account,
      builder: (context, _) {
        final now = account.credentials;
        return SettingsMenuRow(
          key: const ValueKey('settings-account'),
          icon: Icons.account_circle_outlined,
          title: '账号',
          subtitle: now != null
              ? '${now.shownName} · ${shownServer(ref.watch(builtInServerUrlProvider), now.serverUrl)}'
              : account.expired
              ? '登录已过期，点这里重新登录'
              : ref.watch(builtInServerUrlProvider).isEmpty
              ? '没有登录。服务器同步和服务器的 AI 要用，和正在用哪本账无关'
              : '没有登录。服务器同步要用；AI 可以先免费试用',
          onTap: () => context.push(AppRoutes.account),
        );
      },
    );
  }
}

/// 两块小标题：名字加一句说明它管到哪。
class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.title, this.hint);

  final String title;
  final String hint;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.only(left: 4, bottom: 8),
      child: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 8,
        children: [
          Text(
            title,
            style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800, color: c.text),
          ),
          Text(
            hint,
            style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: c.text2),
          ),
        ],
      ),
    );
  }
}

/// 上半页：正在用哪本账，以及这本账的全部配置入口，不用再点进账本里找。
class _LedgerSection extends ConsumerWidget {
  const _LedgerSection();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final manager = ref.watch(ledgerManagerProvider);
    final backend = ref.watch(syncBackendProvider);
    return ListenableBuilder(
      listenable: Listenable.merge([manager, backend]),
      builder: (context, _) {
        final id = manager.current.localId;
        final ledger = manager.ledgers.where((l) => l.localId == id).firstOrNull;
        final mode = ledger?.mode ?? backend.mode;
        final me = backend.identity.displayName;
        final state = ledger == null ? null : ledgerStateLabel(ledger.state);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // 单独成一个读屏节点，不和下面的小标题念在一起。
            Semantics(
              container: true,
              button: true,
              child: Material(
                color: Colors.transparent,
                child: Ink(
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(20),
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [c.pTint, c.pTint2],
                    ),
                    border: Border.all(color: c.pLine),
                  ),
                  child: InkWell(
                    key: const ValueKey('settings-current-ledger'),
                    borderRadius: BorderRadius.circular(20),
                    onTap: () => context.push(AppRoutes.ledgersMine),
                    child: Padding(
                      padding: const EdgeInsets.all(14),
                      child: Row(
                        children: [
                          const ChengtuanLogo(size: 48),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '正在使用',
                                  style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: c.text2),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  ledger?.name ?? '我的账本',
                                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: c.text),
                                ),
                                const SizedBox(height: 3),
                                Text(
                                  [
                                    ledgerModeLabel(mode),
                                    if (mode != LedgerMode.local) syncPhaseLabel(backend.status.phase),
                                    if (me.isNotEmpty) me,
                                    ?state,
                                  ].join(' · '),
                                  style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: c.text2),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            '我的账本',
                            style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: c.pInk),
                          ),
                          Icon(Icons.chevron_right_rounded, size: 18, color: c.pInk),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
            if (ledger != null && ledger.state != LedgerState.joining) ...[
              const SizedBox(height: 18),
              _SectionTitle('账本配置', '只对「${ledger.name}」生效'),
              LedgerEntries(
                more: [
                  // 直连账本加设备是常用的，直接放出来。
                  if (mode == LedgerMode.p2p)
                    const LedgerEntry('mode-devices', Icons.devices_rounded, '设备', route: AppRoutes.p2pDevices),
                  const LedgerEntry(
                    'settings-ledger-more',
                    Icons.more_horiz_rounded,
                    '同步与更多',
                    route: AppRoutes.ledgerSettings,
                  ),
                ],
              ),
            ],
          ],
        );
      },
    );
  }
}
