import 'package:flutter/foundation.dart';

import '../../sync/sync_backend.dart';
import '../database/app_database.dart';
import '../media/media_store.dart';

/// 一本账的同步方式：仅本机 / 服务器同步 / 设备直连。
enum LedgerMode { local, server, p2p }

/// 本机这份账本的状态。
/// joining = 正在首次同步，不能记账；converting = 转化中，只读；archived = 只留作查看。
/// handoff = 本机交接已落盘，等待服务器身份核验或重新配对。
enum LedgerState { ready, joining, converting, archived, handoff }

/// 账本库 `sync_meta` 里记录同步方式的键；它是准的，登记库里的只作列表显示。
const String syncModeMetaKey = 'sync_mode';

@immutable
class LocalLedger {
  const LocalLedger({
    required this.localId,
    required this.name,
    required this.mode,
    required this.state,
    required this.createdAt,
    this.ledgerUuid,
    this.lastOpenedAt,
  });

  final String localId;
  final String name;
  final LedgerMode mode;
  final LedgerState state;
  final DateTime createdAt;

  /// 账本库里 `ledgers.uuid` 的缓存，用来判断「这本账本机已经有了」。
  final String? ledgerUuid;
  final DateTime? lastOpenedAt;

  bool get writable => state == LedgerState.ready;
}

/// 当前账本里「我」是谁。
@immutable
class LedgerIdentity {
  const LedgerIdentity({this.memberUuid, this.ownerKey = '', this.displayName = ''});

  static const local = LedgerIdentity();

  /// 仅本机时为空，界面照旧显示成员名。
  final String? memberUuid;

  /// 个人 AI 规则归谁：服务器同步 = 用户名，设备直连 = 成员 uuid，仅本机 = 空串。
  final String ownerKey;
  final String displayName;

  @override
  bool operator ==(Object other) =>
      other is LedgerIdentity &&
      other.memberUuid == memberUuid &&
      other.ownerKey == ownerKey &&
      other.displayName == displayName;

  @override
  int get hashCode => Object.hash(memberUuid, ownerKey, displayName);
}

/// 一本打开着的账。没显示在界面上的直连账本也会保持打开，以便后台同步。
class LedgerRuntime {
  LedgerRuntime({
    required this.localId,
    required this.db,
    required this.mediaStore,
    required SyncBackend Function(LedgerRuntime runtime) backendFactory,
  }) {
    backend = backendFactory(this);
  }

  final String localId;
  final AppDatabase db;
  final MediaStore mediaStore;

  /// 转化成功后由 [LedgerManager.reloadBackend] 换成新的。
  late SyncBackend backend;

  LedgerIdentity get identity => backend.identity;
}

/// 本机所有账本。一本账一个数据库文件；切换只是换一个打开，任何时候都不清数据。
abstract interface class LedgerManager implements Listenable {
  List<LocalLedger> get ledgers;

  /// 界面正在显示的账本；平时就是 [current]，设置别的账本时临时是那一本。
  LedgerRuntime get active;

  /// 平时记账用的账本。
  LedgerRuntime get current;

  /// 后台同步也用；重复打开返回同一个实例。
  Future<LedgerRuntime> open(String localId);

  /// 切换平时记账用的账本。
  Future<void> activate(String localId);

  /// 临时打开一本账做设置，不切换：重启 App 后还是原来那本。
  /// 用完调 [closeVisit] 回去；想换成用它就调 [activate]。
  Future<void> visit(String localId);
  void closeVisit();

  /// [ledgerUuid] 用于加入别人的账本；[seed] 为 false 时不写默认分类。
  Future<LocalLedger> create({
    required String name,
    required LedgerMode mode,
    String? ledgerUuid,
    LedgerState state = LedgerState.ready,
    bool seed = true,
  });

  Future<void> rename(String localId, String name);
  Future<void> setState(String localId, LedgerState state);

  /// 账本库里的同步方式变了以后调用：停掉旧后端，按新方式建一个并启动。
  Future<void> reloadBackend(String localId);

  /// 删除数据库和图片目录。只能在用户明确确认后调用；当前账本不能删。
  Future<void> deleteLocal(String localId);
}
