import 'dart:async';

import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/router/app_router.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../data/ledgers/ledger_contracts.dart';
import '../../data/ledgers/ledger_providers.dart';
import '../../sync/sync_providers.dart';
import '../../sync/sync_service.dart' show HandoffRestoredException;
import '../settings/settings_widgets.dart';
import 'demo_data_action.dart';
import 'ledger_entries.dart';
import 'ledger_widgets.dart';
import 'moved_ledger_banner.dart';
import 'sync_mode_page.dart' show confirmAbandonConvert;

/// 一本账的全部设置：同步、[LedgerEntries] 那一组配置入口，加上并入、改名、删除。
///
/// 设置的是界面正在显示的这本。从「我的账本」点别的账本进来时，整个界面临时换成那一本，
/// 所以里面的每个页面读写的都是它；返回后回到平时用的账本。
class LedgerSettingsPage extends ConsumerStatefulWidget {
  const LedgerSettingsPage({super.key});

  @override
  ConsumerState<LedgerSettingsPage> createState() => _LedgerSettingsPageState();
}

class _LedgerSettingsPageState extends ConsumerState<LedgerSettingsPage> {
  bool _busy = false;

  LedgerManager get _manager => ref.read(ledgerManagerProvider);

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

  void _back() {
    if (_busy) return showAppSnack(context, '正在处理，请稍等');
    if (_manager.active.localId != _manager.current.localId) {
      _manager.closeVisit();
    } else {
      leavePage(context);
    }
  }

  Future<void> _use(LocalLedger ledger) =>
      _run(() => _manager.activate(ledger.localId), failed: '切换失败，请重试。原来的账本没有变化。');

  Future<void> _rename(LocalLedger ledger) async {
    final name = await askName(context, title: '修改账本名称', confirmLabel: '保存', initial: ledger.name);
    if (name == null || name == ledger.name || !mounted) return;
    await _run(() => _manager.rename(ledger.localId, name), failed: '改名失败，请重试。');
  }

  Future<void> _delete(LocalLedger ledger) async {
    final ok = await confirmAction(
      context,
      title: '从本机删除「${ledger.name}」？',
      message: switch (ledger.mode) {
        LedgerMode.local => '这本账只在这台手机上。删除后，账单和图片都找不回来，建议先导出一份备份。',
        LedgerMode.server => '只删除这台手机上的数据，服务器上的账本还在，其他人照常使用。还没同步上去的改动会丢失。',
        LedgerMode.p2p => '删除后，这台手机上的账单和图片都没有了，其他手机上的不受影响。如果其他手机上没有这本账，就再也找不回来。',
      },
      confirmLabel: '删除',
    );
    if (!ok || !mounted) return;
    await _run(() => _deleteLocal(ledger), failed: '删除失败，请重试。');
  }

  Future<void> _deleteLocal(LocalLedger ledger) {
    final manager = _manager;
    // 先回到平时用的账本，这本才能删。
    manager.closeVisit();
    return manager.deleteLocal(ledger.localId);
  }

  Future<void> _resumeHandoff(LocalLedger ledger) async {
    final sync = ref.read(syncServiceProvider);
    int lost;
    try {
      lost = await sync.resumeHandoff();
    } on HandoffRestoredException {
      if (!mounted) return;
      final ok = await confirmAction(
        context,
        title: '服务器上的数据恢复过',
        message: '服务器可能缺少一些后来记的账。继续后，会把这台手机上的账本和服务器从头核对一遍：'
            '两边都有的，较新的一版生效；只在这台手机上的，会补传上去。',
        confirmLabel: '从头核对',
        danger: false,
      );
      if (!ok) return;
      lost = await sync.resumeHandoff(acceptRestored: true);
    }
    await _manager.setState(ledger.localId, LedgerState.ready);
    // 裁决重复预算之类产生的修改，跟着平常的同步送出去。
    unawaited(sync.syncNow());
    if (!mounted) return;
    showAppSnack(
      context,
      lost == 0 ? '已恢复同步' : '已恢复同步。有 $lost 条在别的手机上改得更晚，已用那一版；你的内容在「冲突记录」里，可以换回',
    );
  }

  Future<void> _release(LocalLedger ledger) async {
    final server = ledger.mode == LedgerMode.server;
    final ok = await confirmAction(
      context,
      title: '把「${ledger.name}」改成仅本机？',
      message: '它会变成这台手机上单独的一本，可以继续记账，但不再和${server ? '服务器' : '其他设备'}同步。'
          '还没同步出去的修改只留在这里，没有原图的图片只剩缩略图。\n\n'
          '${server ? '服务器上原来的账本不受影响。以后可以在「我的账本」里重新下载' : '其他设备上的账本不受影响。以后可以再扫码加入'}，那会是另外一本。',
      confirmLabel: '改成仅本机',
    );
    if (!ok || !mounted) return;
    await _run(() async {
      await ref.read(ledgerConverterProvider).releaseHandoff(ledger.localId);
      if (mounted) showAppSnack(context, '已改成仅本机，可以继续记账');
    }, failed: '没能改成仅本机，请重试。');
  }

  Future<void> _removeRemote(LocalLedger ledger) => _run(() async {
    final server = ref.read(serverLedgersProvider);
    final remote = await server.find(ledger.ledgerUuid ?? '');
    if (!mounted) return;
    final leave = remote.memberCount > 1;
    final ok = await confirmAction(
      context,
      title: leave ? '退出「${ledger.name}」？' : '从服务器删除「${ledger.name}」？',
      message:
          '${leave ? '退出后你不能再同步这本账，其他 ${remote.memberCount - 1} 位成员照常使用。以后有邀请码可以再加入。' : '这本账只有你在用，$serverDeleteNote'}'
          '\n\n这台手机上的这份也会一起删掉。想留着，请先导出备份，或在「同步方式」里转成仅本机。',
      confirmLabel: leave ? '退出' : '删除',
    );
    if (!ok) return;
    await server.remove(remote);
    await _deleteLocal(ledger);
  }, failed: '没有成功，请检查网络后重试。');

  @override
  Widget build(BuildContext context) {
    final manager = ref.watch(ledgerManagerProvider);
    return ListenableBuilder(
      listenable: manager,
      builder: (context, _) {
        final id = manager.active.localId;
        final ledger = manager.ledgers.where((l) => l.localId == id).firstOrNull;
        final visiting = id != manager.current.localId;
        return PopScope(
          canPop: !visiting && !_busy,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop) _back();
          },
          child: LedgerPageShell(
            title: visiting ? '账本设置' : '同步与更多',
            onBack: _back,
            children: ledger == null
                ? const [StatusBlock(icon: Icons.menu_book_outlined, title: '没有打开的账本')]
                : [
                    _header(ledger, visiting),
                    ..._state(ledger),
                    if (ledger.state != LedgerState.joining && ledger.state != LedgerState.handoff) ...[
                      const SizedBox(height: 14),
                      const SettingsSectionTitle('同步'),
                      LedgerSyncRows(ledger: ledger),
                      const SizedBox(height: 14),
                      // 正在用的这本，配置宫格就在「我的」页上，这里不再重复一遍。
                      if (visiting) ...[
                        const SettingsSectionTitle('这本账的配置'),
                        const LedgerEntries(),
                        const SizedBox(height: 14),
                      ],
                      ..._data(),
                    ],
                    const SizedBox(height: 14),
                    if (ledger.state != LedgerState.handoff) ..._manage(ledger, visiting),
                  ],
          ),
        );
      },
    );
  }

  Widget _header(LocalLedger ledger, bool visiting) {
    final c = context.colors;
    final state = ledgerStateLabel(ledger.state);
    final usable = ledger.writable || ledger.state == LedgerState.archived || ledger.state == LedgerState.handoff;
    return LedgerCard(
      highlight: !visiting,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          CardTitle(ledger.name),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: [
              ModeTag(ledger.mode),
              if (!visiting) CandyTag('正在使用', background: c.pTint2, foreground: c.pInk),
              if (state != null) CandyTag(state, background: c.warningTint, foreground: c.warningInk),
            ],
          ),
          if (visiting) ...[
            const SizedBox(height: 8),
            const BodyText('下面改的都是这本账。你平时记账用的还是原来那本。'),
            if (usable) ...[
              const SizedBox(height: 10),
              PageButton(
                key: const ValueKey('ledger-use'),
                label: '切换到这本账',
                icon: Icons.swap_horiz_rounded,
                primary: true,
                onTap: _busy ? null : () => _use(ledger),
              ),
            ],
          ],
        ],
      ),
    );
  }

  List<Widget> _state(LocalLedger ledger) => [
    const MovedLedgerBanner(padding: EdgeInsets.only(top: 12)),
    if (ledger.state == LedgerState.handoff) ...[
      const SizedBox(height: 12),
      if (ledger.mode == LedgerMode.server) ...[
        const NoticeBox('本机数据已接管，核对前只读。请登录原账号，再核对账本和同步进度。核对通过后将发送待同步修改并接收增量。'),
        PageButton(label: '账号与登录', onTap: _busy ? null : () => context.push(AppRoutes.account)),
        PageButton(
          label: _busy ? '正在核对…' : '核对并恢复同步',
          primary: true,
          onTap: _busy ? null : () => _run(() => _resumeHandoff(ledger), failed: '核对尚未完成，请保留旧版并重试。'),
        ),
      ] else ...[
        const NoticeBox('账本保留在本机。请让另一台受信设备邀请你以原成员身份加入，配对完成后可继续记账。'),
        PageButton(label: '扫码重新配对', onTap: _busy ? null : () => context.push(AppRoutes.p2pJoin)),
      ],
      PageButton(
        key: const ValueKey('ledger-release'),
        label: '接不回去，改成仅本机',
        onTap: _busy ? null : () => _release(ledger),
      ),
    ] else if (ledger.state == LedgerState.converting) ...[
      const SizedBox(height: 12),
      StatusBlock(
        icon: Icons.warning_amber_rounded,
        title: '上次转化没有完成',
        text: '账单和图片都还在。现在不能记账，放弃后回到原来的同步方式，再想转可以重新开始。',
        children: [
          PageButton(
            key: const ValueKey('ledger-abandon'),
            label: '放弃这次转化',
            onTap: _busy
                ? null
                : () => _run(
                    () => confirmAbandonConvert(context, ref, ledger),
                    failed: '没能放弃这次转化，请重试。',
                  ),
          ),
        ],
      ),
    ] else if (ledger.state == LedgerState.joining) ...[
      const SizedBox(height: 12),
      NoticeBox(
        ledger.mode == LedgerMode.server
            ? '这本账上次没有下载完。请在「我的账本 › 服务器上还没下载的账本」里重新下载。'
            : '这本账还在加入，数据传完后才能使用。',
        tone: NoticeTone.warning,
      ),
    ] else if (ledger.state == LedgerState.archived) ...[
      const SizedBox(height: 12),
      const NoticeBox('这本账只留作查看，不能修改。'),
    ],
  ];

  SettingsMenuRow _row(
    String key,
    IconData icon,
    String title,
    String subtitle, {
    String? route,
    VoidCallback? onTap,
  }) => SettingsMenuRow(
    key: ValueKey(key),
    icon: icon,
    title: title,
    subtitle: subtitle,
    onTap: _busy ? null : (onTap ?? (route == null ? null : () => context.push(route))),
  );

  List<Widget> _data() => [
    const SettingsSectionTitle('整理数据'),
    SettingsMenuGroup(
      children: [
        _row('mode-import', Icons.merge_rounded, '并入另一本账', '把一本账的账单加到另一本里，原来那本保留不动',
            route: AppRoutes.ledgerImport),
        _row('settings-clear-demo', Icons.delete_sweep_outlined, '清空演示数据', '删除演示账单、退款与图片；自己记的账不受影响',
            onTap: () => _run(() => clearDemoData(context, ref), failed: '没能清空演示数据，请重试。')),
        if (kDebugMode)
          _row('settings-seed-demo', Icons.science_outlined, '写入演示数据（仅开发版）', '100 条账单，每条 5 张图',
              onTap: () => _run(() => seedDemo(context, ref), failed: '写入失败')),
      ],
    ),
  ];

  List<Widget> _manage(LocalLedger ledger, bool visiting) => [
    const SettingsSectionTitle('账本管理'),
    SettingsMenuGroup(
      children: [
        // 没传完、没转完的不能改；只能查看的可以，好和新的那本区分开。
        if (ledger.writable || ledger.state == LedgerState.archived)
          _row('ledger-rename', Icons.edit_outlined, '修改名称', ledger.name, onTap: () => _rename(ledger)),
        if (ledger.mode == LedgerMode.server && ledger.writable && visiting)
          _row('ledger-remove-remote', Icons.logout_rounded, '退出或从服务器删除', '和别人共用的是退出，只有自己的是删除',
              onTap: () => _removeRemote(ledger)),
        if (ledger.state != LedgerState.converting)
          _row(
            'ledger-delete',
            Icons.delete_outline_rounded,
            '从本机删除',
            visiting ? '只删这台手机上的这份' : '正在使用，要先切换到别的账本才能删除',
            onTap: visiting
                ? () => _delete(ledger)
                : () => showAppSnack(context, '这本账正在使用，请先到「我的账本」切换到别的账本'),
          ),
      ],
    ),
  ];
}
