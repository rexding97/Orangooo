import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show kProfileMode;
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app.dart';
import 'core/services/app_info_service.dart';
import 'core/services/app_news.dart';
import 'core/widgets/svg_asset_cache.dart';
import 'data/backup/handoff.dart';
import 'data/ledgers/ledger_manager.dart';
import 'features/settings/handoff_page.dart';
import 'ledger_scope.dart';
import 'p2p/p2p_node.dart';
import 'startup_failed.dart';
import 'sync/server_account.dart';
import 'sync/sync_providers.dart';

/// 关掉界面后进程可能还在后台同步，所以一个进程只会执行一次；
/// 每次打开都要做的事放在 [LedgerScope] 里。
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    if (Platform.isAndroid) {
      const channel = HandoffChannel();
      final source = await channel.isSource();
      await channel.clearTemp();
      // 旧包只有这个入口能启动正常账本。服务先唤醒进程时也不会越过冻结。
      if (source) {
        runApp(BridgeApp(startLedger: _start));
        return;
      }
    }
    await _start();
  } catch (error, stack) {
    FlutterError.reportError(FlutterErrorDetails(exception: error, stack: stack, library: '启动'));
    runApp(StartupFailedApp(error: error));
  }
}

Future<void> _start() async {
  // 仅在显式启用的 profile 包里记录累计耗时，不输出账本和账号信息。
  const trace = kProfileMode && bool.fromEnvironment('LEDGER_STARTUP_TIMING');
  final watch = trace ? (Stopwatch()..start()) : null;
  void mark(String stage) {
    if (trace) debugPrint('ledger_startup $stage us=${watch!.elapsedMicroseconds}');
  }

  final prefs = await SharedPreferences.getInstance();
  mark('prefs');
  final node = P2pNode(prefs: prefs);
  await node.loadSettings();
  mark('node');
  final account = ServerAccount(prefs: prefs, deviceName: node.deviceName);
  await account.load();
  mark('account');
  final manager = await bootstrapLedgers(
    prefs: prefs,
    backendFactory: (runtime, mode) =>
        createLedgerBackend(runtime, mode, prefs: prefs, node: node, account: account),
    onCreated: (manager) => node.manager = manager,
  );
  mark('ledger');
  // 老版本的账号记在账本里，接过来。当前这本已经打开了，不会拖慢启动。
  await account.adoptFrom(manager, onlyActive: true);
  mark('adopt');
  // 预加载 26 个 SVG（约 30KB），之后图标同步绘制，列表滚动不闪空白。
  await SvgAssetCache.preload();
  mark('svg');

  if (trace) {
    WidgetsBinding.instance.addPostFrameCallback((_) => mark('frame'));
  }
  runApp(
    LedgerScope(
      manager: manager,
      node: node,
      overrides: [
        serverAccountProvider.overrideWithValue(account),
        appNewsProvider.overrideWithValue(AppNews(prefs: prefs, info: const AppInfoService())),
        ...createConvertOverrides(manager, node),
      ],
      child: const ChengtuanApp(),
    ),
  );
  // 让界面先出来，再升级旧缩略图、打开其他要在后台同步的账本。
  // 开机后在后台启动时没有界面，也就没有「第一帧」可等，所以用定时器。
  Timer(const Duration(seconds: 1), () {
    manager.startBackgroundTasks();
    unawaited(account.adoptFrom(manager, onlyActive: false));
  });
}
