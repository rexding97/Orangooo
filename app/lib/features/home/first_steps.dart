import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../ai/ai_channel.dart';
import '../../ai/ai_server.dart';
import '../../ai/ai_trial.dart';
import '../../core/router/app_router.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../data/ledgers/ledger_contracts.dart';
import '../../data/ledgers/ledger_providers.dart';
import '../../data/providers.dart';
import '../ledgers/ledger_widgets.dart';

/// 这本账记过账单没有；还没查出来时当作记过，免得老用户打开 App 闪一下引导。
final hasBillsProvider = StreamProvider<bool>(
  (ref) => ref.watch(billRepositoryProvider).watchHasBills(),
);

final _ledgerModeProvider = Provider<LedgerMode>((ref) {
  final LedgerManager manager;
  try {
    manager = ref.watch(ledgerManagerProvider);
  } catch (_) {
    // 没有接入多账本的测试。
    return LedgerMode.local;
  }
  void refresh() => ref.invalidateSelf();
  manager.addListener(refresh);
  ref.onDispose(() => manager.removeListener(refresh));
  final id = manager.active.localId;
  return manager.ledgers.where((l) => l.localId == id).firstOrNull?.mode ?? LedgerMode.local;
});

/// 一笔都没记过的账本，首页放三件能做的事：截图记账、和家人共用、问助手。
class FirstSteps extends ConsumerWidget {
  const FirstSteps({super.key, required this.onPick, required this.onManual});

  final VoidCallback onPick;
  final VoidCallback onManual;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final server = ref.watch(aiServerProvider);
    final trial = !ref.watch(aiChannelSettingsProvider).isCustom && server.onTrial;
    // 同意过试用才去查次数，免得没同意时把空结果缓存住。
    final trialLimit = trial && !server.needsConsent ? ref.watch(aiTrialStatusProvider).value?.limit : null;
    final mode = ref.watch(_ledgerModeProvider);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 24),
      child: Column(
        children: [
          _Step(
            icon: Icons.photo_library_rounded,
            title: '用付款截图记第一笔',
            text: '选一张支付或订单截图，自动填好金额、分类和备注，你确认后才存。'
                '在相册里点「分享」，选橙团记账也可以。'
                '${trial ? '\n不用注册，可以免费体验 AI${trialLimit == null ? '' : ' $trialLimit 次'}。' : ''}',
            children: [
              PageButton(
                key: const ValueKey('first-pick'),
                label: '选截图记账',
                icon: Icons.photo_library_rounded,
                primary: true,
                onTap: onPick,
              ),
              PageButton(key: const ValueKey('first-manual'), label: '手动记一笔', onTap: onManual),
            ],
          ),
          const SizedBox(height: 10),
          _Step(
            icon: Icons.devices_rounded,
            title: '和家人记同一本账',
            text: mode == LedgerMode.local
                ? '两部手机可以扫码直接连，不用账号；也可以通过服务器同步。'
                : '把家人加进来，两边记的账会自动合到一起。',
            children: switch (mode) {
              LedgerMode.local => [
                PageButton(
                  key: const ValueKey('first-share'),
                  label: '共用这本账',
                  onTap: () => context.push(AppRoutes.ledgerSyncMode),
                ),
                PageButton(
                  key: const ValueKey('first-join'),
                  label: '扫码加入家人的账本',
                  onTap: () => context.push(AppRoutes.p2pJoin),
                ),
              ],
              LedgerMode.p2p => [
                PageButton(
                  key: const ValueKey('first-invite'),
                  label: '添加家人的手机',
                  onTap: () => context.push(AppRoutes.p2pInvite),
                ),
              ],
              LedgerMode.server => [
                PageButton(
                  key: const ValueKey('first-invite'),
                  label: '邀请家人',
                  onTap: () => context.push(AppRoutes.ledgerSyncMode),
                ),
              ],
            },
          ),
          const SizedBox(height: 10),
          _Step(
            icon: Icons.auto_awesome_rounded,
            title: '有事直接跟助手说',
            text: '「中午吃面 25 微信」「每月 1 号记房租 3000」「餐饮预算设成 2000」，说一句就行。',
            children: [
              PageButton(
                key: const ValueKey('first-assistant'),
                label: '打开助手',
                onTap: () => context.push(AppRoutes.assistant),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _Step extends StatelessWidget {
  const _Step({required this.icon, required this.title, required this.text, required this.children});

  final IconData icon;
  final String title;
  final String text;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return LedgerCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 19, color: c.pInk),
              const SizedBox(width: 7),
              Expanded(child: CardTitle(title)),
            ],
          ),
          const SizedBox(height: 5),
          BodyText(text),
          for (final child in children) ...[const SizedBox(height: 9), child],
        ],
      ),
    );
  }
}
