import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../core/theme/app_colors.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../data/database/app_database.dart';
import '../../data/ledgers/ledger_providers.dart';
import '../../data/providers.dart';
import '../../p2p/p2p_contracts.dart';
import '../ledgers/ledger_widgets.dart';
import '../settings/settings_widgets.dart';
import 'pairing_view.dart';

/// 添加设备：选对方是谁 → 显示二维码 → 核对校验码并同意 → 传账本。
class InvitePage extends ConsumerStatefulWidget {
  const InvitePage({super.key});

  @override
  ConsumerState<InvitePage> createState() => _InvitePageState();
}

class _InvitePageState extends ConsumerState<InvitePage> {
  InviteAs? _who;
  PairingSession? _session;
  bool _starting = false;
  bool _answering = false;
  String? _error;
  Timer? _ticker;

  @override
  void dispose() {
    _drop();
    super.dispose();
  }

  /// 放下当前这次配对；还没开始传账本的顺便取消，让二维码作废。
  void _drop() {
    _ticker?.cancel();
    _ticker = null;
    final session = _session;
    _session = null;
    if (session == null) return;
    session.removeListener(_changed);
    if (pairingCancelable(session.status.step)) unawaited(session.cancel().catchError((_) {}));
  }

  void _changed() {
    if (_session?.status.step != PairingStep.waitingScan) {
      _ticker?.cancel();
      _ticker = null;
    }
    if (mounted) setState(() {});
  }

  Future<void> _start(InviteAs who) async {
    if (_starting) return;
    _drop();
    setState(() {
      _who = who;
      _starting = true;
      _error = null;
    });
    try {
      final session = await ref.read(p2pLedgerServiceProvider)!.invite(who);
      if (!mounted) {
        unawaited(session.cancel().catchError((_) {}));
        return;
      }
      session.addListener(_changed);
      _session = session;
      // 只为刷新剩余时间。
      _ticker = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
    } catch (e) {
      if (mounted) _error = friendlyError(e, '没能生成二维码，请重试。');
    } finally {
      if (mounted) setState(() => _starting = false);
    }
  }

  Future<void> _answer({required bool approve}) async {
    final session = _session;
    if (session == null || _answering) return;
    setState(() => _answering = true);
    try {
      await (approve ? session.approve() : session.reject());
      if (!approve && mounted) {
        _drop();
        _who = null;
        showAppSnack(context, '已拒绝，对方拿不到任何账单');
      }
    } catch (e) {
      if (mounted) showAppSnack(context, friendlyError(e, '操作没有成功，请重试。'));
    } finally {
      if (mounted) setState(() => _answering = false);
    }
  }

  Future<void> _newMember() async {
    final name = await askName(
      context,
      title: '新成员叫什么',
      confirmLabel: '下一步',
      hint: '例如：妈妈',
      message: '对方加入后，记的账会显示这个名字。',
    );
    if (name != null && mounted) await _start(InviteNewMember(name));
  }

  void _reset() => setState(() {
    _drop();
    _who = null;
    _error = null;
  });

  @override
  Widget build(BuildContext context) {
    final service = ref.watch(p2pLedgerServiceProvider);
    return LedgerPageShell(
      title: '添加设备',
      children: service == null
          ? const [NotP2pBlock()]
          : _starting
          ? const [ProgressBlock(title: '正在生成二维码…')]
          : _error != null
          ? [_failed(_error!)]
          : _session == null
          ? _chooseWho()
          : _pairing(_session!),
    );
  }

  List<Widget> _chooseWho() {
    final members = ref.watch(membersProvider);
    final me = ref.watch(ledgerIdentityProvider).memberUuid;
    final list = members.value ?? const <Member>[];
    return [
      const BodyText('先选对方是谁，这样他记的账才会算在对的人名下。'),
      const SizedBox(height: 12),
      SettingsMenuGroup(
        children: [
          SettingsMenuRow(
            key: const ValueKey('invite-mine'),
            icon: Icons.phonelink_setup_rounded,
            title: '我自己的另一台设备',
            subtitle: '两台手机记的账都算我的',
            onTap: () => _start(const InviteMyDevice()),
          ),
          for (final m in list)
            if (m.uuid != me)
              SettingsMenuRow(
                key: ValueKey('invite-member-${m.uuid}'),
                icon: Icons.person_outline_rounded,
                title: m.name,
                subtitle: '账本里已有的成员',
                onTap: () => _start(InviteMember(m.uuid)),
              ),
          SettingsMenuRow(
            key: const ValueKey('invite-new'),
            icon: Icons.person_add_alt_1_outlined,
            title: '新成员',
            subtitle: '账本里还没有这个人',
            onTap: _newMember,
          ),
        ],
      ),
      if (members.isLoading) ...[const SizedBox(height: 10), const BodyText('正在读取成员…')],
      if (members.hasError) ...[
        const SizedBox(height: 10),
        const NoticeBox('读不到账本里的成员，请返回重试。', tone: NoticeTone.warning),
      ],
    ];
  }

  List<Widget> _pairing(PairingSession session) {
    final status = session.status;
    final name = status.remoteName?.trim().isNotEmpty ?? false ? '「${status.remoteName!.trim()}」' : '对方';
    return switch (status.step) {
      PairingStep.waitingScan => _qr(session),
      PairingStep.connecting => [
        ProgressBlock(title: '正在连接$name…', text: '两台手机都先不要离开这个页面。'),
        const SizedBox(height: 10),
        PageButton(label: '取消', onTap: _reset),
      ],
      PairingStep.confirmCode => [
        LedgerCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              CardTitle('$name想加入这本账'),
              const SizedBox(height: 6),
              const BodyText('请核对两台手机上的数字，完全一样再点同意。同意后，对方会得到这本账的全部账单和图片。'),
              const SizedBox(height: 12),
              PairingCode(status.code ?? ''),
            ],
          ),
        ),
        const SizedBox(height: 12),
        PageButton(
          key: const ValueKey('pairing-approve'),
          label: _answering ? '请稍候…' : '数字一样，同意',
          primary: true,
          onTap: _answering || (status.code ?? '').isEmpty ? null : () => _answer(approve: true),
        ),
        const SizedBox(height: 8),
        PageButton(
          key: const ValueKey('pairing-reject'),
          label: '不一样，拒绝',
          danger: true,
          onTap: _answering ? null : () => _answer(approve: false),
        ),
      ],
      PairingStep.syncing => [
        PairingSyncing(status, text: '可以离开这个页面，App 开着就会继续传。中途断了，下次连上会接着传。'),
      ],
      PairingStep.done => [
        StatusBlock(
          icon: Icons.check_circle_outline_rounded,
          color: context.colors.success,
          title: '$name已加入',
          text: '以后两台手机同时在线时会自动同步。',
          children: [
            PageButton(key: const ValueKey('invite-done'), label: '完成', primary: true, onTap: () => leavePage(context)),
            PageButton(label: '再添加一台', onTap: _reset),
          ],
        ),
      ],
      PairingStep.failed => [_failed(pairingErrorText(status))],
    };
  }

  List<Widget> _qr(PairingSession session) {
    final text = session.qrText;
    final left = session.expiresAt?.difference(DateTime.now());
    if (left != null && left <= Duration.zero) return [_failed('二维码已过期，请重新生成。')];
    if (text == null) return const [ProgressBlock(title: '正在生成二维码…')];
    return [
      LedgerCard(
        child: Column(
          children: [
            const CardTitle('让对方扫这个码'),
            const SizedBox(height: 4),
            const BodyText('在对方手机上打开橙团记账：我的 › 我的账本 › 扫码加入'),
            const SizedBox(height: 14),
            // 深色模式下也要白底黑码，否则很多手机扫不出来。
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 280),
              child: AspectRatio(
                aspectRatio: 1,
                child: QrImageView(
                  key: const ValueKey('invite-qr'),
                  data: text,
                  backgroundColor: Colors.white,
                  padding: const EdgeInsets.all(14),
                  semanticsLabel: '配对二维码',
                  errorStateBuilder: (_, _) => const Center(child: BodyText('二维码显示不出来，请重新生成。')),
                ),
              ),
            ),
            if (left != null) ...[
              const SizedBox(height: 10),
              BodyText('还有 ${left.inMinutes} 分 ${left.inSeconds % 60} 秒失效，只能用一次'),
            ],
          ],
        ),
      ),
      const SizedBox(height: 12),
      const NoticeBox('二维码只给要加入的人看，不要截图发到群里。'),
      const SizedBox(height: 10),
      PageButton(key: const ValueKey('invite-cancel'), label: '取消', onTap: _reset),
    ];
  }

  Widget _failed(String text) => StatusBlock(
    icon: Icons.error_outline_rounded,
    color: context.colors.danger,
    title: '没有添加成功',
    text: text,
    children: [
      PageButton(
        key: const ValueKey('invite-retry'),
        label: '重新生成二维码',
        primary: true,
        onTap: _who == null ? null : () => _start(_who!),
      ),
      PageButton(label: '重新选对方是谁', onTap: _reset),
    ],
  );
}
