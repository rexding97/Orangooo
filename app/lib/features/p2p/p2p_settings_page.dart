import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/router/app_router.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../data/ledgers/ledger_providers.dart';
import '../../p2p/p2p_contracts.dart';
import '../about/about_page.dart' show SponsorNote;
import '../ledgers/ledger_widgets.dart';
import '../settings/settings_widgets.dart';

/// 发现服务地址能不能用；可以返回 null，不行返回原因。留空也可以。
String? signalUrlProblem(String raw) {
  final text = raw.trim();
  if (text.isEmpty) return null;
  final uri = Uri.tryParse(text);
  if (uri == null || uri.host.isEmpty || !const {'https', 'http', 'wss', 'ws'}.contains(uri.scheme)) {
    return '地址不对，应该像 https://example.com';
  }
  return null;
}

/// 设备直连设置，对这台手机上所有直连账本生效；其他方式的账本用不到。
class P2pSettingsPage extends ConsumerStatefulWidget {
  const P2pSettingsPage({super.key});

  @override
  ConsumerState<P2pSettingsPage> createState() => _P2pSettingsPageState();
}

class _P2pSettingsPageState extends ConsumerState<P2pSettingsPage> {
  late final TextEditingController _url;
  late final TextEditingController _key;
  bool _saving = false;

  /// 正在用自带的发现服务时不显示它的地址；点了「改用自己搭的」才出现输入框。
  bool _custom = false;
  String? _urlError;

  @override
  void initState() {
    super.initState();
    final settings = ref.read(p2pNodeServiceProvider).settings;
    // 自带的地址和口令都不显示出来。
    _url = TextEditingController(text: settings.builtInSignal ? '' : settings.signalUrl);
    _key = TextEditingController(text: settings.builtInSignal ? '' : settings.signalAccessKey);
  }

  @override
  void dispose() {
    _url.dispose();
    _key.dispose();
    super.dispose();
  }

  Future<void> _update({
    String? signalUrl,
    String? signalAccessKey,
    bool? keepAlive,
    bool? startOnBoot,
    bool? originalsOnWifi,
    String? done,
  }) async {
    if (_saving) return;
    final node = ref.read(p2pNodeServiceProvider);
    setState(() => _saving = true);
    try {
      await node.updateSettings(
        node.settings.copyWith(
          signalUrl: signalUrl,
          signalAccessKey: signalAccessKey,
          keepAlive: keepAlive,
          startOnBoot: startOnBoot,
          originalsOnWifi: originalsOnWifi,
        ),
      );
      if (mounted && done != null) showAppSnack(context, done);
    } catch (e) {
      if (mounted) showAppSnack(context, friendlyError(e, '保存失败，请重试。'));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _saveSignal() async {
    FocusScope.of(context).unfocus();
    final problem = signalUrlProblem(_url.text);
    setState(() => _urlError = problem);
    if (problem != null) return;
    final node = ref.read(p2pNodeServiceProvider);
    if (_url.text.trim().isEmpty && node.settings.signalUrl.isNotEmpty) {
      final ok = await confirmAction(
        context,
        title: '停用发现服务？',
        message: '停用后，两台手机只有连同一个 Wi-Fi 时才能同步。记账不受影响。',
        confirmLabel: '停用',
      );
      if (!ok || !mounted) return;
    }
    await _update(signalUrl: _url.text.trim(), signalAccessKey: _key.text.trim(), done: '已保存');
  }

  Future<void> _useBuiltIn() async {
    final node = ref.read(p2pNodeServiceProvider);
    _url.clear();
    _key.clear();
    setState(() {
      _urlError = null;
      _custom = false;
    });
    await _update(signalUrl: node.builtInSignalUrl, signalAccessKey: '', done: '已换回作者的发现服务');
  }

  Future<void> _disableSignal() async {
    final ok = await confirmAction(
      context,
      title: '停用发现服务？',
      message: '停用后，两台手机只有连同一个 Wi-Fi 时才能同步。记账不受影响。',
      confirmLabel: '停用',
    );
    if (!ok || !mounted) return;
    await _update(signalUrl: '', signalAccessKey: '', done: '已停用发现服务');
  }

  Future<void> _toggleKeepAlive(bool on) async {
    if (!on) {
      final ok = await confirmAction(
        context,
        title: '关闭后台同步？',
        message: '关闭后，直连账本只有打开 App 时才会同步，家人记的账要等你打开 App 才能收到。常驻通知也会消失。',
        confirmLabel: '关闭',
      );
      if (!ok || !mounted) return;
    }
    await _update(keepAlive: on);
    if (!on || !mounted) return;
    // 没有通知权限也能同步，只是看不到状态；打开时顺便请系统问一次。
    final node = ref.read(p2pNodeServiceProvider);
    if (node.settings.keepAlive && !node.notificationAllowed) await _request(node.requestNotification);
  }

  Future<void> _request(Future<void> Function() action) async {
    try {
      await action();
    } catch (e) {
      if (mounted) showAppSnack(context, friendlyError(e, '打不开，请到手机的系统设置里操作。'));
    }
  }

  @override
  Widget build(BuildContext context) {
    final node = ref.watch(p2pNodeServiceProvider);
    return ListenableBuilder(
      listenable: node,
      builder: (context, _) {
        final s = node.settings;
        final builtInShown = s.builtInSignal && !_custom;
        return LedgerPageShell(
          title: '设备直连设置',
          children: [
            const NoticeBox(
              '这里只管「设备直连」的账本，所有直连账本共用一份设置。'
              '服务器同步的账本不受影响：它只在打开 App 时同步，退到后台就停。',
            ),
            const SizedBox(height: 14),
            const SettingsSectionTitle('发现服务'),
            LedgerCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  BodyText(
                    '不在同一个 Wi-Fi 时，靠它帮两台手机找到对方。它不经手账单和图片。'
                    '${node.builtInSignalUrl.isEmpty ? '不填也能用，只是要连同一个 Wi-Fi 才能同步。' : '作者提供了一个，不用填就能用。'}',
                  ),
                  if (builtInShown) ...[
                    const SizedBox(height: 10),
                    if (!node.running)
                      const NoticeBox('手机里还没有设备直连的账本，所以现在没有连接。建了直连账本后会自动连上。')
                    else if (node.signalConnected)
                      const NoticeBox('已连上作者的发现服务', tone: NoticeTone.success)
                    else
                      NoticeBox(P2pErrorCode.signalUnavailable.text, tone: NoticeTone.warning),
                    const SizedBox(height: 10),
                    const SponsorNote(
                      '这个发现服务由作者自费提供，主要供试用，不保证一直可用。有需要请自己部署，或者联系作者。',
                      buttonKey: ValueKey('signal-donate'),
                      contactKey: ValueKey('signal-contact'),
                    ),
                    const SizedBox(height: 8),
                    PageButton(
                      key: const ValueKey('signal-custom'),
                      label: '改用自己搭的',
                      onTap: _saving ? null : () => setState(() => _custom = true),
                    ),
                    const SizedBox(height: 8),
                    PageButton(
                      key: const ValueKey('signal-disable'),
                      label: '停用发现服务',
                      onTap: _saving ? null : _disableSignal,
                    ),
                  ] else ...[
                    LabeledField(
                      key: const ValueKey('signal-url'),
                      controller: _url,
                      label: '地址',
                      hint: 'https://',
                      keyboardType: TextInputType.url,
                    ),
                    LabeledField(
                      key: const ValueKey('signal-key'),
                      controller: _key,
                      label: '访问口令（没有就留空）',
                      obscure: true,
                    ),
                    const SizedBox(height: 10),
                    if (_urlError != null)
                      NoticeBox(_urlError!, tone: NoticeTone.danger)
                    else if (s.builtInSignal)
                      const NoticeBox('现在还在用作者的发现服务，保存后换成你填的。')
                    else if (s.signalUrl.isEmpty)
                      const NoticeBox('还没填地址，现在只能在同一个 Wi-Fi 下同步。')
                    else if (!node.running)
                      const NoticeBox('手机里还没有设备直连的账本，所以现在没有连接。建了直连账本后会自动连上。')
                    else if (node.signalConnected)
                      const NoticeBox('已连上发现服务', tone: NoticeTone.success)
                    else
                      NoticeBox(P2pErrorCode.signalUnavailable.text, tone: NoticeTone.warning),
                    const SizedBox(height: 10),
                    PageButton(
                      key: const ValueKey('signal-save'),
                      label: _saving ? '正在保存…' : '保存',
                      primary: true,
                      onTap: _saving ? null : _saveSignal,
                    ),
                    if (node.builtInSignalUrl.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      PageButton(
                        key: const ValueKey('signal-use-built-in'),
                        label: '换回作者的发现服务',
                        onTap: _saving ? null : _useBuiltIn,
                      ),
                    ],
                  ],
                ],
              ),
            ),
            const SizedBox(height: 14),
            const SettingsSectionTitle('直连账本的后台同步'),
            LedgerCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _SwitchRow(
                    key: const ValueKey('keep-alive'),
                    title: '在后台保持同步',
                    text: '通知栏会一直有一条通知，只显示同步状态，不显示账单内容。',
                    value: s.keepAlive,
                    onChanged: _saving ? null : _toggleKeepAlive,
                  ),
                  const SizedBox(height: 12),
                  _SwitchRow(
                    key: const ValueKey('start-on-boot'),
                    title: '开机后自动开始',
                    text: s.keepAlive ? '重启手机后不用手动打开 App。' : '要先打开后台同步。',
                    value: s.keepAlive && s.startOnBoot,
                    onChanged: _saving || !s.keepAlive ? null : (v) => _update(startOnBoot: v),
                  ),
                  if (s.keepAlive) ...[
                    const SizedBox(height: 12),
                    if (node.notificationAllowed)
                      const NoticeBox('已允许通知', tone: NoticeTone.success)
                    else ...[
                      const NoticeBox('还没有允许通知，看不到同步状态。', tone: NoticeTone.warning),
                      const SizedBox(height: 8),
                      PageButton(
                        key: const ValueKey('allow-notification'),
                        label: '允许通知',
                        onTap: () => _request(node.requestNotification),
                      ),
                    ],
                    const SizedBox(height: 8),
                    if (node.batteryUnrestricted)
                      const NoticeBox('已关闭电池优化', tone: NoticeTone.success)
                    else ...[
                      const NoticeBox('电池优化还开着。手机放着不动时，系统会停掉同步。', tone: NoticeTone.warning),
                      const SizedBox(height: 8),
                      PageButton(
                        key: const ValueKey('battery-settings'),
                        label: '去关闭电池优化',
                        onTap: () => _request(node.openBatterySettings),
                      ),
                    ],
                    const SizedBox(height: 10),
                    const BodyText(
                      '小米、华为、OPPO、vivo 等手机还要到系统设置里允许橙团记账「自启动」。'
                      '都设好了也可能被系统关掉，重新打开 App 就会马上同步。',
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 14),
            const SettingsSectionTitle('直连账本的图片'),
            LedgerCard(
              child: _SwitchRow(
                key: const ValueKey('originals-wifi'),
                title: '连 Wi-Fi 时自动传原图',
                text: s.originalsOnWifi ? '每台手机都有原图，丢了一台也不怕。用流量时，点开图片才传。' : '点开图片才传原图。拍照的那台手机丢了，没传过的原图就找不回来。',
                value: s.originalsOnWifi,
                onChanged: _saving ? null : (v) => _update(originalsOnWifi: v),
              ),
            ),
            const SizedBox(height: 14),
            SettingsMenuGroup(
              children: [
                SettingsMenuRow(
                  key: const ValueKey('go-diagnostics'),
                  icon: Icons.network_check_rounded,
                  title: '连接诊断',
                  subtitle: '同步不了时，看看最近几次连接的结果',
                  onTap: () => context.push(AppRoutes.p2pDiagnostics),
                ),
              ],
            ),
          ],
        );
      },
    );
  }
}

class _SwitchRow extends StatelessWidget {
  const _SwitchRow({super.key, required this.title, required this.text, required this.value, required this.onChanged});

  final String title;
  final String text;
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) => Opacity(
    opacity: onChanged == null ? 0.55 : 1,
    child: Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [CardTitle(title), const SizedBox(height: 3), BodyText(text)],
          ),
        ),
        const SizedBox(width: 12),
        CandySwitch(value: value, label: title, onChanged: onChanged),
      ],
    ),
  );
}
