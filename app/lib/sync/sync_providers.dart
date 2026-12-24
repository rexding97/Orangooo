import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/theme/theme_controller.dart';
import '../data/providers.dart';
import 'server_account.dart';
import 'sync_api.dart';
import 'sync_service.dart';

/// 安装包自带的同步服务地址，打包时用 DEFAULT_SERVER_URL 带进来；没带就是空的。
final builtInServerUrlProvider = Provider<String>(
  (ref) => const String.fromEnvironment('DEFAULT_SERVER_URL'),
);

/// 给人看的服务器名字：自带的不显示地址。
String shownServer(String builtIn, String url) =>
    builtIn.isNotEmpty && normalizeServerUrl(url) == normalizeServerUrl(builtIn) ? '作者的同步服务' : url;

final syncApiFactoryProvider = Provider<SyncApiFactory>(
  (ref) => const HttpSyncApiFactory(),
);

/// 这台手机登录的服务器账号，和正在用哪本账没有关系。
final serverAccountProvider = Provider<ServerAccount>((ref) {
  final account = ServerAccount(
    prefs: ref.watch(sharedPreferencesProvider),
    apiFactory: ref.watch(syncApiFactoryProvider),
  );
  ref.onDispose(account.dispose);
  return account;
});

final syncServiceProvider = Provider<SyncService>((ref) {
  final service = SyncService(
    db: ref.watch(appDatabaseProvider),
    mediaStore: ref.watch(mediaStoreProvider),
    prefs: ref.watch(sharedPreferencesProvider),
    account: ref.watch(serverAccountProvider),
    apiFactory: ref.watch(syncApiFactoryProvider),
  );
  unawaited(service.init());
  ref.onDispose(service.dispose);
  return service;
});
