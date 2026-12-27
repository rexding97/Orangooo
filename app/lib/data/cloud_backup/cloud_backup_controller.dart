import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show TableUpdateQuery;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';

import '../../ai/ai_preferences.dart';
import '../../sync/sync_providers.dart';
import '../ledgers/ledger_providers.dart';
import '../providers.dart';
import 'backup_crypto.dart';
import 'cloud_backup.dart';
import 'webdav_client.dart';

/// 网盘账号和恢复码。存在系统的安全存储里，只在这部手机上，所有账本共用。
class CloudBackupConfig {
  const CloudBackupConfig({
    required this.url,
    required this.username,
    required this.password,
    required this.code,
  });

  final String url;
  final String username;
  final String password;
  final String code;

  String toJson() => jsonEncode({'url': url, 'username': username, 'password': password, 'code': code});

  static CloudBackupConfig? parse(String? raw) {
    try {
      final j = jsonDecode(raw ?? '') as Map<String, dynamic>;
      final config = CloudBackupConfig(
        url: '${j['url']}',
        username: '${j['username']}',
        password: '${j['password']}',
        code: '${j['code']}',
      );
      return BackupKey.parse(config.code) == null ? null : config;
    } catch (_) {
      return null;
    }
  }

  WebDavClient dav() => WebDavClient(baseUrl: url, username: username, password: password);
  CloudBackup open(WebDavClient dav) => CloudBackup(dav: dav, key: BackupKey.parse(code)!);
}

/// 放网盘账号的地方；测试里换成内存里的。
abstract class CloudBackupVault {
  Future<String?> read();
  Future<void> write(String? value);
}

class _SecureVault implements CloudBackupVault {
  static const _key = 'cloud_backup_v1';
  // 关掉「出错就清空」：读取偶尔失败时清空，等于把恢复码弄丢。
  final _storage = const FlutterSecureStorage(aOptions: AndroidOptions(resetOnError: false));

  @override
  Future<String?> read() => _storage.read(key: _key);

  @override
  Future<void> write(String? value) =>
      value == null ? _storage.delete(key: _key) : _storage.write(key: _key, value: value);
}

final cloudBackupVaultProvider = Provider<CloudBackupVault>((ref) => _SecureVault());

/// 现在连的是不是不计流量的网络（Wi-Fi）；问不到就当是。
final unmeteredNetworkProvider = Provider<Future<bool> Function()>(
  (ref) => () async {
    try {
      return await const MethodChannel(
            'cn.rexding.chengtuan/app_info',
          ).invokeMethod<bool>('isUnmeteredNetwork') ??
          true;
    } on MissingPluginException {
      return true;
    } on PlatformException {
      return true;
    }
  },
);

class CloudBackupStatus {
  const CloudBackupStatus({
    this.config,
    this.state,
    this.running = false,
    this.progress,
  });

  /// 没设置过网盘时为空。
  final CloudBackupConfig? config;

  /// 当前这本账的备份进度。
  final CloudBackupState? state;
  final bool running;

  /// 正在备份时做到哪一步了。
  final CloudProgress? progress;

  bool get on => config != null && (state?.enabled ?? false);

  /// 开着自动备份，却超过 3 天没有成功：要在首页提醒。
  bool overdue(DateTime now) {
    final s = state;
    if (!on || s == null || s.lastError.isEmpty) return false;
    final since = s.lastOk ?? s.enabledAt;
    return since != null && now.difference(since) > const Duration(days: 3);
  }
}

/// 该不该现在自动备份一次。
bool cloudBackupDue(CloudBackupState s, DateTime now, {required bool unmetered}) {
  if (!s.enabled) return false;
  final tried = s.lastTry;
  // 刚失败过就歇一小时，别一直重试。
  if (s.lastError.isNotEmpty && tried != null && now.difference(tried) < const Duration(hours: 1)) {
    return false;
  }
  final ok = s.lastOk;
  if (ok == null || now.difference(ok) > const Duration(hours: 20)) return true;
  // 上次没连 Wi-Fi，图片还欠着。
  return s.pending > 0 &&
      unmetered &&
      (tried == null || now.difference(tried) > const Duration(hours: 1));
}

class CloudBackupController extends Notifier<CloudBackupStatus> {
  @override
  CloudBackupStatus build() => const CloudBackupStatus();

  CloudBackupState _state() => CloudBackupState.load(ref.read(mediaStoreProvider));

  /// 正在备份的账本（按数据目录记）。
  static final _running = <String>{};

  /// 读出设置和当前账本的进度；切换账本后再调一次。
  Future<CloudBackupStatus> refresh() async {
    final config = CloudBackupConfig.parse(await ref.read(cloudBackupVaultProvider).read());
    return state = CloudBackupStatus(
      config: config,
      state: _state(),
      running: state.running,
      progress: state.progress,
    );
  }

  Future<void> saveConfig(CloudBackupConfig? config) async {
    await ref.read(cloudBackupVaultProvider).write(config?.toJson());
    await refresh();
  }

  Future<void> setEnabled(bool on) async {
    final s = _state()
      ..enabled = on
      ..enabledAt = on ? DateTime.now() : null;
    // 自己关掉的，不再挂着上次的失败。
    if (!on) s.lastError = '';
    s.save();
    state = CloudBackupStatus(config: state.config, state: s);
    // 关掉以后，别的手机上不再显示「这部手机在备份」。
    if (!on) {
      try {
        await AiPreferencesRepository(ref.read(appDatabaseProvider)).saveBackupNote(who: '', on: false);
      } catch (_) {}
    }
  }

  /// 打开、回到 App 时调用：到时间了就在后台备份，出错只记下来不打扰。
  Future<void> runIfDue() async {
    try {
      final status = await refresh();
      if (!status.on || status.running) return;
      final unmetered = await ref.read(unmeteredNetworkProvider)();
      if (!cloudBackupDue(status.state!, DateTime.now(), unmetered: unmetered)) return;
      await run(withImages: unmetered);
    } catch (_) {}
  }

  /// 备份当前这本账；失败会抛出，同时记在进度里。
  Future<void> run({bool withImages = true}) async {
    final config = state.config ?? (await refresh()).config;
    if (config == null || state.running) return;
    // 切走再切回来，界面这边会换成新的，之前那次可能还在传：同一本账不同时传两份。
    final store = ref.read(mediaStoreProvider);
    if (!_running.add(store.rootDir.path)) return;
    state = CloudBackupStatus(config: config, state: state.state, running: true);
    final db = ref.read(appDatabaseProvider);
    final who = ref.read(ledgerIdentityProvider).displayName;
    // 直连账本缺的原图向其他设备要，别的向服务器要。
    final devices = ref.read(p2pLedgerServiceProvider) == null ? null : ref.read(syncBackendProvider);
    final sync = ref.read(syncServiceProvider);
    final tempDir = ref.read(cloudBackupTempDirProvider);
    final dav = config.dav();
    void Function()? closeRemote;
    try {
      final dir = await tempDir();
      await sync.init();
      final remote = sync.openOriginalFetcher(dir);
      closeRemote = remote.close;
      await config
          .open(dav)
          .backup(
            db: db,
            mediaStore: store,
            withImages: withImages,
            who: who,
            fetchOriginal: devices == null
                ? remote.fetch
                : (String sha) => devices.fetchOriginal(sha, dir),
            onProgress: throttledProgress((p) {
              // 中途切到别的账本，这边已经拆掉了：接着传，只是不用报进度。
              if (!ref.mounted) return;
              state = CloudBackupStatus(
                config: config,
                state: state.state,
                running: true,
                progress: p,
              );
            }),
          );
    } finally {
      closeRemote?.call();
      dav.close();
      _running.remove(store.rootDir.path);
      if (ref.mounted) state = CloudBackupStatus(config: config, state: _state());
    }
  }
}

final cloudBackupProvider = NotifierProvider<CloudBackupController, CloudBackupStatus>(
  CloudBackupController.new,
);

/// 别的手机对这本账的备份情况，账本同步过来就更新。
final otherBackupsProvider = StreamProvider.autoDispose<List<BackupNote>>((ref) async* {
  final db = ref.watch(appDatabaseProvider);
  final repo = AiPreferencesRepository(db);
  yield await repo.otherBackups();
  await for (final _ in db.tableUpdates(TableUpdateQuery.onTable(db.aiMemories))) {
    yield await repo.otherBackups();
  }
});

/// 放临时文件的目录；测试里换掉。
final cloudBackupTempDirProvider = Provider<Future<Directory> Function()>(
  (ref) => getTemporaryDirectory,
);
