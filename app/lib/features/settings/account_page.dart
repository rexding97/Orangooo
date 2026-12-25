import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/router/app_router.dart';
import '../../core/services/app_info_service.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../sync/server_account.dart';
import '../../sync/sync_models.dart' show ServerPlan;
import '../../sync/sync_providers.dart';
import '../../sync/sync_service.dart' show syncServerUrlHint;
import '../about/about_page.dart' show SponsorNote;
import '../ledgers/ledger_widgets.dart';

/// 这台手机登录的服务器账号。登录、退出都不改任何一本账的内容和同步方式。
class AccountPage extends ConsumerStatefulWidget {
  const AccountPage({super.key});

  @override
  ConsumerState<AccountPage> createState() => _AccountPageState();
}

class _AccountPageState extends ConsumerState<AccountPage> {
  late final TextEditingController _server;
  late final TextEditingController _user;
  final _password = TextEditingController();
  final _display = TextEditingController();
  final _invite = TextEditingController();
  bool _register = false;
  bool _busy = false;
  String? _error;

  /// 安装包自带的同步服务地址；没带就是空的。自带的地址不显示出来。
  late final String _builtIn;

  /// 要不要自己填服务器地址。没有自带的，或者上次登录的是别的服务器，就自己填。
  late bool _customServer;

  /// 服务器的说明和额度；自己搭的服务器一般没有。
  ServerPlan _plan = ServerPlan.none;

  @override
  void initState() {
    super.initState();
    final last = ref.read(serverAccountProvider).lastKnown;
    _builtIn = normalizeServerUrl(ref.read(builtInServerUrlProvider));
    final lastUrl = normalizeServerUrl(last?.serverUrl ?? '');
    _customServer = _builtIn.isEmpty || (lastUrl.isNotEmpty && lastUrl != _builtIn);
    _server = TextEditingController(text: _customServer ? lastUrl : '');
    _user = TextEditingController(text: last?.username ?? '');
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _check();
      _loadPlan();
    });
  }

  @override
  void dispose() {
    for (final ctrl in [_server, _user, _password, _display, _invite]) {
      ctrl.dispose();
    }
    super.dispose();
  }

  /// 顺便看看登录还有没有效；连不上服务器不算过期。
  Future<void> _check() async {
    try {
      await ref.read(serverAccountProvider).remote?.list();
    } catch (_) {
      // 过期时账号自己会变成要重新登录。
    }
  }

  bool _isBuiltIn(String url) => _builtIn.isNotEmpty && normalizeServerUrl(url) == _builtIn;

  String get _serverUrl => _customServer ? _server.text : _builtIn;

  /// 读服务器的说明和额度。读不到不提示：它只是附加信息。
  Future<void> _loadPlan() async {
    final credentials = ref.read(serverAccountProvider).credentials;
    final url = credentials?.serverUrl ?? normalizeServerUrl(_serverUrl);
    if (url.isEmpty) return;
    final client = ref.read(syncApiFactoryProvider).create(baseUrl: url, token: credentials?.token);
    try {
      final plan = await client.serverPlan();
      if (mounted) setState(() => _plan = plan);
    } catch (_) {
      // 连不上或者是老服务端，就不显示。
    } finally {
      client.close();
    }
  }

  Future<void> _openDonate(String url) async {
    final opened = await ref.read(appInfoServiceProvider).openUrl(url);
    if (!opened && mounted) showAppSnack(context, '打不开浏览器');
  }

  Future<void> _submit() async {
    if (_busy) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _busy = true;
      _error = null;
    });
    final account = ref.read(serverAccountProvider);
    try {
      if (_register) {
        await account.register(
          serverUrl: _serverUrl,
          username: _user.text,
          password: _password.text,
          display: _display.text,
          inviteCode: _plan.inviteRequired ? _invite.text : '',
        );
      } else {
        await account.signIn(serverUrl: _serverUrl, username: _user.text, password: _password.text);
      }
      _password.clear();
      if (!mounted) return;
      unawaited(_loadPlan());
      showAppSnack(context, '已登录');
      // 从别的页面过来登录的，登录好就回去接着做。
      if (Navigator.of(context).canPop()) leavePage(context);
    } catch (e) {
      if (mounted) setState(() => _error = friendlyError(e, '没有登录成功，请重试。'));
      // 自己填的服务器这时才知道地址：看看它要不要邀请码。
      if (_register && !_plan.inviteRequired) unawaited(_loadPlan());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _signOut() async {
    final ok = await confirmAction(
      context,
      title: '退出账号？',
      message:
          '用这个账号同步的账本会停止同步，服务器的 AI 也不能用。本机的账单和图片都还在，可以照常记账；'
          '重新登录同一个账号后会接着同步。\n\n仅本机和设备直连的账本不受影响。',
      confirmLabel: '退出',
    );
    if (!ok || !mounted) return;
    await ref.read(serverAccountProvider).signOut();
    if (mounted) setState(() => _plan = ServerPlan.none);
    unawaited(_loadPlan());
  }

  static String _tokens(int n) => n >= 10000 ? '${(n / 10000).toStringAsFixed(n % 10000 == 0 ? 0 : 1)} 万' : '$n';

  static String _megabytes(int bytes) {
    final mb = bytes / (1 << 20);
    return mb >= 1024
        ? '${(mb / 1024).toStringAsFixed(1)} GB'
        : '${mb.toStringAsFixed(mb >= 10 || mb == 0 ? 0 : 1)} MB';
  }

  /// 自带的服务和别人公开的服务，都把「谁在出钱」和额度说清楚。
  List<Widget> _planCards(String serverUrl, {required bool signedIn}) {
    final builtIn = _isBuiltIn(serverUrl);
    if (!builtIn && !_plan.hosted) return const [];
    final lines = [
      if (_plan.tierName.isNotEmpty) '等级：${_plan.tierName}',
      if (_plan.aiLimit > 0)
        '今天的 AI 额度：已用 ${_tokens(_plan.aiUsed)} / ${_tokens(_plan.aiLimit)}'
            '${_plan.aiShared ? '（同等级的所有人合用）' : ''}，每天 0 点恢复'
      else if (_plan.hosted && signedIn)
        'AI 额度：不限',
      if (_plan.storageLimit > 0)
        '图片空间：已用 ${_megabytes(_plan.storageUsed)} / ${_megabytes(_plan.storageLimit)}'
      else if (_plan.hosted && signedIn)
        '图片空间：不限',
    ];
    final notice = _plan.notice.isNotEmpty ? _plan.notice : '这台服务器由作者自费提供，主要供试用，容量和 AI 额度都有限。';
    return [
      const SizedBox(height: 12),
      LedgerCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            CardTitle(builtIn ? '作者的同步服务' : '这台服务器的说明'),
            if (signedIn && lines.isNotEmpty) ...[
              const SizedBox(height: 6),
              BodyText(lines.join('\n'), key: const ValueKey('account-plan')),
            ],
            const SizedBox(height: 10),
            if (builtIn)
              SponsorNote(
                '$notice\n用它同步时，账单和图片会存在作者的服务器上。长期使用或有更多需求，请自己部署服务，或者联系作者。'
                '${!signedIn && _plan.inviteRequired ? '\n现在注册需要邀请码。' : ''}',
                buttonKey: const ValueKey('account-donate'),
                contactKey: const ValueKey('account-contact'),
              )
            else ...[
              NoticeBox(notice),
              if (_plan.donateUrl.isNotEmpty) ...[
                const SizedBox(height: 8),
                PageButton(
                  key: const ValueKey('account-donate'),
                  label: '支持这台服务器',
                  onTap: () => _openDonate(_plan.donateUrl),
                ),
              ],
            ],
          ],
        ),
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final account = ref.watch(serverAccountProvider);
    return ListenableBuilder(
      listenable: account,
      builder: (context, _) => LedgerPageShell(
        title: '账号',
        children: account.credentials == null ? _form(account) : _signedIn(account.credentials!),
      ),
    );
  }

  static const _uses = ['· 新建、下载服务器同步的账本，用邀请码加入家人的账本', '· 把本机的账本改成服务器同步', '· 使用服务器上的 AI，任何一本账都行'];

  List<Widget> _signedIn(ServerCredentials c) => [
    LedgerCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          CardTitle(c.shownName),
          const SizedBox(height: 6),
          BodyText('用户名：${c.username}\n服务器：${shownServer(_builtIn, c.serverUrl)}'),
          const SizedBox(height: 10),
          const NoticeBox('已登录', tone: NoticeTone.success),
          const SizedBox(height: 10),
          PageButton(
            key: const ValueKey('account-security'),
            label: '密码和设备',
            icon: Icons.shield_outlined,
            onTap: () => context.push(AppRoutes.accountSecurity),
          ),
          const SizedBox(height: 8),
          PageButton(
            key: const ValueKey('sync-logout-button'),
            label: '退出账号',
            icon: Icons.logout_rounded,
            onTap: _signOut,
          ),
        ],
      ),
    ),
    ..._planCards(c.serverUrl, signedIn: true),
    const SizedBox(height: 12),
    LedgerCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const CardTitle('登录后可以做什么'),
          const SizedBox(height: 6),
          BodyText(_uses.join('\n')),
          const SizedBox(height: 6),
          const BodyText('账号跟着这台手机，不跟着账本。哪本账要同步，在那本账的设置里决定。'),
        ],
      ),
    ),
  ];

  List<Widget> _form(ServerAccount account) {
    void changed(String _) => setState(() {});
    final ready =
        _serverUrl.trim().isNotEmpty &&
        _user.text.trim().isNotEmpty &&
        _password.text.isNotEmpty &&
        (!_register || !_plan.inviteRequired || _invite.text.trim().isNotEmpty);
    return [
      if (_error != null) ...[
        NoticeBox(_error!, key: const ValueKey('account-error'), tone: NoticeTone.danger),
        const SizedBox(height: 12),
      ] else if (account.expired) ...[
        const NoticeBox('登录已过期，请重新登录。本机的数据都还在。', tone: NoticeTone.warning),
        const SizedBox(height: 12),
      ],
      LedgerCard(
        child: AutofillGroup(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              CardTitle(_register ? '注册账号' : '登录账号'),
              const SizedBox(height: 4),
              const BodyText('登录不会上传或改动任何一本账。不登录也能记账，也能用设备直连。'),
              if (_customServer)
                LabeledField(
                  key: const ValueKey('sync-server-field'),
                  controller: _server,
                  label: '服务器地址',
                  hint: syncServerUrlHint,
                  keyboardType: TextInputType.url,
                  autofillHints: const [AutofillHints.url],
                  onChanged: changed,
                )
              else ...[
                const SizedBox(height: 10),
                const NoticeBox('用作者的同步服务，不用填地址。', key: ValueKey('account-built-in'), tone: NoticeTone.success),
              ],
              LabeledField(
                key: const ValueKey('sync-username-field'),
                controller: _user,
                label: '用户名',
                maxLength: 64,
                autofillHints: const [AutofillHints.username],
                onChanged: changed,
              ),
              LabeledField(
                key: const ValueKey('sync-password-field'),
                controller: _password,
                label: '密码',
                obscure: true,
                autofillHints: const [AutofillHints.password],
                onChanged: changed,
              ),
              if (_register && _plan.inviteRequired)
                LabeledField(
                  key: const ValueKey('register-invite-field'),
                  controller: _invite,
                  label: '注册邀请码（向提供这个服务的人要）',
                  maxLength: 32,
                  onChanged: changed,
                ),
              if (_register)
                LabeledField(
                  key: const ValueKey('register-display-field'),
                  controller: _display,
                  label: '显示名称（可选，家人看到的名字）',
                  maxLength: 64,
                ),
            ],
          ),
        ),
      ),
      const SizedBox(height: 14),
      PageButton(
        key: const ValueKey('sync-login-button'),
        label: _busy ? '请稍等…' : (_register ? '注册并登录' : '登录'),
        primary: true,
        onTap: _busy || !ready ? null : _submit,
      ),
      const SizedBox(height: 8),
      PageButton(
        key: const ValueKey('sync-register-button'),
        label: _register ? '已经有账号，直接登录' : '还没有账号，注册一个',
        onTap: _busy ? null : () => setState(() => _register = !_register),
      ),
      if (_builtIn.isNotEmpty) ...[
        const SizedBox(height: 8),
        PageButton(
          key: const ValueKey('account-switch-server'),
          label: _customServer ? '用作者的同步服务' : '用自己的服务器',
          onTap: _busy
              ? null
              : () {
                  setState(() {
                    _customServer = !_customServer;
                    _plan = ServerPlan.none;
                    _error = null;
                  });
                  _loadPlan();
                },
        ),
      ],
      if (!_customServer) ..._planCards(_builtIn, signedIn: false),
      const SizedBox(height: 14),
      LedgerCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [const CardTitle('登录后可以做什么'), const SizedBox(height: 6), BodyText(_uses.join('\n'))],
        ),
      ),
    ];
  }
}
