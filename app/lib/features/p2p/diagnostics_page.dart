import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/theme/app_colors.dart';
import '../../core/utils/format.dart';
import '../../data/ledgers/ledger_providers.dart';
import '../../p2p/p2p_contracts.dart';
import '../ledgers/ledger_widgets.dart';
import '../settings/settings_widgets.dart';

/// 连接诊断：只说结果和怎么办，不显示地址和设备编号。
class DiagnosticsPage extends ConsumerWidget {
  const DiagnosticsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final node = ref.watch(p2pNodeServiceProvider);
    final service = ref.watch(p2pLedgerServiceProvider);
    return ListenableBuilder(
      listenable: Listenable.merge([node, ?service]),
      builder: (context, _) {
        final s = node.settings;
        final attempts = [...?service?.attempts]..sort((a, b) => b.at.compareTo(a.at));
        return LedgerPageShell(
          title: '连接诊断',
          children: [
            const SettingsSectionTitle('这台手机'),
            LedgerCard(
              child: Column(
                children: [
                  _CheckRow(
                    ok: node.signalConnected,
                    text: s.signalUrl.isEmpty
                        ? '没填发现服务地址，只能在同一个 Wi-Fi 下同步'
                        : !node.running
                        ? '还没有设备直连的账本，没有连接发现服务'
                        : node.signalConnected
                        ? '已连上发现服务'
                        : '连不上发现服务，同一个 Wi-Fi 下仍可同步',
                  ),
                  _CheckRow(ok: s.keepAlive, text: s.keepAlive ? '后台同步已打开' : '后台同步已关闭，只有打开 App 时才同步'),
                  _CheckRow(ok: node.notificationAllowed, text: node.notificationAllowed ? '已允许通知' : '没有允许通知'),
                  _CheckRow(
                    ok: node.batteryUnrestricted,
                    text: node.batteryUnrestricted ? '已关闭电池优化' : '电池优化还开着，放着不动时可能停止同步',
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            const SettingsSectionTitle('最近的连接'),
            if (service == null)
              const NotP2pBlock()
            else if (attempts.isEmpty)
              const StatusBlock(
                icon: Icons.network_check_rounded,
                title: '还没有连接记录',
                text: '和其他设备同步过以后，结果会显示在这里。',
              )
            else
              for (final attempt in attempts) ...[_AttemptCard(attempt), const SizedBox(height: 8)],
          ],
        );
      },
    );
  }
}

class _CheckRow extends StatelessWidget {
  const _CheckRow({required this.ok, required this.text});

  final bool ok;
  final String text;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            ok ? Icons.check_circle_rounded : Icons.error_outline_rounded,
            size: 17,
            color: ok ? c.success : c.warning,
          ),
          const SizedBox(width: 8),
          Expanded(child: BodyText(text)),
        ],
      ),
    );
  }
}

class _AttemptCard extends StatelessWidget {
  const _AttemptCard(this.attempt);

  final ConnectAttempt attempt;

  @override
  Widget build(BuildContext context) {
    final a = attempt;
    // 没有路径也没有错误码，说明没连上但原因不明，不能当成功。
    final ok = a.path != null && a.error == null;
    final seconds = (a.elapsed.inMilliseconds / 1000).toStringAsFixed(1);
    return LedgerCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          CardTitle(deviceName(a.peerName)),
          const SizedBox(height: 3),
          BodyText('${shortDateTime(a.at)} · ${a.viaLan ? '通过同一个 Wi-Fi' : '通过发现服务'} · 用时 $seconds 秒'),
          const SizedBox(height: 8),
          NoticeBox(
            ok
                ? (a.path == PathKind.host ? '连上了，两台手机在同一个网络' : '连上了，跨网络直接连接')
                : a.error?.text ?? '没有连上，请稍后再试。',
            tone: ok ? NoticeTone.success : NoticeTone.warning,
          ),
        ],
      ),
    );
  }
}
