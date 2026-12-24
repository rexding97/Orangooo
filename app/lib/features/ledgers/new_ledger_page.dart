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
import '../../sync/server_account.dart';
import '../../sync/sync_providers.dart';
import '../settings/settings_widgets.dart';
import 'ledger_widgets.dart';

/// 新建账本：先选同步方式，看看条件够不够，再起名字。
class NewLedgerPage extends ConsumerStatefulWidget {
  const NewLedgerPage({super.key});

  @override
  ConsumerState<NewLedgerPage> createState() => _NewLedgerPageState();
}

class _NewLedgerPageState extends ConsumerState<NewLedgerPage> {
  final _name = TextEditingController();
  LedgerMode _mode = LedgerMode.local;
  bool _busy = false;

  /// 服务器连不连得上；null 是还没查或正在查。
  bool? _reachable;
  String? _serverProblem;
  ServerCredentials? _checked;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _pick(LedgerMode mode) {
    if (_busy) return;
    setState(() => _mode = mode);
    if (mode == LedgerMode.server) _checkServer();
  }

  Future<void> _checkServer() async {
    final account = ref.read(serverAccountProvider);
    final remote = account.remote;
    if (remote == null) return;
    setState(() {
      _checked = remote.credentials;
      _reachable = null;
      _serverProblem = null;
    });
    String? problem;
    try {
      await remote.list();
    } catch (e) {
      problem = friendlyError(e, '连不上服务器，请检查网络。');
    }
    if (!mounted || _checked != remote.credentials) return;
    setState(() {
      _reachable = problem == null;
      _serverProblem = problem;
    });
  }

  Future<void> _signIn() async {
    await context.push(AppRoutes.account);
    if (mounted) await _checkServer();
  }

  bool _ready(ServerAccount account) =>
      _name.text.trim().isNotEmpty &&
      (_mode != LedgerMode.server || (account.signedIn && _reachable == true));

  Future<void> _create() async {
    if (_busy) return;
    FocusScope.of(context).unfocus();
    setState(() => _busy = true);
    final manager = ref.read(ledgerManagerProvider);
    final openNext = ref.read(openAfterSwitchProvider);
    final name = _name.text.trim();
    try {
      final ledger = _mode == LedgerMode.server
          ? await ref.read(serverLedgersProvider).create(name, activate: false)
          : await manager.create(name: name, mode: _mode);
      // 一个人用不需要下一步；要和别人一起用的，直接带到能加人的地方。
      openNext(switch (_mode) {
        LedgerMode.local => null,
        LedgerMode.server => AppRoutes.ledgerSettings,
        LedgerMode.p2p => AppRoutes.p2pDevices,
      });
      await manager.activate(ledger.localId);
    } catch (e) {
      if (mounted) showAppSnack(context, friendlyError(e, '新建失败，请重试。现有账本没有变化。'));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final account = ref.watch(serverAccountProvider);
    final node = ref.watch(p2pNodeServiceProvider);
    return PopScope(
      canPop: !_busy,
      child: ListenableBuilder(
        listenable: Listenable.merge([account, node]),
        builder: (context, _) => LedgerPageShell(
          title: '新建账本',
          onBack: _busy ? () => showAppSnack(context, '正在新建，请稍等') : null,
          children: [
            const SettingsSectionTitle('这本账怎么保存和同步'),
            for (final mode in LedgerMode.values) ...[_option(mode), const SizedBox(height: 10)],
            const SizedBox(height: 4),
            SettingsSectionTitle(_mode == LedgerMode.p2p ? '需要什么（都可以以后再弄）' : '需要什么'),
            LedgerCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: switch (_mode) {
                  LedgerMode.local => _localNeeds(),
                  LedgerMode.server => _serverNeeds(account),
                  LedgerMode.p2p => _p2pNeeds(node),
                },
              ),
            ),
            const SizedBox(height: 14),
            const SettingsSectionTitle('名称'),
            LabeledField(
              key: const ValueKey('new-ledger-name'),
              controller: _name,
              label: '账本名称',
              hint: '例如：宝宝账本 / 旅行账本',
              maxLength: 30,
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: 14),
            PageButton(
              key: const ValueKey('new-ledger-create'),
              label: _busy ? '正在新建…' : '新建并切换过去',
              primary: true,
              onTap: _busy || !_ready(account) ? null : _create,
            ),
            const SizedBox(height: 8),
            const BodyText('现有账本都不受影响。选错了也没关系，以后可以在这本账的设置里换一种方式。'),
          ],
        ),
      ),
    );
  }

  Widget _option(LedgerMode mode) {
    final c = context.colors;
    final selected = mode == _mode;
    return Semantics(
      inMutuallyExclusiveGroup: true,
      checked: selected,
      child: GestureDetector(
        key: ValueKey('new-ledger-${mode.name}'),
        behavior: HitTestBehavior.opaque,
        onTap: () => _pick(mode),
        child: LedgerCard(
          highlight: selected,
          child: Row(
            children: [
              Icon(ledgerModeIcon(mode), size: 22, color: c.pInk),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    CardTitle(ledgerModeLabel(mode)),
                    const SizedBox(height: 3),
                    BodyText(ledgerModeDescription(mode)),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Icon(
                selected ? Icons.radio_button_checked_rounded : Icons.radio_button_off_rounded,
                size: 20,
                color: selected ? c.primary : c.text2,
              ),
            ],
          ),
        ),
      ),
    );
  }

  List<Widget> _localNeeds() => const [
    NoticeBox('不需要账号，也不用联网', tone: NoticeTone.success),
    SizedBox(height: 8),
    BodyText('手机丢了或坏了，只能靠备份找回，请记得定期导出备份。'),
  ];

  List<Widget> _serverNeeds(ServerAccount account) => [
    if (!account.signedIn) ...[
      const NoticeBox('要先登录你自己服务器上的账号', tone: NoticeTone.warning),
      const SizedBox(height: 8),
      PageButton(
        key: const ValueKey('new-ledger-login'),
        label: '登录或注册账号',
        onTap: _busy ? null : _signIn,
      ),
    ] else ...[
      NoticeBox('已登录「${account.credentials!.shownName}」', tone: NoticeTone.success),
      const SizedBox(height: 8),
      if (_reachable == null)
        const NoticeBox('正在连接服务器…')
      else if (_reachable!)
        const NoticeBox('服务器连得上', tone: NoticeTone.success)
      else ...[
        NoticeBox(_serverProblem!, tone: NoticeTone.danger),
        const SizedBox(height: 8),
        PageButton(
          key: const ValueKey('new-ledger-recheck'),
          label: '重新检查',
          icon: Icons.refresh_rounded,
          onTap: _busy ? null : _checkServer,
        ),
      ],
    ],
    const SizedBox(height: 8),
    const BodyText('账单和图片会以明文保存在你登录的服务器上。打开 App 时同步，退到后台就停。'),
  ];

  List<Widget> _p2pNeeds(P2pNodeService node) {
    final s = node.settings;
    final background = s.keepAlive && node.notificationAllowed && node.batteryUnrestricted;
    return [
      const NoticeBox('不需要账号和服务器', tone: NoticeTone.success),
      const SizedBox(height: 8),
      if (s.signalUrl.isEmpty)
        const NoticeBox('没填发现服务：两台手机连同一个 Wi-Fi 时才能同步。', tone: NoticeTone.warning)
      else
        NoticeBox(
          '${s.builtInSignal ? '用作者的发现服务' : '已填发现服务'}，不在同一个 Wi-Fi 时也会尝试直连',
          tone: NoticeTone.success,
        ),
      const SizedBox(height: 8),
      if (background)
        const NoticeBox('后台同步已设好', tone: NoticeTone.success)
      else
        NoticeBox(
          !s.keepAlive
              ? '后台同步关着：只有打开 App 时才会同步。'
              : [
                  '后台同步可能会被系统停掉：',
                  if (!node.notificationAllowed) '还没有允许通知。',
                  if (!node.batteryUnrestricted) '电池优化还开着。',
                ].join(),
          tone: NoticeTone.warning,
        ),
      if (s.signalUrl.isEmpty || !background) ...[
        const SizedBox(height: 8),
        PageButton(
          key: const ValueKey('new-ledger-p2p-settings'),
          label: '去设置',
          onTap: _busy ? null : () => context.push(AppRoutes.p2pSettings),
        ),
      ],
      const SizedBox(height: 8),
      const BodyText('账单只存在配对过的手机上，没有云端副本。两台手机要同时在线、能直接连上才会同步。'),
    ];
  }
}
