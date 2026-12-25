import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/theme/theme_controller.dart';
import '../sync/server_account.dart';
import '../sync/sync_providers.dart';
import '../sync/sync_service.dart';
import 'ai_import_models.dart';
import 'ai_trial.dart';

/// 用服务器上的 AI 要的地址和登录信息，跟着手机登录的账号走，不管这本账怎么同步。
class AiServer {
  AiServer({
    required this.account,
    required this.ledger,
    required this.prefs,
    this.trialUrl = '',
    this.trialDevice,
  });

  static const String allowedKey = 'ai_server_for_private_ledgers_v1';
  static const String trialAllowedKey = 'ai_trial_allowed_v1';

  final ServerAccount account;
  final SyncService ledger;
  final SharedPreferences prefs;

  /// 提供试用的服务器，就是安装包自带的那台；安装包没带就没有试用。
  final String trialUrl;
  final Future<String?> Function()? trialDevice;

  bool get signedIn => ledger.loggedIn || account.signedIn;

  /// 没登录，用的是免费试用。登录过期的不算，让他重新登录。
  bool get onTrial => !signedIn && !account.expired && trialUrl.isNotEmpty;

  /// 账单不在服务器上的账本，内容第一次发给服务器识别前要问过用户；试用单独问一次。
  bool get needsConsent => onTrial
      ? !(prefs.getBool(trialAllowedKey) ?? false)
      : !ledger.isServerLedger && !(prefs.getBool(allowedKey) ?? false);

  Future<void> allow() => prefs.setBool(onTrial ? trialAllowedKey : allowedKey, true);

  String get consentTitle => onTrial ? '免费试用 AI？' : '用服务器的 AI 识别？';
  String get consentText => onTrial ? _trialConsentText : _ledgerConsentText;

  static const String _trialConsentText =
      '不用注册就能免费体验 AI，每部手机次数有限，用完不会恢复。识别一次截图算 1 次；问助手一句，它调用几次 AI 就算几次，一般 2～3 次。\n'
      '截图在手机上认成文字，遮住手机号、卡号、收货信息和家人名字后，再发到作者的服务器交给 AI；图片不会发出去。\n'
      '为了记次数，会发送一个只对本 App 有效的手机代码，看不出你是谁。';

  static const String _ledgerConsentText =
      '这本账的账单不在服务器上。用服务器的 AI 时，要识别的文字会先遮住手机号、卡号再发过去；'
      '手机认不出文字的图片会整张发过去。识别完，账单还是只记在这本账里。';

  /// 现在能用就返回地址和 token，不能用就说明原因。
  Future<({String baseUrl, String token})> open() async {
    await ledger.init();
    if (!signedIn && !onTrial) {
      throw const AiImportException(
        '要先登录账号才能用服务器的 AI；也可以到「我的 › AI 渠道」改用自己的 AI',
        code: 'not_logged_in',
      );
    }
    if (needsConsent) throw AiImportException(consentText, code: 'needs_consent');
    if (onTrial) {
      final device = await trialDevice?.call();
      if (device == null) {
        throw const AiImportException(
          '这部手机用不了免费试用，请登录账号，或到「我的 › AI 渠道」填自己的 AI',
          code: 'not_logged_in',
        );
      }
      return (baseUrl: trialUrl, token: AiTrial.tokenFor(device));
    }
    if (ledger.accessToken case final token? when ledger.loggedIn) {
      return (baseUrl: ledger.serverUrl, token: token);
    }
    final c = account.credentials!;
    return (baseUrl: c.serverUrl, token: c.token);
  }
}

final aiServerProvider = Provider<AiServer>(
  (ref) => AiServer(
    account: ref.watch(serverAccountProvider),
    ledger: ref.watch(syncServiceProvider),
    prefs: ref.watch(sharedPreferencesProvider),
    trialUrl: normalizeServerUrl(ref.watch(builtInServerUrlProvider)),
    trialDevice: ref.watch(trialDeviceProvider),
  ),
);
