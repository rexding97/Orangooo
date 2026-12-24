import '../../data/ledgers/ledger_contracts.dart';
import '../../p2p/p2p_contracts.dart';
import '../../sync/convert/convert_contracts.dart';
import '../../sync/convert/moved_ledger.dart';
import '../../sync/server_ledgers.dart';
import '../../sync/server_account.dart';

/// 直连账本被转到服务器后，本机接着用的几步；页面只管显示。
///
/// 不另外存进度：做到哪一步看本机有没有那本服务器账本，所以中途退出、被杀都能接着来。
class MovedLedgerGuide {
  MovedLedgerGuide({
    required this.manager,
    required this.account,
    required this.steps,
    required this.oldId,
    required this.moved,
  });

  final LedgerManager manager;
  final ServerAccount account;
  final MovedLedger steps;
  final String oldId;
  final LedgerMoved moved;

  /// 地址由对方设备发来，不能直接信；不是正常网址时为 null。
  Uri? get server => _parse(moved.serverUrl);

  static Uri? _parse(String url) {
    final uri = Uri.tryParse(normalizeServerUrl(url));
    if (uri == null || uri.host.isEmpty || !const {'http', 'https'}.contains(uri.scheme)) return null;
    return uri;
  }

  /// 已经下载好的那本服务器账本；有就从「选成员」接着做。
  LocalLedger? get joined => manager.ledgers
      .where(
        (l) =>
            l.ledgerUuid == moved.ledgerUuid &&
            l.mode == LedgerMode.server &&
            l.state == LedgerState.ready,
      )
      .firstOrNull;

  /// 这台手机已经登录了同一台服务器时，直接用那个账号。
  ServerCredentials? findAccount() {
    final now = account.credentials;
    return now != null && _parse(now.serverUrl) == server ? now : null;
  }

  /// 登录或注册。手机上还没登录账号的，以后就用这个；已经登录了别的，那个不变。
  Future<ServerCredentials> signIn({
    required String username,
    required String password,
    String display = '',
    bool register = false,
  }) => register
      ? account.register(
          serverUrl: moved.serverUrl,
          username: username,
          password: password,
          display: display,
          remember: !account.signedIn,
        )
      : account.signIn(
          serverUrl: moved.serverUrl,
          username: username,
          password: password,
          remember: !account.signedIn,
        );

  /// 用邀请码把服务器上的那本下载到本机；不切换过去，后面还要选成员。
  Future<LocalLedger> join(ServerCredentials account, String inviteCode) async {
    final ledger = await ServerLedgers(
      manager: manager,
      remote: () => RemoteLedgers(
        credentials: account,
        apiFactory: this.account.apiFactory,
        onUnauthorized: this.account.reportExpired,
      ),
    ).join(inviteCode, activate: false);
    if (ledger.ledgerUuid != moved.ledgerUuid) {
      throw ConvertException('这个邀请码是另一本账「${ledger.name}」的，已经放进「我的账本」。请向对方要这本账的邀请码。');
    }
    return ledger;
  }

  Future<MovedLedgerPlan> plan(String newId) => steps.plan(oldId: oldId, newId: newId);

  /// 认领并把原来的账本改成只能查看；可以重复执行。
  Future<void> claim(String newId, String? memberUuid) async {
    await steps.claim(oldId: oldId, newId: newId, memberUuid: memberUuid);
    await manager.setState(oldId, LedgerState.archived);
  }
}
