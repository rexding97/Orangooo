import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../data/ledgers/ledger_providers.dart';
import '../../sync/convert/convert_errors.dart';
import '../../sync/convert/moved_ledger.dart';
import '../../sync/sync_models.dart';
import '../../sync/sync_providers.dart';
import '../../sync/server_account.dart';
import 'ledger_widgets.dart';
import 'moved_ledger_banner.dart';
import 'moved_ledger_guide.dart';

enum _Stage { working, confirm, login, joinFailed, planFailed, member, done }

/// 直连账本被转到服务器后，一步步接着用：确认地址、登录、下载、选自己是谁。
class MovedLedgerPage extends ConsumerStatefulWidget {
  const MovedLedgerPage({super.key});

  @override
  ConsumerState<MovedLedgerPage> createState() => _MovedLedgerPageState();
}

class _MovedLedgerPageState extends ConsumerState<MovedLedgerPage> {
  /// 进来时就定下来：做完以后账本归档，提示会消失。没有要处理的时为 null。
  MovedLedgerGuide? _guide;
  _Stage _stage = _Stage.working;
  String _doing = '正在看做到哪一步了…';
  String? _error;

  /// 这台手机在这台服务器上登录的账号，或刚登录的。
  ServerCredentials? _account;
  bool _codeInvalid = false;
  bool _register = false;

  String _newId = '';
  MovedLedgerPlan? _plan;
  String? _picked;
  bool _notMe = false;

  final _user = TextEditingController();
  final _password = TextEditingController();
  final _display = TextEditingController();
  final _code = TextEditingController();

  @override
  void initState() {
    super.initState();
    final moved = ref.read(movedNoticeProvider);
    if (moved == null) return;
    final manager = ref.read(ledgerManagerProvider);
    _code.text = moved.inviteCode;
    _guide = MovedLedgerGuide(
      manager: manager,
      account: ref.read(serverAccountProvider),
      steps: ref.read(movedLedgerProvider),
      oldId: manager.active.localId,
      moved: moved,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) => _resume());
  }

  @override
  void dispose() {
    for (final ctrl in [_user, _password, _display, _code]) {
      ctrl.dispose();
    }
    super.dispose();
  }

  String get _by => deviceName(_guide!.moved.byDeviceName);

  void _show(_Stage stage, {String? error}) {
    if (!mounted) return;
    setState(() {
      _stage = stage;
      _error = error;
    });
  }

  void _work(String doing) {
    _doing = doing;
    _show(_Stage.working);
  }

  /// 从没做完的那一步接着来。
  Future<void> _resume() async {
    final joined = _guide!.joined;
    if (joined != null) {
      _newId = joined.localId;
      return _loadPlan();
    }
    _account = _guide!.findAccount();
    _show(_Stage.confirm);
  }

  Future<void> _signIn() async {
    if (_stage == _Stage.working) return;
    _work(_register ? '正在注册…' : '正在登录…');
    try {
      _account = await _guide!.signIn(
        username: _user.text,
        password: _password.text,
        display: _display.text,
        register: _register,
      );
    } catch (e) {
      return _show(_Stage.login, error: convertMessage(e, '没有登录成功，请重试。'));
    }
    _password.clear();
    await _join();
  }

  Future<void> _join() async {
    _work('正在下载这本账…');
    try {
      _newId = (await _guide!.join(_account!, _code.text)).localId;
    } on SyncException catch (e) {
      if (e.statusCode == 401) {
        // 旧的登录过期了，重新登录就行。
        _user.text = _account?.username ?? '';
        _account = null;
        return _show(_Stage.login, error: '登录已过期，请重新登录。');
      }
      _codeInvalid = e.statusCode == 404;
      return _show(
        _Stage.joinFailed,
        error: _codeInvalid ? '邀请码已经失效。请让「$_by」在这本账的设置里点「邀请家人」，重新生成一个，填在下面。' : convertMessage(e, '下载失败，请重试。'),
      );
    } catch (e) {
      return _show(_Stage.joinFailed, error: convertMessage(e, '下载失败，请重试。'));
    }
    await _loadPlan();
  }

  Future<void> _loadPlan() async {
    _work('正在读取成员…');
    try {
      final plan = await _guide!.plan(_newId);
      _plan = plan;
      _picked = plan.suggested;
      _notMe = false;
      _show(_Stage.member);
    } catch (e) {
      _show(_Stage.planFailed, error: friendlyError(e, '没能读取成员，请重试。'));
    }
  }

  Future<void> _claim() async {
    final uuid = _notMe ? null : _picked;
    final ok = await confirmAction(
      context,
      title: uuid == null ? '都不是你？' : '你是「${_plan!.members[uuid]}」？',
      message: uuid == null
          ? '以前的账会保持原来的成员，不会归到你名下。以后你记的账显示你现在的账号。'
          : '这位成员以前记的账会归到你现在的账号，其他人就不能再选了。选定后不能改。',
      confirmLabel: '确定',
      danger: false,
    );
    if (!ok || !mounted) return;
    _work('正在把两本账接上…');
    try {
      await _guide!.claim(_newId, uuid);
      _show(_Stage.done);
    } catch (e) {
      _show(_Stage.member, error: friendlyError(e, '没有接上，请重试。'));
    }
  }

  /// 切换以后这个页面就关掉了。
  Future<void> _finish() async {
    if (_stage != _Stage.done) return;
    _work('正在打开…');
    try {
      await ref.read(ledgerManagerProvider).activate(_newId);
    } catch (e) {
      _show(_Stage.done, error: friendlyError(e, '没能打开，请重试，或到「我的账本」里切换。'));
    }
  }

  void _back() {
    switch (_stage) {
      case _ when _guide == null:
        leavePage(context);
      case _Stage.working:
        showAppSnack(context, '正在处理，请稍等');
      case _Stage.login:
        _show(_Stage.confirm);
      case _Stage.done:
        _finish();
      case _Stage.confirm || _Stage.joinFailed || _Stage.planFailed || _Stage.member:
        leavePage(context);
    }
  }

  @override
  Widget build(BuildContext context) {
    final guide = _guide;
    final direct = switch (_stage) {
      _Stage.confirm || _Stage.joinFailed || _Stage.planFailed || _Stage.member => true,
      _Stage.working || _Stage.login || _Stage.done => false,
    };
    return PopScope(
      canPop: guide == null || direct,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _back();
      },
      child: LedgerPageShell(
        // 换一步就回到最上面，小屏上也能先看到出错原因。
        key: ValueKey(_stage),
        title: '转到服务器继续',
        onBack: _back,
        children: guide == null
            ? const [StatusBlock(icon: Icons.check_circle_outline_rounded, title: '没有要处理的')]
            : [
                if (_error != null) ...[
                  NoticeBox(_error!, key: const ValueKey('moved-error'), tone: NoticeTone.danger),
                  const SizedBox(height: 12),
                ],
                ...switch (_stage) {
                  _Stage.working => [ProgressBlock(title: _doing, text: '请不要关闭 App。万一中断，下次可以接着做。')],
                  _Stage.confirm => _confirm(guide),
                  _Stage.login => _login(guide),
                  _Stage.joinFailed => _joinFailed(),
                  _Stage.planFailed => _planFailed(),
                  _Stage.member => _member(),
                  _Stage.done => _done(),
                },
              ],
      ),
    );
  }

  Widget _address(MovedLedgerGuide guide) {
    final c = context.colors;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: c.pTint,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: c.pLine),
      ),
      child: Text(
        guide.moved.serverUrl,
        key: const ValueKey('moved-server'),
        style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: c.pInk),
      ),
    );
  }

  List<Widget> _confirm(MovedLedgerGuide guide) {
    final server = guide.server;
    final account = _account;
    return [
      LedgerCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            CardTitle('「$_by」把这本账转到了服务器'),
            const SizedBox(height: 6),
            const BodyText(
              '接下来三步：登录服务器账号，下载这本账，选出你是哪位成员。'
              '你还没同步的改动会一起带过去。',
            ),
            const SizedBox(height: 12),
            const BodyText('服务器地址', strong: true),
            const SizedBox(height: 4),
            _address(guide),
          ],
        ),
      ),
      const SizedBox(height: 12),
      if (server == null)
        const NoticeBox('这个地址不对，不能继续。请和对方核对。', tone: NoticeTone.danger)
      else ...[
        NoticeBox(
          '地址是「$_by」的手机发来的。请先确认这是你们自己的服务器，再登录。'
          '${server.scheme == 'http' ? '\n这个地址没有加密，同一网络里的人可能看到密码和账单。' : ''}',
          tone: NoticeTone.warning,
        ),
        const SizedBox(height: 14),
        if (account != null) ...[
          PageButton(
            key: const ValueKey('moved-use-account'),
            label: '地址没错，用账号「${account.username}」继续',
            primary: true,
            onTap: _join,
          ),
          const SizedBox(height: 8),
        ],
        PageButton(
          key: const ValueKey('moved-login'),
          label: account == null ? '地址没错，去登录' : '换一个账号',
          primary: account == null,
          onTap: () => _show(_Stage.login),
        ),
      ],
    ];
  }

  List<Widget> _login(MovedLedgerGuide guide) {
    void changed(String _) => setState(() {});
    final ready = _user.text.trim().isNotEmpty && _password.text.isNotEmpty;
    return [
      LedgerCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            CardTitle(_register ? '注册服务器账号' : '登录服务器账号'),
            const SizedBox(height: 8),
            _address(guide),
            LabeledField(
              key: const ValueKey('moved-user'),
              controller: _user,
              label: '用户名',
              maxLength: 64,
              onChanged: changed,
            ),
            LabeledField(
              key: const ValueKey('moved-password'),
              controller: _password,
              label: '密码',
              obscure: true,
              onChanged: changed,
            ),
            if (_register)
              LabeledField(
                key: const ValueKey('moved-display'),
                controller: _display,
                label: '显示名称（可选）',
                maxLength: 64,
              ),
            const SizedBox(height: 4),
            TextButton(
              key: const ValueKey('moved-register-toggle'),
              onPressed: () => setState(() => _register = !_register),
              child: Text(_register ? '已经有账号，直接登录' : '还没有账号，注册一个'),
            ),
          ],
        ),
      ),
      const SizedBox(height: 14),
      PageButton(
        key: const ValueKey('moved-submit'),
        label: _register ? '注册并下载' : '登录并下载',
        primary: true,
        onTap: ready ? _signIn : null,
      ),
    ];
  }

  List<Widget> _joinFailed() => [
    StatusBlock(
      icon: Icons.cloud_off_rounded,
      title: '还没有下载好',
      text: '原来的账本没有变化。',
      children: [
        if (_codeInvalid)
          LabeledField(
            key: const ValueKey('moved-code'),
            controller: _code,
            label: '新的邀请码',
            maxLength: 30,
            onChanged: (_) => setState(() {}),
          ),
        PageButton(
          key: const ValueKey('moved-retry-join'),
          label: '重试',
          primary: true,
          onTap: _code.text.trim().isEmpty ? null : _join,
        ),
        PageButton(label: '换一个账号', onTap: () => _show(_Stage.login)),
      ],
    ),
  ];

  List<Widget> _planFailed() => [
    StatusBlock(
      icon: Icons.cloud_off_rounded,
      title: '还差最后一步',
      text: '这本账已经下载好了，还没选你是哪位成员。',
      children: [
        PageButton(
          key: const ValueKey('moved-retry-plan'),
          label: '重试',
          primary: true,
          onTap: _loadPlan,
        ),
      ],
    ),
  ];

  List<Widget> _member() {
    final plan = _plan!;
    Widget option(String id, String name, {required bool selected, required VoidCallback onTap}) {
      final c = context.colors;
      return Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Semantics(
          inMutuallyExclusiveGroup: true,
          checked: selected,
          child: GestureDetector(
            key: ValueKey('moved-member-$id'),
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: LedgerCard(
              highlight: selected,
              child: Row(
                children: [
                  Icon(
                    selected ? Icons.radio_button_checked_rounded : Icons.radio_button_off_rounded,
                    size: 20,
                    color: selected ? c.primary : c.text2,
                  ),
                  const SizedBox(width: 10),
                  Expanded(child: CardTitle(name)),
                ],
              ),
            ),
          ),
        ),
      );
    }

    return [
      const LedgerCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            CardTitle('你是哪位成员？'),
            SizedBox(height: 6),
            BodyText('选好后，你以前记的账会归到现在的账号。已经被别人选走的不在下面。'),
          ],
        ),
      ),
      const SizedBox(height: 12),
      for (final MapEntry(key: uuid, value: name) in plan.members.entries)
        option(
          uuid,
          uuid == plan.suggested ? '$name（原来的你）' : name,
          selected: !_notMe && _picked == uuid,
          onTap: () => setState(() {
            _picked = uuid;
            _notMe = false;
          }),
        ),
      option('none', '都不是我', selected: _notMe, onTap: () => setState(() => _notMe = true)),
      const SizedBox(height: 4),
      PageButton(
        key: const ValueKey('moved-claim'),
        label: '就这样',
        primary: true,
        onTap: _notMe || _picked != null ? _claim : null,
      ),
    ];
  }

  List<Widget> _done() => [
    StatusBlock(
      icon: Icons.check_circle_outline_rounded,
      color: context.colors.success,
      title: '已经接上了',
      text: '以后在服务器上的这本账里记账。原来那本留在「我的账本」里，只能查看，不想要了可以自己删掉。',
      children: [
        PageButton(
          key: const ValueKey('moved-open'),
          label: '打开新的这本',
          primary: true,
          onTap: _finish,
        ),
      ],
    ),
  ];
}
