import 'dart:io';

import 'package:flutter/foundation.dart';

import '../data/ledgers/ledger_contracts.dart';
import 'sync_backend.dart';
import 'sync_models.dart';
import 'sync_service.dart';

/// 服务器同步：把现有的 [SyncService] 接到统一接口上。
///
/// 仅本机的账本也用它：没登录时什么都不做，登录后就是服务器同步，不用换后端。
class ServerBackend extends ChangeNotifier implements SyncBackend {
  ServerBackend(this.service) {
    service.addListener(notifyListeners);
  }

  final SyncService service;

  /// 没登录时账本仍属于服务器，只是暂时停在本机。
  @override
  LedgerMode get mode => service.handoffPending || service.loggedIn || service.state == SyncState.unauthorized
      ? LedgerMode.server
      : LedgerMode.local;

  @override
  LedgerIdentity get identity => LedgerIdentity(
        memberUuid: service.memberUuid,
        ownerKey: (service.username ?? '').trim(),
        displayName: service.displayName ?? '',
      );

  @override
  SyncStatus get status => SyncStatus(
        phase: switch (service.state) {
          SyncState.notLoggedIn => SyncPhase.off,
          SyncState.syncing => SyncPhase.syncing,
          SyncState.idle => SyncPhase.idle,
          SyncState.offline => SyncPhase.offline,
          SyncState.error => SyncPhase.error,
          SyncState.unauthorized => SyncPhase.unauthorized,
        },
        pendingCount: service.pendingCount,
        lastSyncAt: service.lastSyncAt,
        message: service.lastError,
      );

  @override
  Future<void> start() => service.init();

  @override
  Future<void> syncNow() => service.syncNow();

  @override
  void onForeground() => service.onAppResumed();

  @override
  void onBackground() => service.onAppPaused();

  @override
  Future<File?> fetchOriginal(String sha256, Directory into) async {
    final fetcher = service.openOriginalFetcher(into);
    try {
      return await fetcher.fetch(sha256);
    } on SyncException {
      return null;
    } finally {
      fetcher.close();
    }
  }

  bool _stopped = false;

  @override
  Future<void> stop() async {
    if (_stopped) return;
    _stopped = true;
    await service.stop();
    // 不 dispose：换新后端前，界面可能还在监听它。停下后它不再有定时器和订阅。
    service.removeListener(notifyListeners);
  }
}
