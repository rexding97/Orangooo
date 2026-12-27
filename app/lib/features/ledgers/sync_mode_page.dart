import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/router/app_router.dart';
import '../../core/theme/app_colors.dart';
import '../../core/utils/format.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../data/ledgers/ledger_contracts.dart';
import '../../data/ledgers/ledger_providers.dart';
import '../../p2p/p2p_contracts.dart';
import '../../sync/convert/convert_contracts.dart';
import '../../sync/sync_backend.dart';
import '../../sync/sync_providers.dart';
import '../settings/settings_widgets.dart';
import 'invite_code_dialog.dart';
import 'ledger_widgets.dart';
import 'moved_ledger_banner.dart';

/// 问过用户再放弃没做完的转化；真的放弃了返回 true。
Future<bool> confirmAbandonConvert(BuildContext context, WidgetRef ref, LocalLedger ledger) async {
  final converter = ref.read(ledgerConverterProvider);
  final ok = await confirmAction(
    context,
    title: '放弃这次转化？',
    message: '「${ledger.name}」上次转化没有做完。放弃后它回到原来的同步方式，账单和图片都不变，可以继续记账。',
    confirmLabel: '放弃转化',
  );
  if (!ok) return false;
  try {
    await converter.abandon(ledger.localId);
  } on ConvertException catch (e) {
    // 可能账本已经恢复，只是还有话要告诉用户（例如服务器上留下了一本）。
    final now = ref.read(ledgerManagerProvider).ledgers.where((l) => l.localId == ledger.localId).firstOrNull;
    if (now?.state == LedgerState.converting) rethrow;
    if (context.mounted) await _tell(context, '已放弃转化', e.message);
    return true;
  }
  if (context.mounted) showAppSnack(context, '已放弃转化，账本恢复原样');
  return true;
}

/// 要让用户看清楚的说明，不会自己消失。
Future<void> _tell(BuildContext context, String title, String message) => showDialog<void>(
  context: context,
  builder: (ctx) {
    final c = ctx.colors;
    return AlertDialog(
      backgroundColor: c.surface,
      scrollable: true,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      title: Text(title, style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text)),
      content: Text(message, style: TextStyle(fontSize: 12.5, color: c.text2, height: 1.55)),
      actions: [
        TextButton(
          key: const ValueKey('tell-ok'),
          onPressed: () => Navigator.of(ctx).pop(),
          child: const Text('知道了', style: TextStyle(fontWeight: FontWeight.w800)),
        ),
      ],
    );
  },
);

enum _Stage { overview, planning, review, running, done, failed }

/// 界面正在显示的这本账的同步方式：现在怎么样，以及换一种。
class SyncModePage extends ConsumerStatefulWidget {
  const SyncModePage({super.key});

  @override
  ConsumerState<SyncModePage> createState() => _SyncModePageState();
}

class _SyncModePageState extends ConsumerState<SyncModePage> {
  _Stage _stage = _Stage.overview;
  LedgerMode? _to;
  ConvertPlan? _plan;
  ConvertProgress? _progress;
  String _error = '';
  bool _acceptMissing = false;

  /// 上次转化时发现坏了、又没取到完好原图的张数；估算查不出来，重新检查时要带着。
  int _damaged = 0;
  bool _abandoning = false;

  final _ledgerName = TextEditingController();

  @override
  void dispose() {
    _ledgerName.dispose();
    super.dispose();
  }

  LocalLedger? _current(LedgerManager manager) =>
      manager.ledgers.where((l) => l.localId == manager.active.localId).firstOrNull;

  void _back() {
    switch (_stage) {
      case _Stage.running:
        showAppSnack(context, '正在转化，请等它做完');
      case _Stage.planning || _Stage.review || _Stage.failed:
        setState(() => _stage = _Stage.overview);
      case _Stage.overview || _Stage.done:
        leavePage(context);
    }
  }

  Future<void> _inspect(LocalLedger ledger, LedgerMode to) async {
    setState(() {
      if (to != _to) _damaged = 0;
      _stage = _Stage.planning;
      _to = to;
      _plan = null;
      _acceptMissing = false;
      _error = '';
    });
    try {
      final plan = await ref.read(ledgerConverterProvider).plan(ledger.localId, to);
      if (!mounted || _stage != _Stage.planning || _to != to) return;
      if (to == LedgerMode.server && _ledgerName.text.isEmpty) _ledgerName.text = ledger.name;
      setState(() {
        _plan = plan;
        _stage = _Stage.review;
      });
    } catch (e) {
      if (!mounted || _stage != _Stage.planning || _to != to) return;
      setState(() {
        _error = friendlyError(e, '检查账本时出错了，请重试。');
        _stage = _Stage.failed;
      });
    }
  }

  bool get _serverReady =>
      ref.read(serverAccountProvider).signedIn && _ledgerName.text.trim().isNotEmpty;

  bool _canStart(ConvertPlan plan) =>
      !plan.demoData &&
      (plan.unsyncedDevices.isEmpty || _acceptMissing) &&
      (plan.to != LedgerMode.server || _serverReady);

  Future<void> _start(LocalLedger ledger, ConvertPlan plan) async {
    final ok = await confirmAction(
      context,
      title: '转成「${ledgerModeLabel(plan.to)}」？',
      message:
          '开始前会自动做一份完整备份。转化期间这本账不能记账，请不要关闭 App。\n\n'
          '${_whereText(plan)}${plan.to == LedgerMode.local ? '\n\n转完后，这台手机不再和其他人同步。' : ''}',
      confirmLabel: '开始转化',
    );
    if (!ok || !mounted) return;
    setState(() {
      _stage = _Stage.running;
      _progress = null;
    });
    if (plan.from == LedgerMode.local && plan.to == LedgerMode.server) return _upload(ledger);
    final account = ref.read(serverAccountProvider).credentials;
    final target = plan.to != LedgerMode.server || account == null
        ? null
        : ServerTarget(account: account, ledgerName: _ledgerName.text.trim());
    var finished = false;
    void fail(Object e) {
      if (!mounted) return;
      setState(() {
        if (e is ConvertException) _damaged = e.damagedImages;
        _error = friendlyError(e, '转化没有完成，请重试。');
        _stage = _Stage.failed;
      });
    }

    // 不保留订阅、也不在离开页面时取消：取消会把转化停在半路。
    final Stream<ConvertProgress> steps;
    try {
      steps = ref
          .read(ledgerConverterProvider)
          .convert(ledger.localId, plan.to, server: target, acceptMissing: _acceptMissing);
    } catch (e) {
      return fail(e);
    }
    steps.listen(
          (progress) {
            finished = progress.step == ConvertStep.done;
            if (mounted) setState(() => _progress = progress);
          },
          onError: (Object e) => fail(e),
          cancelOnError: true,
          onDone: () {
            if (!finished) return fail(const ConvertException('转化没有完成，请重试。'));
            if (!mounted) return;
            setState(() => _stage = _Stage.done);
          },
        );
  }

  /// 仅本机转服务器：整本合并上传，同步方式随之改变。
  Future<void> _upload(LocalLedger ledger) async {
    try {
      await ref.read(serverLedgersProvider).upload(ledger.localId, name: _ledgerName.text);
      if (mounted) setState(() => _stage = _Stage.done);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = friendlyError(e, '没有上传成功，请检查网络后重试。');
        _stage = _Stage.failed;
      });
    }
  }

  Future<void> _abandon(LocalLedger ledger) async {
    if (_abandoning) return;
    setState(() => _abandoning = true);
    try {
      await confirmAbandonConvert(context, ref, ledger);
    } catch (e) {
      if (mounted) showAppSnack(context, friendlyError(e, '没能放弃这次转化，请重试。'));
    } finally {
      if (mounted) setState(() => _abandoning = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final manager = ref.watch(ledgerManagerProvider);
    final backend = ref.watch(syncBackendProvider);
    final p2p = ref.watch(p2pLedgerServiceProvider);
    final account = ref.watch(serverAccountProvider);
    return PopScope(
      canPop: _stage == _Stage.overview || _stage == _Stage.done,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _back();
      },
      child: ListenableBuilder(
        listenable: Listenable.merge([manager, backend, account, ?p2p]),
        builder: (context, _) {
          final ledger = _current(manager);
          return LedgerPageShell(
            title: switch (_stage) {
              _Stage.overview => '同步方式',
              _ => '转成「${ledgerModeLabel(_to!)}」',
            },
            onBack: _back,
            children: ledger == null
                ? const [StatusBlock(icon: Icons.menu_book_outlined, title: '没有打开的账本')]
                : switch (_stage) {
                    _Stage.overview => _overview(ledger, backend, p2p),
                    _Stage.planning => const [
                      ProgressBlock(title: '正在检查这本账…', text: '看看有多少账单和图片，有没有还没同步完的。'),
                    ],
                    _Stage.review => _review(ledger, _plan!),
                    _Stage.running => _running(),
                    _Stage.done => _done(),
                    _Stage.failed => _failed(ledger),
                  },
          );
        },
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 当前状态
  // ---------------------------------------------------------------------------

  List<Widget> _overview(LocalLedger ledger, SyncBackend backend, P2pLedgerService? p2p) {
    final c = context.colors;
    final mode = backend.mode;
    final status = backend.status;
    final last = status.lastSyncAt;
    final syncing = status.phase == SyncPhase.syncing;
    return [
      const MovedLedgerBanner(padding: EdgeInsets.only(bottom: 12)),
      LedgerCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            CardTitle(ledger.name),
            const SizedBox(height: 6),
            ModeTag(mode),
            const SizedBox(height: 8),
            BodyText(ledgerModeDescription(mode)),
            if (mode != LedgerMode.local) ...[
              const SizedBox(height: 10),
              Row(
                children: [
                  Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      color: syncPhaseColor(c, status.phase),
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 7),
                  Expanded(child: BodyText(syncPhaseLabel(status.phase), strong: true)),
                ],
              ),
              const SizedBox(height: 4),
              BodyText(
                '${last == null ? '还没有同步过' : '上次同步 ${shortDateTime(last)}'}'
                '${status.pendingCount > 0 ? ' · 还有 ${status.pendingCount} 条改动没同步' : ''}',
              ),
              if (status.message?.isNotEmpty ?? false) ...[
                const SizedBox(height: 8),
                NoticeBox(
                  status.message!,
                  tone: switch (status.phase) {
                    SyncPhase.error || SyncPhase.unauthorized => NoticeTone.danger,
                    SyncPhase.directUnavailable || SyncPhase.offline => NoticeTone.warning,
                    _ => NoticeTone.info,
                  },
                ),
              ],
              const SizedBox(height: 10),
              if (mode == LedgerMode.server) ..._accountLines(status.phase),
              PageButton(
                key: const ValueKey('mode-sync-now'),
                label: syncing ? '同步中…' : '立即同步',
                icon: Icons.sync_rounded,
                primary: status.phase != SyncPhase.unauthorized,
                onTap: syncing || status.phase == SyncPhase.unauthorized ? null : () => _syncNow(backend),
              ),
            ],
          ],
        ),
      ),
      const SizedBox(height: 12),
      if (ledger.state == LedgerState.converting) ...[
        StatusBlock(
          icon: Icons.warning_amber_rounded,
          title: '上次转化没有完成',
          text: '账单和图片都还在。现在不能记账，放弃后回到原来的同步方式，再想转可以重新开始。',
          children: [
            PageButton(
              key: const ValueKey('mode-abandon'),
              label: '放弃这次转化',
              onTap: _abandoning ? null : () => _abandon(ledger),
            ),
          ],
        ),
      ] else if (ledger.state == LedgerState.joining) ...[
        const NoticeBox('这本账正在加入，数据传完后才能记账和转化。'),
      ] else if (ledger.state == LedgerState.archived) ...[
        const NoticeBox('这本账只留作查看，不能再转化。'),
      ],
      if (p2p != null) ...[
        const BackupReminder(),
        const SizedBox(height: 10),
        SettingsMenuGroup(
          children: [
            SettingsMenuRow(
              key: const ValueKey('mode-p2p-settings'),
              icon: Icons.tune_rounded,
              title: '设备直连设置',
              subtitle: '发现服务、后台同步、连接诊断；对所有直连账本生效',
              onTap: () => context.push(AppRoutes.p2pSettings),
            ),
          ],
        ),
      ],
      if (ledger.state == LedgerState.ready) ...[
        const SizedBox(height: 14),
        const SettingsSectionTitle('换一种方式'),
        SettingsMenuGroup(
          children: [
            for (final to in LedgerMode.values)
              if (to != mode)
                SettingsMenuRow(
                  key: ValueKey('convert-${to.name}'),
                  icon: ledgerModeIcon(to),
                  title: '转成${ledgerModeLabel(to)}',
                  subtitle: ledgerModeDescription(to),
                  onTap: () => _inspect(ledger, to),
                ),
          ],
        ),
      ],
    ];
  }

  /// 服务器账本什么时候会同步、用的哪个账号；要登录时给个入口。
  List<Widget> _accountLines(SyncPhase phase) {
    final sync = ref.read(syncServiceProvider);
    final now = ref.read(serverAccountProvider).credentials;
    final username = sync.username ?? '';
    final other = now != null &&
        username.isNotEmpty &&
        !now.sameUser(serverUrl: sync.serverUrl, userUuid: sync.userUuid, username: username);
    return [
      BodyText(
        [
          if (username.isNotEmpty) '账号：$username',
          if (sync.serverUrl.isNotEmpty) '服务器：${shownServer(ref.read(builtInServerUrlProvider), sync.serverUrl)}',
          '打开 App 时自动同步：记完账几秒后、回到前台、每 15 分钟。退到后台就停，不需要后台权限。',
        ].join('\n'),
      ),
      const SizedBox(height: 10),
      if (sync.notice case final notice?) ...[
        NoticeBox(notice, tone: NoticeTone.warning),
        const SizedBox(height: 10),
      ],
      if (phase == SyncPhase.unauthorized) ...[
        if (other) ...[
          NoticeBox(
            '这本账是账号「$username」的，手机现在登录的是「${now.username}」。要接着同步，请退出后换成「$username」登录。',
            tone: NoticeTone.warning,
          ),
          const SizedBox(height: 10),
        ],
        PageButton(
          key: const ValueKey('mode-sign-in'),
          label: '去登录账号',
          primary: true,
          onTap: () => context.push(AppRoutes.account),
        ),
        const SizedBox(height: 8),
      ],
    ];
  }

  Future<void> _syncNow(SyncBackend backend) async {
    try {
      await backend.syncNow();
    } catch (e) {
      if (mounted) showAppSnack(context, friendlyError(e, '同步没有完成，请稍后再试。'));
    }
  }

  // ---------------------------------------------------------------------------
  // 转化
  // ---------------------------------------------------------------------------

  String _whereText(ConvertPlan plan) => switch (plan.to) {
    LedgerMode.p2p => '以后账单和图片只存在配对过的手机上，没有云端副本。所有手机都丢了，就只能靠备份找回。',
    LedgerMode.server => '以后账单和图片会以明文保存在你登录的服务器上，能进服务器的人都看得到。',
    LedgerMode.local => '以后账单和图片只在这台手机上，手机丢了就只能靠备份找回。',
  };

  String _othersText(ConvertPlan plan) => switch ((plan.from, plan.to)) {
    (LedgerMode.server, LedgerMode.p2p) =>
      '请先让其他人打开 App 同步一次，然后停用旧账本。转完后，他们要扫你手机上的二维码重新加入。'
          '服务器上的旧账本不会自动删除，之后记在那里的账不会过来。',
    (LedgerMode.server, LedgerMode.local) => '其他人继续用服务器上的账本，不受影响；你之后记的账他们看不到。',
    (LedgerMode.p2p, LedgerMode.server) => '其他设备会收到通知。他们要登录同一台服务器并加入这本账，再选择自己是哪位成员。',
    (LedgerMode.p2p, LedgerMode.local) => '这台手机会退出设备名单，其他设备之间照常同步。以后想再加入，要重新配对。',
    (LedgerMode.local, LedgerMode.server) =>
      '现在只有你在用，其他人不用做什么。转完后，家人登录自己的账号，输入你给的邀请码就能一起记账。',
    _ => '现在只有你在用，其他人不用做什么。转完后，让家人扫你手机上的二维码加入。',
  };

  List<Widget> _review(LocalLedger ledger, ConvertPlan plan) {
    final needAccept = plan.unsyncedDevices.isNotEmpty || plan.missingOriginals > 0 || _damaged > 0;
    return [
      LedgerCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            CardTitle('检查结果：${plan.recordCount} 条记录，${plan.imageCount} 张图片'),
            const SizedBox(height: 10),
            const BodyText('数据以后放在哪', strong: true),
            const SizedBox(height: 2),
            if (plan.to == LedgerMode.server)
              NoticeBox(_whereText(plan), tone: NoticeTone.danger)
            else
              BodyText(_whereText(plan)),
            const SizedBox(height: 10),
            const BodyText('其他人要做什么', strong: true),
            const SizedBox(height: 2),
            BodyText(_othersText(plan)),
            const SizedBox(height: 10),
            const BodyText('有没有没同步完的', strong: true),
            const SizedBox(height: 2),
            BodyText(
              [
                if (plan.pendingCount > 0) '本机还有 ${plan.pendingCount} 条改动没同步，会先同步完再转。',
                if (plan.missingOriginals > 0) '有 ${plan.missingOriginals} 张图片本机没有原图，会先去取。',
                if (_damaged > 0) '上次转化时发现 $_damaged 张图片的文件坏了，没能取到完好的；再转会重新取一次。',
                if (plan.unsyncedDevices.isNotEmpty)
                  '连不上这些设备，它们可能还有改动没传过来：${plan.unsyncedDevices.map(deviceName).join('、')}。',
                if (plan.pendingCount == 0 && !needAccept) '都同步好了。',
              ].join('\n'),
            ),
          ],
        ),
      ),
      if (plan.demoData) ...[
        const SizedBox(height: 12),
        const NoticeBox('这本账里还有演示数据。请先到这本账的设置里点「清空演示数据」清掉，再来转化。', tone: NoticeTone.danger),
      ],
      if (plan.to == LedgerMode.server) ...[const SizedBox(height: 12), _serverForm()],
      if (needAccept && !plan.demoData) ...[
        const SizedBox(height: 12),
        LedgerCard(
          child: Material(
            type: MaterialType.transparency,
            child: CheckboxListTile(
              key: const ValueKey('convert-accept'),
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              value: _acceptMissing,
              onChanged: (v) => setState(() => _acceptMissing = v ?? false),
              title: BodyText(
                [
                  if (plan.unsyncedDevices.isNotEmpty) '上面这些设备没传过来的改动，不等了。',
                  if (plan.missingOriginals > 0 || _damaged > 0) '取不到的原图也继续，只保留缩略图。',
                ].join(),
                strong: true,
              ),
            ),
          ),
        ),
      ],
      const SizedBox(height: 14),
      PageButton(
        key: const ValueKey('convert-start'),
        label: '开始转化',
        primary: true,
        onTap: _canStart(plan) ? () => _start(ledger, plan) : null,
      ),
      const SizedBox(height: 8),
      PageButton(
        key: const ValueKey('convert-recheck'),
        label: '重新检查',
        icon: Icons.refresh_rounded,
        onTap: () => _inspect(ledger, plan.to),
      ),
    ];
  }

  Widget _serverForm() {
    final account = ref.read(serverAccountProvider).credentials;
    return LedgerCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const CardTitle('传到哪个账号'),
          const SizedBox(height: 8),
          if (account == null) ...[
            const NoticeBox('要先登录你自己服务器上的账号', tone: NoticeTone.warning),
            const SizedBox(height: 8),
            PageButton(
              key: const ValueKey('convert-login'),
              label: '登录或注册账号',
              onTap: () => context.push(AppRoutes.account),
            ),
          ] else ...[
            NoticeBox(
              '${account.shownName}（${account.username}）\n'
              '${shownServer(ref.read(builtInServerUrlProvider), account.serverUrl)}',
            ),
            LabeledField(
              key: const ValueKey('convert-ledger-name'),
              controller: _ledgerName,
              label: '服务器上的账本名称',
              maxLength: 30,
              onChanged: (_) => setState(() {}),
            ),
          ],
        ],
      ),
    );
  }

  List<Widget> _running() => [
    ProgressBlock(
      title: switch (_progress?.step) {
        null when _plan?.from == LedgerMode.local && _to == LedgerMode.server => '正在备份并上传…',
        null => '正在准备…',
        ConvertStep.backup => '正在备份这本账…',
        ConvertStep.syncFirst => '正在做最后一次同步…',
        ConvertStep.fetchOriginals => '正在补齐原图…',
        ConvertStep.prepare => '正在整理数据…',
        ConvertStep.uploadRecords => '正在上传账单…',
        ConvertStep.uploadImages => '正在上传图片…',
        ConvertStep.verify => '正在核对…',
        ConvertStep.switchOver => '正在切换同步方式…',
        ConvertStep.done => '马上就好…',
      },
      done: _progress?.done ?? 0,
      total: _progress?.total ?? 0,
      text: '请不要关闭 App。中途断了也不会丢数据，账本会停在原来的方式。',
    ),
  ];

  List<Widget> _failed(LocalLedger ledger) => [
    StatusBlock(
      icon: Icons.error_outline_rounded,
      color: context.colors.danger,
      title: _plan == null ? '没能完成检查' : '转化没有完成',
      text: '$_error\n账本还是原来的同步方式，数据没有变。',
      children: [
        PageButton(
          key: const ValueKey('convert-retry'),
          label: '重新检查',
          primary: true,
          onTap: () => _inspect(ledger, _to!),
        ),
        PageButton(label: '先不转了', onTap: () => setState(() => _stage = _Stage.overview)),
      ],
    ),
  ];

  List<Widget> _done() => [
    StatusBlock(
      icon: Icons.check_circle_outline_rounded,
      color: context.colors.success,
      title: '已转成${ledgerModeLabel(_to!)}',
      text: switch (_to!) {
        LedgerMode.p2p => '下一步：添加设备，让其他手机扫码加入。',
        LedgerMode.server => '下一步：生成邀请码发给家人，他们登录后输入就能一起记账。',
        LedgerMode.local => '以后请记得定期备份。',
      },
      children: [
        switch (_to!) {
          LedgerMode.p2p => PageButton(
            key: const ValueKey('convert-next'),
            label: '添加设备',
            primary: true,
            onTap: () => context.push(AppRoutes.p2pInvite),
          ),
          LedgerMode.server => PageButton(
            key: const ValueKey('convert-next'),
            label: '邀请家人',
            primary: true,
            onTap: () => showInviteCode(context, ref),
          ),
          LedgerMode.local => PageButton(
            key: const ValueKey('convert-next'),
            label: '去备份',
            primary: true,
            onTap: () => context.push(AppRoutes.settingsBackup),
          ),
        },
        PageButton(label: '完成', onTap: () => setState(() => _stage = _Stage.overview)),
      ],
    ),
  ];
}
