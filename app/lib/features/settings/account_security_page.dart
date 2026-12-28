import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/router/app_router.dart';
import '../../core/utils/format.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../data/ledgers/ledger_contracts.dart';
import '../../data/ledgers/ledger_providers.dart';
import '../../sync/sync_models.dart';
import '../../sync/sync_providers.dart';
import '../ledgers/ledger_widgets.dart';

/// 账号自助：登录的设备、修改密码、注销账号。都是服务器上的事，要连网。
class AccountSecurityPage extends ConsumerStatefulWidget {
  const AccountSecurityPage({super.key});

  @override
  ConsumerState<AccountSecurityPage> createState() => _AccountSecurityPageState();
}

class _AccountSecurityPageState extends ConsumerState<AccountSecurityPage> {
  final _old = TextEditingController();
  final _new = TextEditingController();
  final _again = TextEditingController();
  final _deletePassword = TextEditingController();

  bool _busy = false;
  List<AccountDevice>? _devices;
  String? _devicesError;
  String? _passwordError;
  String? _deleteError;

  /// 准备注销时查出来的：本机跟着这个账号的账本、服务器上的账本。没查过时为空。
  ({List<LocalLedger> local, List<LedgerSummary> remote})? _deleting;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _loadDevices());
  }

  @override
  void dispose() {
    for (final c in [_old, _new, _again, _deletePassword]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action, void Function(String?) error) async {
    if (_busy) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _busy = true;
      error(null);
    });
    try {
      await action();
    } catch (e) {
      if (mounted) setState(() => error(friendlyError(e, '没有成功，请重试。')));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _loadDevices() => _run(() async {
    final devices = await ref.read(serverAccountProvider).devices();
    if (mounted) setState(() => _devices = devices);
  }, (e) => _devicesError = e);

  Future<void> _remove(AccountDevice device) async {
    final ok = await confirmAction(
      context,
      title: '让「${deviceName(device.name)}」退出登录？',
      message: '那台设备会停止同步，要重新输入密码才能登录。它本机的账单和图片都还在。\n\n如果是手机丢了，请同时修改密码。',
      confirmLabel: '退出登录',
    );
    if (!ok || !mounted) return;
    await _run(() async {
      final account = ref.read(serverAccountProvider);
      await account.removeDevice(device.id);
      final devices = await account.devices();
      if (mounted) setState(() => _devices = devices);
    }, (e) => _devicesError = e);
  }

  Future<void> _changePassword() async {
    if (_new.text != _again.text) {
      setState(() => _passwordError = '两次输入的新密码不一样');
      return;
    }
    await _run(() async {
      final account = ref.read(serverAccountProvider);
      await account.changePassword(oldPassword: _old.text, newPassword: _new.text);
      for (final c in [_old, _new, _again]) {
        c.clear();
      }
      if (mounted) showAppSnack(context, '密码已修改，其他设备要重新登录');
      try {
        final devices = await account.devices();
        if (mounted) setState(() => _devices = devices);
      } catch (_) {
        // 密码已经改好了，列表刷新不出来不算失败。
      }
    }, (e) => _passwordError = e);
  }

  Future<void> _prepareDelete() => _run(() async {
    final account = ref.read(serverAccountProvider);
    final remote = await account.remote?.list() ?? const <LedgerSummary>[];
    final credentials = account.credentials;
    if (credentials == null) return;
    final local = await ref.read(serverLedgersProvider).following(credentials);
    if (mounted) setState(() => _deleting = (local: local, remote: remote));
  }, (e) => _deleteError = e);

  Future<void> _delete() async {
    final ok = await confirmAction(
      context,
      title: '注销账号？',
      message: '账号和服务器上的独享账本将永久删除，所有设备都会退出登录。共用账本会保留。图片清理可能延后，历史备份按服务器的保留策略清除。',
      confirmLabel: '注销',
    );
    if (!ok || !mounted) return;
    await _run(() async {
      final account = ref.read(serverAccountProvider);
      final credentials = account.credentials;
      if (credentials == null) return;
      // 停在这一页时又下载了账本：重新查一遍，不能把它们晾在那里。
      final local = await ref.read(serverLedgersProvider).following(credentials);
      if (local.isNotEmpty) {
        if (mounted) setState(() => _deleting = (local: local, remote: _deleting!.remote));
        return;
      }
      await account.deleteAccount(_deletePassword.text);
      if (!mounted) return;
      showAppSnack(context, '账号已注销');
      leavePage(context);
    }, (e) => _deleteError = e);
  }

  @override
  Widget build(BuildContext context) {
    final account = ref.watch(serverAccountProvider);
    return ListenableBuilder(
      listenable: account,
      builder: (context, _) => LedgerPageShell(
        title: '密码和设备',
        children: account.credentials == null
            ? const [NoticeBox('登录已过期，请返回重新登录。', tone: NoticeTone.warning)]
            : [
                _devicesCard(),
                const SizedBox(height: 12),
                _passwordCard(account.credentials!.username),
                const SizedBox(height: 12),
                _deleteCard(),
              ],
      ),
    );
  }

  Widget _card(String title, List<Widget> children) => LedgerCard(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [CardTitle(title), const SizedBox(height: 6), ...children],
    ),
  );

  Widget _error(String key, String text) => Padding(
    padding: const EdgeInsets.only(top: 10),
    child: NoticeBox(text, key: ValueKey(key), tone: NoticeTone.danger),
  );

  Widget _devicesCard() {
    final devices = _devices;
    return _card('登录的设备', [
      if (devices == null && _devicesError == null) const BodyText('正在读取…'),
      for (final d in devices ?? const <AccountDevice>[])
        Padding(
          key: ValueKey('account-device-${d.id}'),
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    BodyText(deviceName(d.name), strong: true),
                    BodyText(d.current ? '这台手机' : '上次使用：${d.lastSeen == null ? '不清楚' : dateTimeLabel(d.lastSeen!)}'),
                  ],
                ),
              ),
              if (!d.current)
                TextButton(
                  key: ValueKey('account-device-remove-${d.id}'),
                  onPressed: _busy ? null : () => _remove(d),
                  child: const Text('退出登录'),
                ),
            ],
          ),
        ),
      if (_devicesError case final e?) ...[
        _error('account-devices-error', e),
        const SizedBox(height: 8),
        PageButton(label: '重新读取', onTap: _busy ? null : _loadDevices),
      ],
    ]);
  }

  Widget _passwordCard(String username) {
    void changed(String _) => setState(() {});
    final ready = _old.text.isNotEmpty && _new.text.isNotEmpty && _again.text.isNotEmpty;
    return _card('修改密码', [
      const BodyText('改完以后，其他设备都要用新密码重新登录，这台不用。'),
      LabeledField(
        key: const ValueKey('password-old'),
        controller: _old,
        label: '当前密码',
        obscure: true,
        autofillHints: const [AutofillHints.password],
        onChanged: changed,
      ),
      LabeledField(
        key: const ValueKey('password-new'),
        controller: _new,
        label: '新密码',
        obscure: true,
        autofillHints: const [AutofillHints.newPassword],
        onChanged: changed,
      ),
      LabeledField(
        key: const ValueKey('password-again'),
        controller: _again,
        label: '再输一遍新密码',
        obscure: true,
        autofillHints: const [AutofillHints.newPassword],
        onChanged: changed,
      ),
      if (_passwordError case final e?) _error('password-error', e),
      const SizedBox(height: 10),
      PageButton(
        key: const ValueKey('password-save'),
        label: '修改密码',
        onTap: _busy || !ready ? null : _changePassword,
      ),
      const SizedBox(height: 6),
      const BodyText('忘了当前密码，只能请提供这个服务的人帮你重设。'),
    ]);
  }

  Widget _deleteCard() {
    final d = _deleting;
    String names(Iterable<String> all) => all.map((n) => '「$n」').join('、');
    final mine = d?.remote.where((l) => l.memberCount <= 1).map((l) => l.name) ?? const [];
    final shared = d?.remote.where((l) => l.memberCount > 1).map((l) => l.name) ?? const [];
    return _card('注销账号', [
      if (d == null)
        const BodyText('账号和服务器上只有你自己用的账本会永久删除。和家人共用的账本留给他们，你记过的账也还在里面。')
      else if (d.local.isNotEmpty) ...[
        NoticeBox(
          '这台手机上的${names(d.local.map((l) => l.name))}还跟着这个账号同步。'
          '请先把它们的「同步方式」改成仅本机，会顺便补齐图片原图；不想留的可以直接删掉。',
          key: const ValueKey('delete-blocked'),
          tone: NoticeTone.warning,
        ),
        const SizedBox(height: 10),
        PageButton(
          key: const ValueKey('delete-open-ledgers'),
          label: '去处理',
          onTap: () => context.push(AppRoutes.ledgersMine),
        ),
      ] else ...[
        if (mine.isNotEmpty) BodyText('会永久删除：${names(mine)}', key: const ValueKey('delete-mine')),
        if (shared.isNotEmpty)
          BodyText('只是退出，留给其他成员：${names(shared)}', key: const ValueKey('delete-shared')),
        const SizedBox(height: 8),
        const NoticeBox(
          '其他手机上如果也有跟着这个账号的账本，请先在那台手机上改成仅本机，注销后就改不了了。',
          tone: NoticeTone.warning,
        ),
        LabeledField(
          key: const ValueKey('delete-password'),
          controller: _deletePassword,
          label: '输入密码确认',
          obscure: true,
          autofillHints: const [AutofillHints.password],
          onChanged: (_) => setState(() {}),
        ),
      ],
      if (_deleteError case final e?) _error('delete-error', e),
      const SizedBox(height: 10),
      if (d == null || d.local.isNotEmpty)
        PageButton(
          key: const ValueKey('delete-prepare'),
          label: d == null ? '注销账号' : '处理好了，再检查一次',
          danger: d == null,
          onTap: _busy ? null : _prepareDelete,
        )
      else
        PageButton(
          key: const ValueKey('delete-confirm'),
          label: '注销账号',
          danger: true,
          onTap: _busy || _deletePassword.text.isEmpty ? null : _delete,
        ),
    ]);
  }
}
