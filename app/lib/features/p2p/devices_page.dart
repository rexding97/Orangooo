import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/router/app_router.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/format.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../data/database/app_database.dart';
import '../../data/ledgers/ledger_providers.dart';
import '../../data/providers.dart';
import '../../p2p/p2p_contracts.dart';
import '../../sync/member_label.dart';
import '../ledgers/ledger_widgets.dart';
import '../ledgers/moved_ledger_banner.dart';

/// 当前直连账本配对过的设备。
class DevicesPage extends ConsumerStatefulWidget {
  const DevicesPage({super.key});

  @override
  ConsumerState<DevicesPage> createState() => _DevicesPageState();
}

class _DevicesPageState extends ConsumerState<DevicesPage> {
  /// 正在处理的设备；同时只做一件事。
  String? _busyId;

  Future<void> _run(String id, Future<void> Function() action, String done, String failed) async {
    if (_busyId != null) return;
    setState(() => _busyId = id);
    try {
      await action();
      if (mounted) showAppSnack(context, done);
    } catch (e) {
      if (mounted) showAppSnack(context, friendlyError(e, failed));
    } finally {
      if (mounted) setState(() => _busyId = null);
    }
  }

  Future<void> _rename(P2pLedgerService service, PeerDevice device) async {
    final name = await askName(
      context,
      title: '给这台手机起个名字',
      confirmLabel: '保存',
      initial: device.name,
      hint: '例如：团子的手机',
      message: '配对过的设备都会看到这个名字。',
    );
    if (name == null || name == device.name || !mounted) return;
    await _run(device.deviceId, () => service.renameThisDevice(name), '已改名', '改名失败，请重试。');
  }

  Future<void> _remove(P2pLedgerService service, PeerDevice device) async {
    final name = deviceName(device.name);
    final ok = await confirmAction(
      context,
      title: '移除「$name」？',
      message:
          '移除后，它不能再和这本账同步，想再加入要重新配对。\n\n'
          '它手机上已经有的账单和图片删不掉，需要的话请在那台手机上自己删除。',
      confirmLabel: '移除',
    );
    if (!ok || !mounted) return;
    await _run(
      device.deviceId,
      () => service.removeDevice(device.deviceId),
      '已移除「$name」',
      '移除失败，请重试。',
    );
  }

  @override
  Widget build(BuildContext context) {
    final service = ref.watch(p2pLedgerServiceProvider);
    if (service == null) {
      return const LedgerPageShell(title: '设备', children: [NotP2pBlock()]);
    }
    final members = ref.watch(membersProvider).value ?? const <Member>[];
    final me = ref.watch(ledgerIdentityProvider).memberUuid;
    return ListenableBuilder(
      listenable: service,
      builder: (context, _) {
        final devices = [...service.devices]..sort((a, b) => a.isSelf == b.isSelf ? 0 : (a.isSelf ? -1 : 1));
        return LedgerPageShell(
          title: '设备',
          children: [
            const MovedLedgerBanner(padding: EdgeInsets.only(bottom: 12)),
            const BackupReminder(),
            const SizedBox(height: 12),
            for (final device in devices) ...[
              _DeviceCard(
                key: ValueKey('device-${device.deviceId}'),
                device: device,
                member: members.where((m) => m.uuid == device.memberUuid).firstOrNull,
                myMemberUuid: me,
                busy: _busyId == device.deviceId,
                onRename: device.isSelf && _busyId == null ? () => _rename(service, device) : null,
                onRemove: !device.isSelf && _busyId == null ? () => _remove(service, device) : null,
              ),
              const SizedBox(height: 10),
            ],
            if (devices.every((d) => d.isSelf)) ...[
              const StatusBlock(
                icon: Icons.devices_rounded,
                title: '还没有其他设备',
                text: '添加后，两台手机会直接互传账单和图片。',
              ),
              const SizedBox(height: 10),
            ],
            PageButton(
              key: const ValueKey('device-add'),
              label: '添加设备',
              icon: Icons.qr_code_2_rounded,
              primary: true,
              onTap: () => context.push(AppRoutes.p2pInvite),
            ),
            const SizedBox(height: 12),
            const BodyText('两台手机要有一段时间同时在线才能同步。对方不在线时照常记账，等对方上线后自动补上。'),
          ],
        );
      },
    );
  }
}

class _DeviceCard extends StatelessWidget {
  const _DeviceCard({
    super.key,
    required this.device,
    required this.member,
    required this.myMemberUuid,
    required this.busy,
    required this.onRename,
    required this.onRemove,
  });

  final PeerDevice device;
  final Member? member;
  final String? myMemberUuid;
  final bool busy;
  final VoidCallback? onRename;
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final last = device.lastSyncAt;
    final online = device.isSelf || device.online;
    return LedgerCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.smartphone_rounded, size: 22, color: c.pInk),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    CardTitle(deviceName(device.name)),
                    const SizedBox(height: 4),
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: [
                        if (device.isSelf)
                          CandyTag('这台手机', background: c.pTint2, foreground: c.pInk)
                        else
                          CandyTag(
                            online ? '在线' : '不在线',
                            background: online ? c.successTint : c.surface2,
                            foreground: online ? c.successInk : c.text2,
                          ),
                        CandyTag('成员：${memberDisplayName(member, myMemberUuid)}'),
                      ],
                    ),
                  ],
                ),
              ),
              if (busy)
                const SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2)),
            ],
          ),
          if (!device.isSelf) ...[
            const SizedBox(height: 8),
            BodyText(last == null ? '还没有同步过' : '上次同步 ${dateTimeLabel(last)}'),
          ],
          if (device.lastError != null) ...[
            const SizedBox(height: 8),
            NoticeBox(device.lastError!.text, tone: NoticeTone.warning),
          ],
          const SizedBox(height: 10),
          if (device.isSelf)
            PageButton(
              key: const ValueKey('device-rename'),
              label: '修改名称',
              icon: Icons.edit_outlined,
              onTap: onRename,
            )
          else
            PageButton(
              key: ValueKey('device-remove-${device.deviceId}'),
              label: '移除',
              icon: Icons.link_off_rounded,
              danger: true,
              onTap: onRemove,
            ),
        ],
      ),
    );
  }
}
