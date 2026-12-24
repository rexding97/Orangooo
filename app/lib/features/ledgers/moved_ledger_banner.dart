import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/router/app_router.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../data/ledgers/ledger_contracts.dart';
import '../../data/ledgers/ledger_providers.dart';
import '../../p2p/p2p_contracts.dart';
import 'ledger_widgets.dart';

/// 当前直连账本被别人转到了服务器，还没接着做完；没有时为 null。
final movedNoticeProvider = Provider<LedgerMoved?>((ref) {
  final service = ref.watch(p2pLedgerServiceProvider);
  if (service == null) return null;
  void refresh() => ref.invalidateSelf();
  service.addListener(refresh);
  ref.onDispose(() => service.removeListener(refresh));
  final moved = service.moved;
  if (moved == null) return null;
  final manager = ref.watch(ledgerManagerProvider);
  manager.addListener(refresh);
  ref.onDispose(() => manager.removeListener(refresh));
  final activeId = manager.active.localId;
  final archived = manager.ledgers.any(
    (l) => l.localId == activeId && l.state == LedgerState.archived,
  );
  return archived ? null : moved;
});

/// 首页、同步方式、设备页顶上的提示；没有要处理的就不占地方。
class MovedLedgerBanner extends ConsumerWidget {
  const MovedLedgerBanner({super.key, this.padding = EdgeInsets.zero});

  final EdgeInsets padding;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final moved = ref.watch(movedNoticeProvider);
    if (moved == null) return const SizedBox.shrink();
    final c = context.colors;
    return Padding(
      padding: padding,
      child: LedgerCard(
        key: const ValueKey('moved-banner'),
        highlight: true,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.dns_outlined, size: 20, color: c.warningInk),
                const SizedBox(width: 8),
                const Expanded(child: CardTitle('这本账已转到服务器')),
              ],
            ),
            const SizedBox(height: 6),
            BodyText(
              '是「${deviceName(moved.byDeviceName)}」转的。以后要用服务器账号继续；'
              '不处理的话，这本账不会再和对方同步。',
            ),
            const SizedBox(height: 10),
            PageButton(
              key: const ValueKey('moved-start'),
              label: '去接着用',
              primary: true,
              onTap: () => context.push(AppRoutes.ledgerMoved),
            ),
          ],
        ),
      ),
    );
  }
}
