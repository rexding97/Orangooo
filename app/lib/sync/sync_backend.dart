import 'dart:io';

import 'package:flutter/foundation.dart';

import '../data/ledgers/ledger_contracts.dart';

enum SyncPhase {
  off,
  idle,
  syncing,

  /// 设备直连：对方不在线。
  waitingPeer,

  /// 设备直连：当前网络连不到对方，本次没有同步。
  directUnavailable,
  offline,
  unauthorized,
  error,
}

@immutable
class SyncStatus {
  const SyncStatus({
    required this.phase,
    this.pendingCount = 0,
    this.lastSyncAt,
    this.message,
  });

  static const off = SyncStatus(phase: SyncPhase.off);

  final SyncPhase phase;
  final int pendingCount;
  final DateTime? lastSyncAt;

  /// 已经是给用户看的中文，不含原始异常。
  final String? message;
}

/// 一本账的同步实现；同一本账同一时刻只有一个在工作。
abstract interface class SyncBackend implements Listenable {
  LedgerMode get mode;
  LedgerIdentity get identity;
  SyncStatus get status;

  Future<void> start();
  Future<void> syncNow();
  void onForeground();
  void onBackground();

  /// 取一张本机没有的原图写到 [into]；拿不到返回 null。
  Future<File?> fetchOriginal(String sha256, Directory into);

  /// 返回后不再写数据库。
  Future<void> stop();
}

/// 仅本机账本：什么都不做。
class LocalBackend extends ChangeNotifier implements SyncBackend {
  @override
  LedgerMode get mode => LedgerMode.local;
  @override
  LedgerIdentity get identity => LedgerIdentity.local;
  @override
  SyncStatus get status => SyncStatus.off;
  @override
  Future<void> start() async {}
  @override
  Future<void> syncNow() async {}
  @override
  void onForeground() {}
  @override
  void onBackground() {}
  @override
  Future<File?> fetchOriginal(String sha256, Directory into) async => null;
  @override
  Future<void> stop() async {}
}
