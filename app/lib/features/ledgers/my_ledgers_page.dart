import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/router/app_router.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/format.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../data/ledgers/ledger_contracts.dart';
import '../../data/ledgers/ledger_providers.dart';
import '../../sync/server_account.dart';
import '../../sync/sync_models.dart';
import '../../sync/sync_providers.dart';
import '../settings/settings_widgets.dart';
import 'ledger_widgets.dart';

/// 我的账本：点一本进它的设置，点「切换」才换成用它。下面是账号里还没下载到本机的账本。
class MyLedgersPage extends ConsumerStatefulWidget {
  const MyLedgersPage({super.key});

  @override
  ConsumerState<MyLedgersPage> createState() => _MyLedgersPageState();
}

class _MyLedgersPageState extends ConsumerState<MyLedgersPage> {
  bool _busy = false;
  bool _loadingRemote = false;
  String? _remoteError;

  /// 没登录服务器时为 null，整块不显示。
  List<LedgerSummary>? _remote;

  late final ServerAccount _account;

  @override
  void initState() {
    super.initState();
    _account = ref.read(serverAccountProvider)..addListener(_onAccount);
    WidgetsBinding.instance.addPostFrameCallback((_) => _loadRemote());
  }

  @override
  void dispose() {
    _account.removeListener(_onAccount);
    super.dispose();
  }

  /// 登录、退出后列表跟着变。
  void _onAccount() {
    if (_account.signedIn != _listedSignedIn) unawaited(_loadRemote());
  }

  bool _listedSignedIn = false;

  Future<void> _loadRemote() async {
    if (!mounted) return;
    final remote = _account.remote;
    _listedSignedIn = remote != null;
    if (remote == null) return setState(() => _remote = null);
    try {
      setState(() {
        _loadingRemote = true;
        _remoteError = null;
      });
      final list = await remote.list();
      if (mounted) setState(() => _remote = list);
    } catch (e) {
      if (mounted) setState(() => _remoteError = friendlyError(e, '读不到服务器上的账本，请检查网络。'));
    } finally {
      if (mounted) setState(() => _loadingRemote = false);
    }
  }

  Future<void> _run(Future<void> Function() action, {required String failed}) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } catch (e) {
      if (mounted) showAppSnack(context, friendlyError(e, failed));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 进这本账的设置，不切换。
  Future<void> _configure(LocalLedger ledger) async {
    final manager = ref.read(ledgerManagerProvider);
    if (ledger.localId == manager.current.localId) {
      await context.push(AppRoutes.ledgerSettings);
      return;
    }
    await _run(() => manager.visit(ledger.localId), failed: '没能打开这本账，请重试。');
  }

  Future<void> _use(LocalLedger ledger) => _run(() async {
    await ref.read(ledgerManagerProvider).activate(ledger.localId);
    if (mounted) showAppSnack(context, '已切换到「${ledger.name}」');
  }, failed: '切换失败，请重试。原来的账本没有变化。');

  Future<void> _remoteMenu(LedgerSummary ledger) async {
    final leave = ledger.memberCount > 1;
    final action = await showCandySheet<String>(
      context,
      builder: (ctx) => SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            CardTitle(ledger.name),
            const SizedBox(height: 4),
            const BodyText('这本账在你的账号里，还没下载到这台手机。'),
            const SizedBox(height: 12),
            PageButton(
              key: const ValueKey('remote-download'),
              label: '下载到这台手机',
              icon: Icons.cloud_download_outlined,
              primary: true,
              onTap: () => Navigator.of(ctx).pop('download'),
            ),
            const SizedBox(height: 8),
            PageButton(
              key: const ValueKey('remote-remove'),
              label: leave ? '退出这本账' : '从服务器删除',
              icon: leave ? Icons.logout_rounded : Icons.delete_outline_rounded,
              danger: true,
              onTap: () => Navigator.of(ctx).pop('remove'),
            ),
          ],
        ),
      ),
    );
    if (!mounted) return;
    if (action == 'download') await _download(ledger);
    if (action == 'remove') await _removeRemote(ledger);
  }

  Future<void> _download(LedgerSummary ledger) async {
    LocalLedger? local;
    await _run(() async {
      local = await ref.read(serverLedgersProvider).open(ledger, activate: false);
    }, failed: '下载失败，请检查网络后重试。现有账本没有变化。');
    final done = local;
    if (done == null || !mounted) return;
    final ok = await confirmAction(
      context,
      title: '已下载「${done.name}」',
      message: '现在切换过去吗？以后也可以在「我的账本」里切换。',
      confirmLabel: '切换过去',
      danger: false,
    );
    if (ok && mounted) await _use(done);
  }

  Future<void> _removeRemote(LedgerSummary ledger) async {
    final leave = ledger.memberCount > 1;
    final bills = ledger.billCount;
    final what = bills == null ? '' : (bills == 0 ? '里面没有账单。' : '里面有 $bills 笔账单。');
    final ok = await confirmAction(
      context,
      title: leave ? '退出「${ledger.name}」？' : '从服务器删除「${ledger.name}」？',
      message: leave
          ? '$what退出后你不能再同步这本账，其他 ${ledger.memberCount - 1} 位成员照常使用。以后有邀请码可以再加入。'
          : '$what$serverDeleteNote',
      confirmLabel: leave ? '退出' : '删除',
    );
    if (!ok || !mounted) return;
    await _run(() async {
      await ref.read(serverLedgersProvider).remove(ledger);
      if (mounted) showAppSnack(context, leave ? '已退出「${ledger.name}」' : '已删除「${ledger.name}」');
      await _loadRemote();
    }, failed: '没有成功，请检查网络后重试。');
  }

  Future<void> _joinByCode() async {
    final account = ref.read(serverAccountProvider);
    if (!account.signedIn) {
      final ok = await confirmAction(
        context,
        title: '先登录账号',
        message: '用邀请码加入前，要登录或注册对方那台服务器上的账号。登录不会改动现有账本。',
        confirmLabel: '去登录',
        danger: false,
      );
      if (!ok || !mounted) return;
      await context.push(AppRoutes.account);
      if (!mounted || !account.signedIn) return;
    }
    final code = await askInviteCode(context);
    if (code == null || !mounted) return;
    await _run(() async {
      final ledger = await ref.read(serverLedgersProvider).join(code);
      if (mounted) showAppSnack(context, '已加入「${ledger.name}」并切换过去');
    }, failed: '加入失败，请检查网络后重试。现有账本没有变化。');
  }

  @override
  Widget build(BuildContext context) {
    final manager = ref.watch(ledgerManagerProvider);
    return ListenableBuilder(
      listenable: manager,
      builder: (context, _) {
        final ledgers = manager.ledgers;
        final activeId = ledgers.isEmpty ? null : manager.current.localId;
        // 没下载完就中断的不算本机已有，要能重新下载。
        final known = {
          for (final l in ledgers)
            if (l.mode != LedgerMode.server || l.state != LedgerState.joining) ?l.ledgerUuid,
        };
        final remote = _remote?.where((r) => !known.contains(r.uuid)).toList();
        final page = LedgerPageShell(
          title: '我的账本',
          onBack: _busy ? () => showAppSnack(context, '正在处理，请稍等') : null,
          action: _busy
              ? const SizedBox(
                  key: ValueKey('ledgers-busy'),
                  width: 36,
                  height: 20,
                  child: Center(
                    child: SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2)),
                  ),
                )
              : null,
          children: [
            if (_busy) ...[
              const NoticeBox('正在处理。第一次打开服务器上的账本要下载数据，请不要关闭 App。'),
              const SizedBox(height: 10),
            ],
            const SettingsSectionTitle('这台手机上的账本'),
            const Padding(
              padding: EdgeInsets.only(left: 4, bottom: 8),
              child: BodyText('点一本账进它的设置；要换成用它，点「切换」。'),
            ),
            if (ledgers.isEmpty)
              const StatusBlock(
                icon: Icons.menu_book_outlined,
                title: '还没有账本',
                text: '新建一本，或扫码加入家人的账本。',
              )
            else
              for (final ledger in ledgers) ...[
                _LedgerTile(
                  key: ValueKey('ledger-${ledger.localId}'),
                  ledger: ledger,
                  active: ledger.localId == activeId,
                  onTap: _busy ? null : () => _configure(ledger),
                  onUse: _busy ? null : () => _use(ledger),
                ),
                const SizedBox(height: 10),
              ],
            if (_loadingRemote || _remoteError != null || (remote?.isNotEmpty ?? false)) ...[
              const SizedBox(height: 6),
              const SettingsSectionTitle('服务器上还没下载的账本'),
              if (_loadingRemote)
                const ProgressBlock(title: '正在读取服务器上的账本…')
              else if (_remoteError != null) ...[
                NoticeBox(_remoteError!, tone: NoticeTone.warning),
                const SizedBox(height: 8),
                PageButton(
                  key: const ValueKey('remote-retry'),
                  label: '重试',
                  icon: Icons.refresh_rounded,
                  onTap: _loadRemote,
                ),
              ] else
                SettingsMenuGroup(
                  children: [
                    for (final r in remote!)
                      SettingsMenuRow(
                        key: ValueKey('remote-${r.uuid}'),
                        icon: Icons.cloud_download_outlined,
                        title: r.name,
                        subtitle:
                            '服务器同步 · ${r.memberCount} 位成员'
                            '${r.billCount == null ? '' : ' · ${r.billCount} 笔账单'}',
                        onTap: _busy ? null : () => _remoteMenu(r),
                      ),
                  ],
                ),
              const SizedBox(height: 10),
            ],
            const SizedBox(height: 6),
            const SettingsSectionTitle('添加账本'),
            SettingsMenuGroup(
              children: [
                SettingsMenuRow(
                  key: const ValueKey('ledger-create'),
                  icon: Icons.add_rounded,
                  title: '新建账本',
                  subtitle: '选仅本机、服务器同步或设备直连',
                  onTap: _busy ? null : () => context.push(AppRoutes.ledgerNew),
                ),
                SettingsMenuRow(
                  key: const ValueKey('ledger-join-scan'),
                  icon: Icons.qr_code_scanner_rounded,
                  title: '扫码加入',
                  subtitle: '对方用设备直连时，扫对方手机上的二维码',
                  onTap: _busy ? null : () => context.push(AppRoutes.p2pJoin),
                ),
                SettingsMenuRow(
                  key: const ValueKey('ledger-join-code'),
                  icon: Icons.pin_outlined,
                  title: '输入邀请码加入',
                  subtitle: '对方用服务器同步时，输入对方给的邀请码；要先登录账号',
                  onTap: _busy ? null : _joinByCode,
                ),
              ],
            ),
          ],
        );
        // 做到一半离开的话，做完时会突然跳到另一本账。
        return PopScope(canPop: !_busy, child: page);
      },
    );
  }
}

class _LedgerTile extends StatelessWidget {
  const _LedgerTile({
    super.key,
    required this.ledger,
    required this.active,
    required this.onTap,
    required this.onUse,
  });

  final LocalLedger ledger;
  final bool active;
  final VoidCallback? onTap;
  final VoidCallback? onUse;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final state = ledgerStateLabel(ledger.state);
    final opened = ledger.lastOpenedAt;
    return Semantics(
      selected: active,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: LedgerCard(
          highlight: active,
          child: Row(
            children: [
              Icon(ledgerModeIcon(ledger.mode), size: 22, color: c.pInk),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    CardTitle(ledger.name),
                    const SizedBox(height: 5),
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: [
                        ModeTag(ledger.mode),
                        if (active)
                          CandyTag('正在使用', background: c.pTint2, foreground: c.pInk),
                        if (state != null)
                          CandyTag(state, background: c.warningTint, foreground: c.warningInk),
                      ],
                    ),
                    if (!active && opened != null) ...[
                      const SizedBox(height: 4),
                      Text(
                        '上次打开 ${shortDateTime(opened)}',
                        style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: c.text2),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 8),
              if (!active && (ledger.writable || ledger.state == LedgerState.archived || ledger.state == LedgerState.handoff))
                CandyPillButton(
                  key: ValueKey('ledger-use-${ledger.localId}'),
                  label: '切换',
                  height: 34,
                  onTap: onUse,
                )
              else
                Icon(Icons.chevron_right_rounded, size: 18, color: c.text2),
            ],
          ),
        ),
      ),
    );
  }
}
