import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/theme/theme_controller.dart';
import '../sync/server_account.dart';
import '../sync/sync_providers.dart';
import '../sync/sync_service.dart';
import 'ai_import_models.dart';

/// 用服务器上的 AI 要的地址和登录信息，跟着手机登录的账号走，不管这本账怎么同步。
class AiServer {
  AiServer({required this.account, required this.ledger, required this.prefs});

  static const String allowedKey = 'ai_server_for_private_ledgers_v1';

  final ServerAccount account;
  final SyncService ledger;
  final SharedPreferences prefs;

  bool get signedIn => ledger.loggedIn || account.signedIn;

  /// 账单不在服务器上的账本，内容第一次发给服务器识别前要问过用户。
  bool get needsConsent => !ledger.isServerLedger && !(prefs.getBool(allowedKey) ?? false);

  Future<void> allow() => prefs.setBool(allowedKey, true);

  static const String consentText =
      '这本账的账单不在服务器上。用服务器的 AI 时，要识别的文字会先遮住手机号、卡号再发过去；'
      '手机认不出文字的图片会整张发过去。识别完，账单还是只记在这本账里。';

  /// 现在能用就返回地址和 token，不能用就说明原因。
  Future<({String baseUrl, String token})> open() async {
    await ledger.init();
    if (!signedIn) {
      throw const AiImportException(
        '要先登录账号才能用服务器的 AI；也可以到「我的 › AI 渠道」改用自己的 AI',
        code: 'not_logged_in',
      );
    }
    if (needsConsent) throw const AiImportException(consentText, code: 'needs_consent');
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
  ),
);
