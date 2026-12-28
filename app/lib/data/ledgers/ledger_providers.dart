import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../p2p/p2p_contracts.dart';
import '../../sync/conflict_log.dart';
import '../../sync/convert/convert_contracts.dart';
import '../../sync/convert/moved_ledger.dart';
import '../../sync/server_ledgers.dart';
import '../../sync/sync_backend.dart';
import '../../sync/sync_engine.dart';
import '../../sync/sync_providers.dart';
import '../providers.dart';
import 'ledger_contracts.dart';

/// 以下各项由主代理在 `main()` / 账本作用域里 override；测试注入假实现。
final ledgerManagerProvider = Provider<LedgerManager>(
  (ref) => throw UnimplementedError('请 override ledgerManagerProvider'),
);

final syncBackendProvider = Provider<SyncBackend>(
  (ref) => throw UnimplementedError('请 override syncBackendProvider'),
);

/// 仅设备直连的账本有，其他为 null。
final p2pLedgerServiceProvider = Provider<P2pLedgerService?>((ref) => null);

/// 这本账的冲突记录，哪种同步方式都有。
final conflictSourceProvider = Provider<ConflictSource>((ref) {
  final p2p = ref.watch(p2pLedgerServiceProvider);
  if (p2p != null) return p2p;
  final source = LedgerConflicts(
    SyncEngine(db: ref.watch(appDatabaseProvider), mediaStore: ref.watch(mediaStoreProvider)),
  );
  ref.onDispose(source.dispose);
  return source;
});

final p2pNodeServiceProvider = Provider<P2pNodeService>(
  (ref) => throw UnimplementedError('请 override p2pNodeServiceProvider'),
);

final ledgerConverterProvider = Provider<LedgerConverter>(
  (ref) => throw UnimplementedError('请 override ledgerConverterProvider'),
);

final ledgerImporterProvider = Provider<LedgerImporter>(
  (ref) => throw UnimplementedError('请 override ledgerImporterProvider'),
);

/// 直连账本被别人转到服务器后，本机接着用。
final movedLedgerProvider = Provider<MovedLedger>(
  (ref) => throw UnimplementedError('请 override movedLedgerProvider'),
);

/// 服务器账本的新建、加入、下载、上传。
final serverLedgersProvider = Provider<ServerLedgers>((ref) {
  final account = ref.watch(serverAccountProvider);
  return ServerLedgers(
    manager: ref.watch(ledgerManagerProvider),
    remote: () => account.remote,
  );
});

/// 切换账本后要接着打开的页面；切换时整个界面会换掉，页面自己跳不过去。
final openAfterSwitchProvider = Provider<void Function(String? location)>((ref) => (_) {});

/// 界面现在是不是临时打开了另一本账做设置。
final visitingLedgerProvider = Provider<bool Function()>((ref) => () => false);

/// 「我」是谁。页面和 AI 只从这里取，不直接读 SyncService。
final ledgerIdentityProvider = Provider<LedgerIdentity>((ref) {
  final sync = ref.watch(syncServiceProvider);
  void refresh() => ref.invalidateSelf();
  sync.addListener(refresh);
  ref.onDispose(() => sync.removeListener(refresh));
  return LedgerIdentity(
    memberUuid: sync.memberUuid,
    ownerKey: (sync.username ?? '').trim(),
    displayName: sync.displayName ?? '',
  );
});
